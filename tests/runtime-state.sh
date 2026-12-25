#!/usr/bin/env bash
set -Eeuo pipefail

ROOT=$(CDPATH='' cd "$(dirname "$0")/.." && pwd -P)
# The fixtures set what they need; settings inherited from a live job would change them.
for inherited in $(env | sed -n 's/^\(GOOD_FELLOW_[A-Za-z0-9_]*\)=.*/\1/p'); do unset "$inherited"; done
QUEUE="$ROOT/skills/process-prs/scripts/pr-queue.sh"
HANDOFF="$ROOT/skills/process-prs/scripts/pr-handoff.sh"
GUARD="$ROOT/skills/process-prs/scripts/pr-review-guard.sh"
RECEIPTS="$ROOT/skills/reply-notifications/scripts/notification-receipts.sh"
TEMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/good-fellow-runtime-test.XXXXXX")

cleanup() {
  case "$TEMP_ROOT" in
    "${TMPDIR:-/tmp}"/good-fellow-runtime-test.*) find "$TEMP_ROOT" -depth -delete ;;
    *) printf 'unsafe test temp path: %s\n' "$TEMP_ROOT" >&2 ;;
  esac
}
trap cleanup EXIT

fail() {
  printf 'runtime-state test failed: %s\n' "$*" >&2
  exit 1
}

assert_eq() {
  [ "$1" = "$2" ] || fail "expected [$2], got [$1]"
}

# A malformed cursor is advisory state: ordering restarts deterministically and the
# next successful advance will replace it.
queue_state="$TEMP_ROOT/queue-state"
mkdir -p "$queue_state"
printf 'not-a-valid-cursor\n' > "$queue_state/process-prs.cursor"
inventory="$TEMP_ROOT/inventory.tsv"
printf '%s\n' \
  $'https://api.github.com/repos/acme/app\t1\tauthor\thttps://github.com/acme/app/pull/1\tfalse' \
  $'https://api.github.com/repos/acme/app\t2\tauthor\thttps://github.com/acme/app/pull/2\tfalse' \
  > "$inventory"
ordered=$(GOOD_FELLOW_STATE_DIR="$queue_state" "$QUEUE" order "$inventory" 2> "$TEMP_ROOT/queue.err")
assert_eq "$(printf '%s\n' "$ordered" | sed -n '1p')" \
  $'https://api.github.com/repos/acme/app\t1\tauthor\thttps://github.com/acme/app/pull/1\tfalse'
grep -F 'ignoring malformed cursor' "$TEMP_ROOT/queue.err" >/dev/null || fail 'missing cursor recovery warning'

# Collection operations skip one corrupt handoff instead of bricking the sweep or
# the status command that is meant to diagnose it.
handoff_state="$TEMP_ROOT/handoff-state"
mkdir -p "$handoff_state"
printf 'truncated\n' > "$handoff_state/process-prs-handoff-bad.state"
for mode in show reviewing-key queue-rows prune; do
  GOOD_FELLOW_STATE_DIR="$handoff_state" "$HANDOFF" "$mode" \
    > "$TEMP_ROOT/handoff-$mode.out" 2> "$TEMP_ROOT/handoff-$mode.err" ||
    fail "handoff $mode rejected the complete collection"
done
grep -F 'ignoring invalid state file' "$TEMP_ROOT/handoff-show.err" >/dev/null ||
  fail 'missing corrupt handoff warning'

# Draft PRs intentionally advance without receipts; reject an implementation that
# accidentally records draft coverage.
proof=$(printf '%064d' 0 | tr 0 a)
set +e
GOOD_FELLOW_STATE_DIR="$TEMP_ROOT/receipt-state" \
  "$RECEIPTS" record pr https://api.github.com/repos/acme/app 1 1 \
  2026-08-19T00:00:00Z - draft - "$proof" \
  > "$TEMP_ROOT/receipt.out" 2> "$TEMP_ROOT/receipt.err"
receipt_status=$?
set -e
assert_eq "$receipt_status" 64
grep -F 'invalid covered outcome' "$TEMP_ROOT/receipt.err" >/dev/null ||
  fail 'draft receipt failed for the wrong reason'

receipt_state="$TEMP_ROOT/receipt-prune"
mkdir -p "$receipt_state"
old_receipt="$receipt_state/notification-receipts-old-pr-acme-app-1-1.tsv"
new_receipt="$receipt_state/notification-receipts-new-pr-acme-app-1-2.tsv"
printf 'old\n' > "$old_receipt"
printf 'new\n' > "$new_receipt"
touch -t 202001010000 "$old_receipt"
GOOD_FELLOW_STATE_DIR="$receipt_state" "$RECEIPTS" prune
[ ! -e "$old_receipt" ] || fail 'old receipt survived the one-day prune window'
[ -f "$new_receipt" ] || fail 'fresh receipt was pruned'

# Stub only the GitHub transport. The guard still parses and validates its real
# snapshot/body formats. The second capture changes full CI state while preserving
# stable external state, proving waiting submissions do not spin on active CI.
stub_bin="$TEMP_ROOT/bin"
mkdir -p "$stub_bin"
cat > "$stub_bin/gh" <<'GH_STUB'
#!/usr/bin/env bash
set -Eeuo pipefail

if [ "${STUB_MODE:-waiting}" = receipt ]; then
  if [ "${1:-}" = api ] && [ "${2:-}" = /notifications/threads/1 ]; then
    printf '2026-08-19T00:00:00Z\t-\n'
    exit 0
  fi
  printf 'unexpected receipt gh invocation\n' >&2
  exit 64
fi

if [ "${1:-}" = api ] && [ "${2:-}" = graphql ]; then
  if [ "${STUB_MODE:-waiting}" = overflow ]; then
    printf 'gh: issue comments exceed 100\n' >&2
    exit 1
  fi
  if [ "${STUB_MODE:-waiting}" = paged ]; then
    # Two further review pages, which the repeated query must carry in order.
    case "$*" in
      *@REVIEW_*@*) printf 'a placeholder was sent to GitHub\n' >&2; exit 64 ;;
      *--paginate*) printf 'Y3Vy+/1=\nY3Vy+/2=\n'; exit 0 ;;
      *'reviewPage0001: reviews(first:100,after:"Y3Vy+/1=")'*'reviewPage0002: reviews(first:100,after:"Y3Vy+/2=")'*'!= "Y3Vy+/1= Y3Vy+/2="'*) ;;
      *) printf 'error: more than one page of reviews\n' >&2; exit 1 ;;
    esac
  fi
  count=0
  [ ! -f "$STUB_COUNT_FILE" ] || count=$(cat "$STUB_COUNT_FILE")
  count=$((count + 1))
  printf '%s\n' "$count" > "$STUB_COUNT_FILE"
  ci=false
  if [ "${STUB_MODE:-waiting}" = approval ] && [ "$count" -ge 2 ]; then ci=true; fi
  stable='{"pullRequest":{"stable":"same"}}'
  index='pr|PR_1|author|2026-08-19T00:00:00Z|-'
  unseen=-
  if [ "${STUB_MODE:-waiting}" = unseen ]; then ci=true; unseen=IC_open; fi
  if [ "${STUB_MODE:-waiting}" = drift ]; then
    stable="{\"pullRequest\":{\"stable\":$count}}"
  fi
  if [ "${STUB_MODE:-waiting}" = conversation ] && [ "$count" -ge 2 ]; then
    stable='{"pullRequest":{"stable":"commented"}}'
    index="comment|IC_late|human|2026-08-19T00:00:07Z|2026-08-19T00:00:07Z $index"
  fi
  printf '%s\n' \
    aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa \
    bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb \
    reviewer \
    true \
    author \
    "$ci" \
    true \
    true \
    "$stable" \
    "{\"pullRequest\":{\"ciVersion\":$count}}" \
    "{\"pullRequest\":{\"legacyMergeVersion\":$count}}" \
    false \
    - \
    "$index" \
    "$unseen"
  exit 0
fi

if [ "${1:-}" = api ] && [ "${2:-}" = repos/owner/repo/pulls/1 ]; then
  printf '1\topen\towner/repo\thttps://api.github.com/repos/owner/repo/pulls/1\tauthor\thttps://github.com/owner/repo/pull/1\tfalse\n'
  exit 0
fi

if [ "${1:-}" = api ]; then
  printf '%s\n' "$*" >> "$STUB_POST_LOG"
  exit 0
fi

printf 'unexpected gh invocation\n' >&2
exit 64
GH_STUB
chmod +x "$stub_bin/gh"
export PATH="$stub_bin:$PATH"
export STUB_COUNT_FILE="$TEMP_ROOT/gh-count"
export STUB_POST_LOG="$TEMP_ROOT/gh-posts"

# A declined Issue is covered only through the explicit owner-sweep outcome, and
# only when it carries the decline comment's id: cleanup independently re-fetches
# and re-verifies that exact comment rather than trusting the aggregate subject
# digest alone. The receipt helper must accept and round-trip both the outcome and
# the comment id so final notification cleanup can consume the exact commented
# subject/version without causing duplicate comments.
export STUB_MODE=receipt
declined_receipt_state="$TEMP_ROOT/declined-receipt-state"
GOOD_FELLOW_STATE_DIR="$declined_receipt_state" GOOD_FELLOW_RUN_STARTED_AT_EPOCH=test-declined \
  "$RECEIPTS" record issue https://api.github.com/repos/acme/app 1 1 \
  2026-08-19T00:00:00Z - declined 42 "$proof"
declined_row=$(GOOD_FELLOW_STATE_DIR="$declined_receipt_state" \
  "$RECEIPTS" lookup issue https://api.github.com/repos/acme/app 1 1 \
  2026-08-19T00:00:00Z -)
assert_eq "$(printf '%s\n' "$declined_row" | cut -f7)" declined
assert_eq "$(printf '%s\n' "$declined_row" | cut -f8)" 42

# A `declined` receipt with no comment id is not independently reverifiable, so it
# must be rejected at record time rather than accepted as silent coverage.
set +e
GOOD_FELLOW_STATE_DIR="$TEMP_ROOT/declined-no-comment-state" GOOD_FELLOW_RUN_STARTED_AT_EPOCH=test-declined-bad \
  "$RECEIPTS" record issue https://api.github.com/repos/acme/app 1 1 \
  2026-08-19T00:00:00Z - declined - "$proof" \
  > "$TEMP_ROOT/declined-no-comment.out" 2> "$TEMP_ROOT/declined-no-comment.err"
declined_no_comment_status=$?
set -e
assert_eq "$declined_no_comment_status" 64
grep -F 'declined outcome requires a comment id' "$TEMP_ROOT/declined-no-comment.err" >/dev/null ||
  fail 'declined receipt without a comment id failed for the wrong reason'

make_marker_body() {
  local snapshot=$1 action=$2 verdict=$3 output=$4 first_line=$5
  local head base token
  head=$("$GUARD" head "$snapshot")
  base=$("$GUARD" base "$snapshot")
  token=$("$GUARD" token "$snapshot")
  printf '%s\n\n<!-- good-fellow:v1 reviewed=%s base=%s state=%s action=%s verdict=%s -->\n' \
    "$first_line" "$head" "$base" "$token" "$action" "$verdict" > "$output"
}

export STUB_MODE=waiting
printf '0\n' > "$STUB_COUNT_FILE"
: > "$STUB_POST_LOG"
waiting_snapshot="$TEMP_ROOT/waiting.snapshot"
waiting_body="$TEMP_ROOT/waiting.body"
"$GUARD" snapshot owner repo 1 > "$waiting_snapshot"
make_marker_body "$waiting_snapshot" comment waiting "$waiting_body" \
  '当前 HEAD 审查完成；CI 仍在运行，因此暂不批准。'
"$GUARD" verify-external owner repo 1 "$waiting_snapshot" > "$TEMP_ROOT/waiting.verify"
grep -Fx fresh "$TEMP_ROOT/waiting.verify" >/dev/null || fail 'stable verify rejected CI-only drift'
"$GUARD" submit-comment owner repo 1 "$waiting_snapshot" "$waiting_body" \
  > "$TEMP_ROOT/waiting.submit"
grep -F 'event=COMMENT' "$STUB_POST_LOG" >/dev/null || fail 'waiting comment was not submitted'

# A missing runtime must be visible even with pending CI and unseen feedback,
# without treating the diagnostic as approval or completed review coverage.
incomplete_snapshot="$TEMP_ROOT/incomplete.snapshot"
incomplete_body="$TEMP_ROOT/incomplete.body"
for incomplete_mode in waiting unseen; do
  export STUB_MODE=$incomplete_mode
  printf '0\n' > "$STUB_COUNT_FILE"
  : > "$STUB_POST_LOG"
  "$GUARD" snapshot owner repo 1 > "$incomplete_snapshot"
  make_marker_body "$incomplete_snapshot" comment incomplete "$incomplete_body" \
    'Review incomplete: runtime unavailable; remaining App tests resume after recovery.'
  "$GUARD" submit-comment owner repo 1 "$incomplete_snapshot" "$incomplete_body" \
    > "$TEMP_ROOT/incomplete.submit"
  grep -F 'event=COMMENT' "$STUB_POST_LOG" >/dev/null || fail 'incomplete report was silently dropped'
done

: > "$STUB_POST_LOG"
make_marker_body "$incomplete_snapshot" approve incomplete "$incomplete_body" \
  'Review incomplete: runtime unavailable.'
set +e
"$GUARD" submit-approve owner repo 1 "$incomplete_snapshot" "$incomplete_body" \
  > "$TEMP_ROOT/incomplete-approve.out" 2> "$TEMP_ROOT/incomplete-approve.err"
incomplete_approve_status=$?
set -e
assert_eq "$incomplete_approve_status" 64
grep -F 'approval requires verdict=clean' "$TEMP_ROOT/incomplete-approve.err" >/dev/null ||
  fail 'incomplete approval failed for the wrong reason'
[ ! -s "$STUB_POST_LOG" ] || fail 'incomplete review was approved'

make_marker_body "$incomplete_snapshot" comment incomplete "$incomplete_body" 'LGTM: review incomplete.'
set +e
"$GUARD" submit-comment owner repo 1 "$incomplete_snapshot" "$incomplete_body" \
  > "$TEMP_ROOT/incomplete-clean.out" 2> "$TEMP_ROOT/incomplete-clean.err"
incomplete_clean_status=$?
set -e
assert_eq "$incomplete_clean_status" 64
[ ! -s "$STUB_POST_LOG" ] || fail 'incomplete report implied clean coverage'

# Progress reports retain the same stale-state protection as final reviews.
export STUB_MODE=drift
printf '0\n' > "$STUB_COUNT_FILE"
"$GUARD" snapshot owner repo 1 > "$incomplete_snapshot"
make_marker_body "$incomplete_snapshot" comment incomplete "$incomplete_body" \
  'Review incomplete: time exhausted; resume pending files next run.'
set +e
"$GUARD" submit-comment owner repo 1 "$incomplete_snapshot" "$incomplete_body" \
  > "$TEMP_ROOT/incomplete-stale.out" 2> "$TEMP_ROOT/incomplete-stale.err"
incomplete_stale_status=$?
set -e
assert_eq "$incomplete_stale_status" 3
[ ! -s "$STUB_POST_LOG" ] || fail 'stale incomplete report was submitted'

# Clean gates are evaluated from the fresh capture, not the stale baseline. This
# baseline is CI=false and the submission capture is CI=true.
export STUB_MODE=approval
printf '0\n' > "$STUB_COUNT_FILE"
: > "$STUB_POST_LOG"
approval_snapshot="$TEMP_ROOT/approval.snapshot"
approval_body="$TEMP_ROOT/approval.body"
"$GUARD" snapshot owner repo 1 > "$approval_snapshot"
assert_eq "$("$GUARD" ci-clean "$approval_snapshot")" false
make_marker_body "$approval_snapshot" approve clean "$approval_body" \
  'LGTM — 已检查当前 HEAD 的关键行为与失败边界。'
"$GUARD" submit-approve owner repo 1 "$approval_snapshot" "$approval_body" \
  > "$TEMP_ROOT/approval.submit"
grep -F 'event=APPROVE' "$STUB_POST_LOG" >/dev/null || fail 'fresh clean approval was not submitted'

# An approval asserts every comment was judged. One the viewer never marked seen
# (here the user's own open concern) blocks it even with green CI and threads.
export STUB_MODE=unseen
printf '0\n' > "$STUB_COUNT_FILE"
: > "$STUB_POST_LOG"
unseen_snapshot="$TEMP_ROOT/unseen.snapshot"
unseen_body="$TEMP_ROOT/unseen.body"
"$GUARD" snapshot owner repo 1 > "$unseen_snapshot"
make_marker_body "$unseen_snapshot" approve clean "$unseen_body" \
  'LGTM — 已检查当前 HEAD 的关键行为与失败边界。'
set +e
"$GUARD" submit-approve owner repo 1 "$unseen_snapshot" "$unseen_body" \
  > "$TEMP_ROOT/unseen.out" 2> "$TEMP_ROOT/unseen.err"
unseen_status=$?
set -e
assert_eq "$unseen_status" 64
grep -F 'unseen: IC_open' "$TEMP_ROOT/unseen.err" >/dev/null || fail 'unseen comment did not block approval'
[ ! -s "$STUB_POST_LOG" ] || fail 'approval was submitted past an unseen comment'

# A handoff written with the previous token schema remains resumable while its
# HEAD/base and legacy external state still match the captured snapshot.
export STUB_MODE=waiting
printf '0\n' > "$STUB_COUNT_FILE"
legacy_snapshot="$TEMP_ROOT/legacy.snapshot"
"$GUARD" snapshot owner repo 1 > "$legacy_snapshot"
legacy_token=$("$GUARD" legacy-token "$legacy_snapshot")
legacy_head=$("$GUARD" head "$legacy_snapshot")
legacy_base=$("$GUARD" base "$legacy_snapshot")
legacy_payload='{}'
legacy_size=${#legacy_payload}
legacy_state="$TEMP_ROOT/legacy-state"
mkdir -p "$legacy_state"
legacy_file="$legacy_state/process-prs-handoff-5-owner-4-repo-1.state"
printf '%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s' \
  good-fellow-pr-handoff-v1 owner repo 1 "$legacy_head" "$legacy_base" \
  "$legacy_token" reviewed "$legacy_size" "$legacy_payload" > "$legacy_file"
legacy_phase=$(GOOD_FELLOW_STATE_DIR="$legacy_state" "$HANDOFF" match owner repo 1 "$legacy_snapshot")
assert_eq "$legacy_phase" reviewed

migrate_state="$TEMP_ROOT/migrate-state"
mkdir -p "$migrate_state"
migrate_file="$migrate_state/process-prs-handoff-5-owner-4-repo-1.state"
migrate_token=$(printf '%064d' 0 | tr 0 c)
printf '%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s' \
  good-fellow-pr-handoff-v1 owner repo 1 "$legacy_head" "$legacy_base" \
  "$migrate_token" reviewed "$legacy_size" "$legacy_payload" > "$migrate_file"
migrate_phase=$(GOOD_FELLOW_STATE_DIR="$migrate_state" "$HANDOFF" match owner repo 1 "$legacy_snapshot")
assert_eq "$migrate_phase" reviewed-migrate

# Missing validation prerequisites park incomplete evidence without monopolizing
# forced priority. The real helpers preserve it in the search-independent inventory,
# rotate past it, reject successful coverage, and resume after prerequisites recover.
blocked_state="$TEMP_ROOT/blocked-state"
blocked_payload="$TEMP_ROOT/blocked.payload"
printf '%s' '{"tests":{"pending":["App regression"],"blocker":"node unavailable"}}' > "$blocked_payload"
GOOD_FELLOW_STATE_DIR="$blocked_state" "$HANDOFF" save owner repo 1 \
  "$legacy_snapshot" blocked "$blocked_payload"
assert_eq "$(GOOD_FELLOW_STATE_DIR="$blocked_state" "$HANDOFF" match owner repo 1 "$legacy_snapshot")" blocked
GOOD_FELLOW_STATE_DIR="$blocked_state" "$HANDOFF" payload owner repo 1 > "$TEMP_ROOT/blocked-roundtrip"
cmp -s "$blocked_payload" "$TEMP_ROOT/blocked-roundtrip" || fail 'blocked evidence changed'
assert_eq "$(GOOD_FELLOW_STATE_DIR="$blocked_state" "$HANDOFF" reviewing-key)" ''
blocked_rows=$(GOOD_FELLOW_STATE_DIR="$blocked_state" "$HANDOFF" queue-rows)
assert_eq "$blocked_rows" $'https://api.github.com/repos/owner/repo\t1\tauthor\thttps://github.com/owner/repo/pull/1\tfalse'
printf '%s\n%s\n' "$blocked_rows" \
  $'https://api.github.com/repos/owner/repo\t2\tauthor\thttps://github.com/owner/repo/pull/2\tfalse' \
  > "$TEMP_ROOT/blocked-inventory"
GOOD_FELLOW_STATE_DIR="$blocked_state" "$QUEUE" advance https://api.github.com/repos/owner/repo 1
blocked_order=$(GOOD_FELLOW_STATE_DIR="$blocked_state" "$QUEUE" order "$TEMP_ROOT/blocked-inventory")
assert_eq "$(printf '%s\n' "$blocked_order" | head -1 | cut -f2)" 2
assert_eq "$(printf '%s\n' "$blocked_order" | tail -1 | cut -f2)" 1
for uncovered_outcome in blocked incomplete; do
  set +e
  GOOD_FELLOW_STATE_DIR="$blocked_state" "$RECEIPTS" record pr https://api.github.com/repos/owner/repo 1 1 \
    2026-08-19T00:00:00Z - "$uncovered_outcome" - "$proof" \
    > "$TEMP_ROOT/blocked-receipt.out" 2> "$TEMP_ROOT/blocked-receipt.err"
  blocked_receipt_status=$?
  set -e
  assert_eq "$blocked_receipt_status" 64
  grep -F 'invalid covered outcome' "$TEMP_ROOT/blocked-receipt.err" >/dev/null ||
    fail "$uncovered_outcome receipt failed for wrong reason"
done
# Recovery restores serial ownership while retaining the same pending evidence.
GOOD_FELLOW_STATE_DIR="$blocked_state" "$HANDOFF" save owner repo 1 \
  "$legacy_snapshot" reviewing "$blocked_payload"
assert_eq "$(GOOD_FELLOW_STATE_DIR="$blocked_state" "$HANDOFF" reviewing-key)" $'https://api.github.com/repos/owner/repo\t1'
GOOD_FELLOW_STATE_DIR="$blocked_state" "$HANDOFF" payload owner repo 1 > "$TEMP_ROOT/recovered-roundtrip"
cmp -s "$blocked_payload" "$TEMP_ROOT/recovered-roundtrip" || fail 'recovery lost partial evidence'
# A changed HEAD remains stale, including for parked evidence.
blocked_file="$blocked_state/process-prs-handoff-5-owner-4-repo-1.state"
printf '%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s' \
  good-fellow-pr-handoff-v1 owner repo 1 cccccccccccccccccccccccccccccccccccccccc "$legacy_base" \
  "$legacy_token" blocked "$legacy_size" "$legacy_payload" > "$blocked_file"
set +e
GOOD_FELLOW_STATE_DIR="$blocked_state" "$HANDOFF" match owner repo 1 "$legacy_snapshot" > "$TEMP_ROOT/blocked-stale.out"
blocked_stale_status=$?
set -e
assert_eq "$blocked_stale_status" 3

# A conversation item posted between snapshot and submission must be named in
# the exit-3 diagnostics, so a restart cannot attribute the token change to a HEAD
# move alone and skip the new comment. HEAD is unchanged here on purpose.
export STUB_MODE=conversation
printf '0\n' > "$STUB_COUNT_FILE"
: > "$STUB_POST_LOG"
conversation_snapshot="$TEMP_ROOT/conversation.snapshot"
conversation_body="$TEMP_ROOT/conversation.body"
"$GUARD" snapshot owner repo 1 > "$conversation_snapshot"
make_marker_body "$conversation_snapshot" comment waiting "$conversation_body" \
  '当前 HEAD 审查完成；CI 仍在运行，因此暂不批准。'
set +e
"$GUARD" submit-comment owner repo 1 "$conversation_snapshot" "$conversation_body" \
  > "$TEMP_ROOT/conversation.out" 2> "$TEMP_ROOT/conversation.err"
conversation_status=$?
set -e
assert_eq "$conversation_status" 3
grep -Fx 'pr-review-guard: changed: new comment IC_late by human at 2026-08-19T00:00:07Z' \
  "$TEMP_ROOT/conversation.err" >/dev/null || fail 'late comment was not named on exit 3'
! grep -F 'changed: HEAD' "$TEMP_ROOT/conversation.err" >/dev/null ||
  fail 'unchanged HEAD was reported as changed'
[ ! -s "$STUB_POST_LOG" ] || fail 'stale-conversation review was submitted'
export STUB_MODE=waiting

# The snapshot lines 9/11 are digests: the only PR JSON in the file is the
# complete ledger on line 10.
sed -n '9p;11p' "$legacy_snapshot" | grep -Ex '[0-9a-f]{64}' | wc -l | grep -Fx 2 >/dev/null ||
  fail 'token lines are not stored as digests'
"$GUARD" ledger "$legacy_snapshot" | grep -F '"pullRequest"' >/dev/null ||
  fail 'ledger line lost its JSON'

# Live drift between capturing a snapshot and matching it must return 5
# (recapture and retry), never 3 (clear the handoff): the handoff itself was
# not judged.
export STUB_MODE=drift
printf '0\n' > "$STUB_COUNT_FILE"
drift_snapshot="$TEMP_ROOT/drift.snapshot"
"$GUARD" snapshot owner repo 1 > "$drift_snapshot"
drift_head=$("$GUARD" head "$drift_snapshot")
drift_base=$("$GUARD" base "$drift_snapshot")
drift_token=$("$GUARD" token "$drift_snapshot")
drift_state="$TEMP_ROOT/drift-state"
mkdir -p "$drift_state"
drift_file="$drift_state/process-prs-handoff-5-owner-4-repo-1.state"
printf '%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s' \
  good-fellow-pr-handoff-v1 owner repo 1 "$drift_head" "$drift_base" \
  "$drift_token" reviewed "$legacy_size" "$legacy_payload" > "$drift_file"
set +e
GOOD_FELLOW_STATE_DIR="$drift_state" "$HANDOFF" match owner repo 1 "$drift_snapshot" \
  > "$TEMP_ROOT/drift.out" 2> "$TEMP_ROOT/drift.err"
drift_status=$?
set -e
assert_eq "$drift_status" 5
grep -F 'recapture and retry' "$TEMP_ROOT/drift.err" >/dev/null ||
  fail 'drift did not ask for a recapture'

# A durably over-capacity PR reports exit 7 so the queue can advance past it
# instead of retrying forever.
export STUB_MODE=overflow
set +e
"$GUARD" snapshot owner repo 1 > "$TEMP_ROOT/overflow.snapshot" 2> "$TEMP_ROOT/overflow.err"
overflow_status=$?
set -e
assert_eq "$overflow_status" 7
grep -F 'bounded snapshot capacity' "$TEMP_ROOT/overflow.err" >/dev/null ||
  fail 'overflow was not reported distinctly'

# More than 100 reviews is not an overflow: the guard adds pages until it has all.
export STUB_MODE=paged
"$GUARD" snapshot owner repo 1 > "$TEMP_ROOT/paged.snapshot" 2> "$TEMP_ROOT/paged.err" ||
  fail 'a PR with several review pages was not captured'
"$GUARD" head "$TEMP_ROOT/paged.snapshot" >/dev/null
[ ! -s "$TEMP_ROOT/paged.err" ] || fail 'review paging leaked its retry errors'
export STUB_MODE=waiting

# Run the guard's real filter over a two-page response: 130 reviews, where the 30
# older ones include one on HEAD, one requesting changes, one edited recently, and
# approvals by the viewer and by someone else.
if command -v jq >/dev/null 2>&1; then
  filter_bin="$TEMP_ROOT/filter-bin"
  mkdir -p "$filter_bin"
  cat > "$filter_bin/gh" <<'FILTER_STUB'
#!/usr/bin/env bash
set -Eeuo pipefail
while [ "$#" -gt 0 ]; do
  [ "$1" != --paginate ] || { printf 'CUR1\n'; exit 0; }
  [ "$1" != --jq ] || filter=$2
  case "$1" in query=*reviewPage0001*) paged=true ;; esac
  shift
done
jq -n --argjson paged "${paged:-false}" --arg edit "$FIXTURE_EDIT" --arg end "$FIXTURE_END" '
  def oid($c): $c * 40;
  def none: {totalCount: 0, pageInfo: {hasNextPage: false}, nodes: []};
  [range(1; 131) | {
    id: "R\(1000 + .)", author: {login: (if . == 8 or . == 9 then "me" else "peer" end)}, isMinimized: false, updatedAt: null,
    state: (if . == 6 then "CHANGES_REQUESTED" elif . >= 8 and . <= 10 then "APPROVED" else "COMMENTED" end),
    submittedAt: "2026-01-01T00:\(100 + (. / 60 | floor) | tostring[1:]):\(100 + . % 60 | tostring[1:])Z",
    lastEditedAt: (if . == 7 then "2026-02-01T00:00:00Z" else null end),
    body: (if . == 1 then $edit else "b" end),
    commit: {oid: (if . == 5 then oid("a") else oid("c") end)}
  }] as $all |
  {data: {viewer: {login: "me"}, repository: {nameWithOwner: "o/r", pullRequest: ({
    id: "PR", number: 1, state: "OPEN", isDraft: false, title: "t", body: "", author: {login: "dev"},
    createdAt: "2026-01-01T00:00:00Z", updatedAt: null, lastEditedAt: null,
    baseRefName: "main", baseRefOid: oid("b"), headRefName: "h", headRefOid: oid("a"),
    mergeable: "MERGEABLE", mergeStateStatus: "CLEAN", reviewDecision: null, potentialMergeCommit: null,
    commits: {nodes: [{commit: {oid: oid("a"), committedDate: null, statusCheckRollup: null}}]},
    assignees: none, reviewRequests: none, comments: none, reviewThreads: none,
    dismissalEvents: none, requestEvents: none,
    reviews: {pageInfo: {hasNextPage: true, endCursor: $end}, nodes: $all[:100]}
  } + if $paged then
    {reviewPage0001: {pageInfo: {hasNextPage: false, endCursor: "CUR2"}, nodes: $all[100:]}}
  else {} end)}}}' | jq -rc "$filter"
FILTER_STUB
  chmod +x "$filter_bin/gh"
  filter_snapshot() {
    FIXTURE_EDIT=$1 FIXTURE_END=$2 PATH="$filter_bin:$PATH" "$GUARD" snapshot owner repo 1
  }
  filter_snapshot first CUR1 > "$TEMP_ROOT/filter.snapshot" || fail 'filter rejected a paged response'
  "$GUARD" ledger "$TEMP_ROOT/filter.snapshot" > "$TEMP_ROOT/filter.ledger"
  assert_eq "$(jq -c '.pullRequest | [(.reviews | length), .olderReviewsOmitted]' "$TEMP_ROOT/filter.ledger")" '[103,27]'
  # 5 is on HEAD, 6 requests changes, 7 was edited, 9 is the viewer's latest approval
  # (8 is an earlier one, 10 is the peer's); 31 loses its place to 7.
  assert_eq "$(jq -c '[.pullRequest.reviews[:5][].id]' "$TEMP_ROOT/filter.ledger")" '["R1005","R1006","R1007","R1009","R1032"]'
  # Review 1 is omitted from the ledger, yet changing it must change the token.
  filter_snapshot second CUR1 > "$TEMP_ROOT/filter-edited.snapshot"
  cmp -s <("$GUARD" ledger "$TEMP_ROOT/filter.snapshot") <("$GUARD" ledger "$TEMP_ROOT/filter-edited.snapshot") ||
    fail 'the edited review was expected to be omitted'
  [ "$("$GUARD" token "$TEMP_ROOT/filter.snapshot")" != "$("$GUARD" token "$TEMP_ROOT/filter-edited.snapshot")" ] ||
    fail 'the token ignored a review outside the ledger'
  set +e
  filter_snapshot first MOVED > /dev/null 2> "$TEMP_ROOT/filter-moved.err"
  moved_status=$?
  set -e
  assert_eq "$moved_status" 75
  grep -F 'reviews changed while snapshotting' "$TEMP_ROOT/filter-moved.err" >/dev/null ||
    fail 'a moved page boundary failed for the wrong reason'
else
  printf 'runtime state tests: jq not found; skipped the review filter checks\n' >&2
fi

# Concurrent jobs each keep their own reviewing handoff: the newest one is reported
# and the others survive.
dup_state="$TEMP_ROOT/dup-reviewing"
mkdir -p "$dup_state"
dup_old="$dup_state/process-prs-handoff-5-owner-4-repo-1.state"
dup_new="$dup_state/process-prs-handoff-5-owner-4-repi-2.state"
printf '%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s' \
  good-fellow-pr-handoff-v1 owner repo 1 "$legacy_head" "$legacy_base" \
  "$legacy_token" reviewing "$legacy_size" "$legacy_payload" > "$dup_old"
printf '%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s\n%s' \
  good-fellow-pr-handoff-v1 owner repi 2 "$legacy_head" "$legacy_base" \
  "$legacy_token" reviewing "$legacy_size" "$legacy_payload" > "$dup_new"
touch -t 202001010000 "$dup_old"
dup_key=$(GOOD_FELLOW_STATE_DIR="$dup_state" "$HANDOFF" reviewing-key)
assert_eq "$dup_key" $'https://api.github.com/repos/owner/repi\t2'
[ -f "$dup_old" ] || fail 'reviewing-key deleted the handoff of another job'
[ -f "$dup_new" ] || fail 'newest reviewing handoff was deleted'

# Exercise the exact runner embedded in onboard. Stubbed CLIs keep this offline.
runner_home="$TEMP_ROOT/runner-home"
runner_state="$runner_home/.good-fellow"
runner_deploy="$runner_state/candidate"
mkdir -p "$runner_deploy/runtime/skills/onboard/scripts" "$runner_deploy/runtime/docs" "$runner_home/.local/bin"
cp -R "$ROOT/skills/process-prs" "$runner_deploy/runtime/skills/"
printf '#!/usr/bin/env bash\necho "maintenance: not due"\n' > "$runner_deploy/runtime/skills/onboard/scripts/maintenance-check.sh"
chmod +x "$runner_deploy/runtime/skills/onboard/scripts/maintenance-check.sh"
runner="$runner_deploy/run-good-fellow.sh"
awk '/^# good-fellow version runner — generated by the onboard skill\.$/ {
       print "#!/usr/bin/env bash"; print; emit=1; next
     }
     emit && /^```$/ {exit}
     emit {print}' "$ROOT/skills/onboard/SKILL.md" > "$runner"
bash -n "$runner"
chmod +x "$runner"
export STUB_GH="$TEMP_ROOT/runner-gh"
mkdir -p "$STUB_GH"
cat > "$runner_home/.local/bin/gh" <<'RUNNER_GH_STUB'
#!/usr/bin/env bash
# Answers are the rows the runner's jq filters produce, read from files in $STUB_GH.
case "$*" in
  'auth status') ;;
  'api user --jq .login') echo viewer ;;
  'api /notifications'*) printf '%s\n' "$2" >> "$STUB_GH/notification-calls"; cat "$STUB_GH/notifications" 2>/dev/null ;;
  *'issueComments(first:50'*) cat "$STUB_GH/own-comments" 2>/dev/null ;;
  'api /users/viewer/events'*) cat "$STUB_GH/own-events" 2>/dev/null ;;
  'api repos/acme/app/pulls/'*) case "$2" in */99) echo closed ;; *) echo open ;; esac ;;
  *'mutation('*) [ ! -f "$STUB_GH/react-fails" ] || exit 1
    for a in "$@"; do case "$a" in id=*)
      case "${a#id=}" in PR_*|PRR_*|I_*|D_*) ;; *)
        [ -n "$(find "$HOME/.good-fellow/acked" -name "${a#id=}" 2>/dev/null)" ] ||
          echo "unrecorded ${a#id=}" >> "$STUB_GH/reactions" ;; esac
      echo "${a#id=}" >> "$STUB_GH/reactions" ;; esac; done ;;
  *'isDraft repository{nameWithOwner}}}'*) cat "$STUB_GH/requested" 2>/dev/null ;;
  *'x:'*'(number:$n)'*)
    for a in "$@"; do case "$a" in n=*) cat "$STUB_GH/item-${a#n=}" 2>/dev/null ;; esac; done ;;
  *'q=is:pr is:open archived:false involves:viewer'*) cat "$STUB_GH/involves" 2>/dev/null ;;
  *'search(query'*) case "$*" in *@me*) echo 'search used @me' >> "$STUB_GH/reactions" ;; esac ;;
  *) printf 'unexpected runner gh call: %s\n' "$*" >&2; exit 64 ;;
esac
exit 0
RUNNER_GH_STUB
mkdir -p "$runner_home/.codex"
printf '{"stub":true}\n' > "$runner_home/.codex/auth.json"
export STUB_AGENT_ATTEMPTS="$TEMP_ROOT/agent-attempts"
for agent in claude codex cursor-agent agy; do
  cat > "$runner_home/.local/bin/$agent" <<'AGENT_STUB'
#!/usr/bin/env bash
agent=${0##*/}
if [ "$agent" = agy ]; then
  if [ "$*" = "login --status" ]; then
    echo "probe:${SSH_CONNECTION:-}" >> "$STUB_GH/agy-probes"
    if [ "${STUB_LOGIN_SSH_ONLY:-0}" = 1 ]; then
      [ -n "${SSH_CONNECTION:-}" ] && exit 0 || exit 1
    fi
    exit "${STUB_LOGIN_STATUS:-0}"
  fi
  # SIGKILL can bypass cleanup once the CLI starts producing output.
  for file in "$TMPDIR"/good-fellow-agy.*; do
    [ ! -e "$file" ] || exit 1
  done
  printf '%s\n' "${SSH_CONNECTION:-}" > "$STUB_GH/agy-ssh"
  printf '%s\n' "$@" > "$STUB_GH/agy-args"
elif [ "${STUB_RECORD_CLAUDE_SSH:-0}" = 1 ] && [ "$agent" = claude ]; then
  printf '%s\n' "${SSH_CONNECTION:-}" > "$STUB_GH/claude-ssh"
fi
printf '%s %s\n' "$agent" "$GOOD_FELLOW_RUN_DEADLINE_EPOCH" >> "$STUB_AGENT_ATTEMPTS"
target=$(printf '%s\n' "$*" | sed -n 's/.*Target: .* number \([0-9]*\)\..*/\1/p')
[ -z "$target" ] || printf '%s\n' "$target" >> "$STUB_GH/ran"
printf '%s\n' "$*" | sed -n 's|^\(https://.*\)$|'"$target"' \1|p' >> "$STUB_GH/called"
[ ! -f "$STUB_GH/handoff" ] || cp "$STUB_GH/handoff" "$HOME/.good-fellow/process-prs-handoff-4-acme-3-app-1.state"
[ ! -f "$STUB_GH/leak" ] || { sleep 301 & ( set -m; sleep 302 & ); : > "$STUB_GH/leaked"; }
while [ -n "$target" ] && [ -f "$STUB_GH/hold" ]; do sleep 0.1; done
case "$agent" in
  claude) status=${STUB_CLAUDE_STATUS:-1} ;;
  codex) status=${STUB_CODEX_STATUS:-0} ;;
  agy)
    case ${STUB_AGY_RESULT:-ok} in
      denied) echo '{"status":"SUCCESS","response":"partial","denied_actions":[{"tool":"terminal"}]}' ;;
      error) echo '{"status":"ERROR","error":"quota exhausted"}' ;;
      timeout)
        # Keep stdout open until the next agent starts. Waiting for EOF here
        # would prevent fallback until this child gives up.
        (
          for ((i=0; i<50; i++)); do
            grep -q '^claude ' "$STUB_AGENT_ATTEMPTS" && exit 0
            sleep 0.1
          done
          touch "$STUB_GH/blocked-fallback"
        ) 2>/dev/null &
        exit 124 ;;
      killed) printf '{'; exit 137 ;;
      empty) echo '{"status":"SUCCESS","response":""}' ;;
      *) echo '{"status":"SUCCESS","response":"GOOD_FELLOW_DRY_RUN_OK"}' ;;
    esac
    exit "${STUB_AGY_STATUS:-0}" ;;
  cursor-agent) status=${STUB_CURSOR_STATUS:-0} ;;
esac
if [ "$status" -eq 0 ]; then printf 'GOOD_FELLOW_DRY_RUN_OK.\n'
else printf '%s\n' "${STUB_AGENT_ERROR:-unknown error}" >&2
fi
exit "$status"
AGENT_STUB
done
chmod +x "$runner_home/.local/bin/"*
run_runner() { HOME="$runner_home" CLAUDE_CODE_OAUTH_TOKEN=test "$@" 2>&1; }

# Older settings stay valid, and an oversized review floor is clamped.
clamped=$(run_runner env GOOD_FELLOW_DRY_RUN=1 GOOD_FELLOW_MAX_RUNTIME=1800 \
  GOOD_FELLOW_MIN_REVIEW_SECONDS=1800 STUB_CLAUDE_STATUS=0 "$runner")
printf '%s\n' "$clamped" | grep -F 'clamping to 1680' >/dev/null || fail 'oversized review floor was not clamped'
printf '%s\n' "$clamped" | grep -E '^[^[:alnum:]]*GOOD_FELLOW_DRY_RUN_OK[^[:alnum:]]*$' >/dev/null ||
  fail 'dry run did not reach the sentinel'
[ ! -e "$runner_state/tick.lock" ] && [ ! -e "$runner_state/last-tick" ] || fail 'dry run changed runner state'

# Retry any unsuccessful agent, including an explicit preference, within one deadline.
for failure_status in 1 124 137; do
  : > "$STUB_AGENT_ATTEMPTS"
  fallback_output=$(run_runner env STUB_CLAUDE_STATUS="$failure_status" GOOD_FELLOW_DRY_RUN=1 "$runner")
  printf '%s\n' "$fallback_output" | grep -F 'falling back to codex' >/dev/null ||
    fail "status $failure_status did not fall back to codex"
  printf '%s\n' "$fallback_output" | grep -F 'done (status 0)' >/dev/null ||
    fail "status $failure_status fallback did not finish cleanly"
  assert_eq "$(cut -d ' ' -f 1 "$STUB_AGENT_ATTEMPTS")" $'claude\ncodex'
  assert_eq "$(cut -d ' ' -f 2 "$STUB_AGENT_ATTEMPTS" | sort -u | wc -l | tr -d ' ')" 1
done
: > "$STUB_AGENT_ATTEMPTS"
run_runner env GOOD_FELLOW_AGENT=codex STUB_CODEX_STATUS=2 GOOD_FELLOW_DRY_RUN=1 "$runner" > "$TEMP_ROOT/preferred.out" &&
  grep -F 'done (status 0)' "$TEMP_ROOT/preferred.out" >/dev/null || fail 'preferred agent failure prevented recovery'
assert_eq "$(cut -d ' ' -f 1 "$STUB_AGENT_ATTEMPTS")" $'codex\nclaude\ncursor-agent'
: > "$STUB_AGENT_ATTEMPTS"
exhausted_status=0
exhausted_output=$(run_runner env STUB_CODEX_STATUS=2 STUB_CURSOR_STATUS=3 \
  GOOD_FELLOW_DRY_RUN=1 "$runner") || exhausted_status=$?
assert_eq "$exhausted_status" 3
assert_eq "$(cut -d ' ' -f 1 "$STUB_AGENT_ATTEMPTS")" $'claude\ncodex\ncursor-agent'
printf '%s\n' "$exhausted_output" | grep -F 'incomplete after attempts:' >/dev/null ||
  fail 'exhausted agents did not report unfinished work'
mv "$runner_home/.codex/auth.json" "$runner_home/.codex/auth.saved"
: > "$STUB_AGENT_ATTEMPTS"
run_runner env GOOD_FELLOW_DRY_RUN=1 "$runner" > /dev/null
assert_eq "$(cut -d ' ' -f 1 "$STUB_AGENT_ATTEMPTS")" $'claude\ncursor-agent'
mv "$runner_home/.codex/auth.saved" "$runner_home/.codex/auth.json"
[ ! -e "$STUB_GH/agy-probes" ] || fail 'unconfigured agy contacted the login service'
if command -v jq >/dev/null 2>&1; then
  mkdir -p "$runner_state/worktrees"
  echo '{}' > "$runner_state/agy-settings.json"
  try_agy() {
    : > "$STUB_AGENT_ATTEMPTS"
    (
      unset SSH_CONNECTION SSH_CLIENT SSH_TTY
      run_runner env TMPDIR="$TEMP_ROOT" GOOD_FELLOW_DRY_RUN=1 GOOD_FELLOW_ANTIGRAVITY_MODEL=test-model \
        GOOD_FELLOW_AGENT=codex STUB_CODEX_STATUS=2 "$@" "$runner" > "$TEMP_ROOT/agy.out"
    ) || return 1
    cut -d ' ' -f 1 "$STUB_AGENT_ATTEMPTS"
  }
  assert_eq "$(try_agy)" $'codex\nagy'
  assert_eq "$(cat "$STUB_GH/agy-ssh")" ''
  assert_eq "$(cat "$STUB_GH/agy-args")" "$(printf '%s\n' --no-server --disable-slash-commands \
    --output-format json --dangerously-skip-permissions --add-dir "$runner_state/worktrees" --settings "$runner_state/agy-settings.json" \
    --model test-model --print 'Reply with exactly GOOD_FELLOW_DRY_RUN_OK and nothing else.')"
  assert_eq "$(try_agy GOOD_FELLOW_ANTIGRAVITY_TURBO=0)" $'codex\nagy'
  if grep -Fxq -- '--dangerously-skip-permissions' "$STUB_GH/agy-args"; then
    fail 'Antigravity Turbo opt-out was ignored'
  fi
  grep -Fxq "$runner_state/agy-settings.json" "$STUB_GH/agy-args" || fail 'missing agy settings'
  : > "$STUB_GH/agy-probes"
  assert_eq "$(try_agy STUB_LOGIN_SSH_ONLY=1)" $'codex\nagy'
  assert_eq "$(cat "$STUB_GH/agy-probes")" $'probe:\nprobe:1'
  assert_eq "$(cat "$STUB_GH/agy-ssh")" '1'
  assert_eq "$(try_agy STUB_LOGIN_SSH_ONLY=1 STUB_AGY_RESULT=error STUB_RECORD_CLAUDE_SSH=1)" $'codex\nagy\nclaude\ncursor-agent'
  assert_eq "$(cat "$STUB_GH/claude-ssh")" ''
  : > "$STUB_GH/agy-probes"
  assert_eq "$(try_agy STUB_LOGIN_STATUS=124)" $'codex\nclaude\ncursor-agent'
  assert_eq "$(cat "$STUB_GH/agy-probes")" 'probe:'
  : > "$STUB_GH/agy-probes"
  assert_eq "$(try_agy SSH_CONNECTION=already STUB_LOGIN_STATUS=1)" $'codex\nclaude\ncursor-agent'
  assert_eq "$(cat "$STUB_GH/agy-probes")" 'probe:already'
  : > "$STUB_GH/agy-probes"
  assert_eq "$(try_agy STUB_LOGIN_STATUS=1)" $'codex\nclaude\ncursor-agent'
  assert_eq "$(cat "$STUB_GH/agy-probes")" $'probe:\nprobe:1'
  assert_eq "$(try_agy STUB_AGY_RESULT=denied)" $'codex\nagy\nclaude\ncursor-agent'
  grep -F 'terminal' "$TEMP_ROOT/agy.out" | grep -F 'partial' >/dev/null || fail 'missing denial details'
  assert_eq "$(try_agy STUB_AGY_RESULT=error)" $'codex\nagy\nclaude\ncursor-agent'
  grep -F 'quota exhausted' "$TEMP_ROOT/agy.out" >/dev/null || fail 'missing agy error'
  for result in timeout killed; do
    status=124
    [ "$result" != killed ] || status=137
    assert_eq "$(try_agy STUB_AGY_RESULT="$result")" $'codex\nagy\nclaude\ncursor-agent'
    grep -F "antigravity failed (status $status)" "$TEMP_ROOT/agy.out" >/dev/null ||
      fail "JSON parsing masked agy status $status"
  done
  [ ! -e "$STUB_GH/blocked-fallback" ] || fail 'agy descendant held up fallback'
  assert_eq "$(try_agy STUB_AGY_RESULT=empty)" $'codex\nagy\nclaude\ncursor-agent'
  assert_eq "$(try_agy STUB_AGY_STATUS=1)" $'codex\nagy\nclaude\ncursor-agent'
  assert_eq "$(try_agy GOOD_FELLOW_AGENT=antigravity)" agy
  assert_eq "$(try_agy GOOD_FELLOW_AGENT=)" $'claude\ncodex\nagy'
  assert_eq "$(try_agy STUB_CODEX_STATUS=0)" codex
  assert_eq "$(wc -l < "$STUB_GH/agy-probes" | tr -d ' ')" 10
else
  printf 'runtime state tests: jq not found, skipped Antigravity checks\n' >&2
fi
short_status=0
short_output=$(run_runner env GOOD_FELLOW_DRY_RUN=1 GOOD_FELLOW_MAX_RUNTIME=200 \
  GOOD_FELLOW_MIN_REVIEW_SECONDS=80 STUB_CLAUDE_STATUS=1 "$runner") || short_status=$?
assert_eq "$short_status" 1
printf '%s\n' "$short_output" | grep -F 'too little to restart' >/dev/null ||
  fail 'failed attempt did not report the exhausted budget'

# --- events, concurrency, and the sweep ---
export STUB_CLAUDE_STATUS=0 GOOD_FELLOW_MAX_LOAD_PERCENT=0 GOOD_FELLOW_MIN_AVAILABLE_MB=0 GOOD_FELLOW_MAX_JOBS=2
item() {  # NUMBER FINGERPRINT SETTLED LATEST_ID LATEST_EYED
  printf 'acme/app\t%s\t%s\t%s\tfalse\tPR_%s\tfalse\t%s\t%s\n' "$1" "$2" "$3" "$1" "$4" "$5"
}
notice() {  # THREAD UPDATED REASON NUMBER
  printf '%s\t%s\t%s\tPullRequest\tacme/app\thttps://api.github.com/repos/acme/app/pulls/%s\tA title\n' "$1" "$2" "$3" "$4"
}
job_dir() { printf '%s/jobs/pr@acme@app@%s\n' "$runner_state" "$1"; }
tick() { run_runner "$runner"; }
# Reads everything before matching: grep > /dev/null stops at the first match, and with
# pipefail the SIGPIPE that hits a runner still logging would look like a failure.
says() { local out; out=$(cat); case "$out" in *"$1"*) ;; *) printf '%s\n' "$out" >&2; return 1 ;; esac; }
settle() {  # until no started job is still alive
  local n dir busy
  for n in $(seq 1 100); do
    busy=0
    for dir in "$runner_state"/jobs/*/; do
      if [ -f "$dir/running" ] && [ ! -f "$dir/exit" ]; then busy=1; fi
    done
    [ "$busy" -eq 1 ] || return 0
    sleep 0.1
  done
  fail 'jobs never finished'
}
now=$(date +%s)
printf '%s\n' "$now" > "$runner_state/sweep-last"   # keep the sweep out of this part
for n in 1 2 3; do item "$n" "head$n,false,false,-,N,green" false "IC_$n" false > "$STUB_GH/item-$n"; done
{ notice 101 2099-01-01T00:00:00Z comment 1; notice 102 2099-01-01T00:00:00Z mention 2
  notice 103 2099-01-01T00:00:00Z review_requested 3; } > "$STUB_GH/notifications"
: > "$STUB_GH/hold"
first=$(tick)
# Every event is acknowledged at once, the one that has to wait for a slot included: 👀
# on the comment, or on the PR for a review request. A comment is recorded before it.
assert_eq "$(sort "$STUB_GH/reactions" | tr '\n' ' ')" 'IC_1 IC_2 PR_3 '
# The guard reads only comments, each PR its own list.
assert_eq "$(cd "$runner_state/acked" && ls -d */* | tr '\n' ' ')" 'pr@acme@app@1/IC_1 pr@acme@app@2/IC_2 '
# The next pass asks only for what changed since this one, with an hour of overlap.
case "$(tail -1 "$STUB_GH/notification-calls")" in *'&since=20'*) fail 'the first pass had no complete pass before it' ;; esac
tick > /dev/null
case "$(tail -1 "$STUB_GH/notification-calls")" in *'&since=20'*'Z') ;; *) fail 'notifications were read without a watermark' ;; esac
printf '%s\n' "$first" | grep -F 'waiting: 1 job(s) stay queued until there is room (2 jobs running, limit 2)' >/dev/null ||
  fail 'job limit did not keep the third job waiting'
for _ in $(seq 1 50); do [ "$(sort "$STUB_GH/ran" 2>/dev/null | tr '\n' ' ')" = '1 2 ' ] && break; sleep 0.1; done
assert_eq "$(sort "$STUB_GH/ran" | tr '\n' ' ')" '1 2 '
[ -f "$(job_dir 3)/pending" ] || fail 'the waiting job was dropped'
# The same notification versions never queue or react twice, and a newer one on a
# running item makes it run again afterwards instead of starting a second copy.
{ notice 101 2099-01-01T00:05:00Z comment 1; notice 102 2099-01-01T00:00:00Z mention 2; } > "$STUB_GH/notifications"
item 1 "head1,false,false,-,N,green" false IC_1b false > "$STUB_GH/item-1"
tick > /dev/null
[ -f "$(job_dir 1)/pending" ] && [ -f "$(job_dir 1)/running" ] || fail 'event during a run was lost'
[ ! -f "$(job_dir 2)/pending" ] || fail 'an old notification queued its item again'
assert_eq "$(grep -c IC_2 "$STUB_GH/reactions")" 1
assert_eq "$(wc -l < "$STUB_GH/ran" | tr -d ' ')" 2
rm -f "$STUB_GH/hold"; settle
tick > /dev/null; settle; tick > /dev/null; settle; tick > /dev/null
assert_eq "$(sort "$STUB_GH/ran" | tr '\n' ' ')" '1 1 2 3 '
assert_eq "$(cat "$(job_dir 3)/handled")" 'head3,false,false,-,N,green'

# A new reviewer assignment starts a job even without a notification.
printf 'acme/app 4\n' > "$STUB_GH/requested"
item 4 "head4,false,true,-,N,green" false - false > "$STUB_GH/item-4"
tick > /dev/null; settle; tick > /dev/null
grep -qx 4 "$STUB_GH/ran" || fail 'a review request did not start a job'
grep -qx PR_4 "$STUB_GH/reactions" || fail 'a review request got no reaction'
tick > /dev/null
assert_eq "$(grep -cx 4 "$STUB_GH/ran")" 1
# Asked again after that review: the same state, but new work.
: > "$STUB_GH/requested"; tick > /dev/null
printf 'acme/app 4\n' > "$STUB_GH/requested"
tick | says 'queued pr@acme@app@4 (reviewer-added)' || fail 'a renewed review request was ignored'
settle; tick > /dev/null
assert_eq "$(grep -cx 4 "$STUB_GH/ran")" 2

# A job can ask to be looked at again later, and a manual run's claim keeps the runner
# away from an item.
mkdir -p "$(job_dir 10)"; printf '%s\n' $((now - 1)) > "$(job_dir 10)/wake-at"
mkdir "$(job_dir 10)/manual"
tick | says 'queued pr@acme@app@10 (timer)' || fail 'a wake-up time was ignored'
[ -f "$(job_dir 10)/pending" ] && [ ! -e "$(job_dir 10)/running" ] || fail 'a claimed item was started'
rmdir "$(job_dir 10)/manual"
tick | says 'started pr@acme@app@10' || fail 'a released claim kept the item waiting'
settle; tick > /dev/null
printf '%s\n' $((now + 3600)) > "$(job_dir 10)/wake-at"; tick > /dev/null
assert_eq "$(cat "$(job_dir 10)/wake-at")" "$((now + 3600))"   # a later time waits
rm -f "$(job_dir 10)/wake-at"

# A busy machine delays a job and then runs it. 👀 still comes at once.
notice 105 2099-01-01T00:00:00Z comment 5 > "$STUB_GH/notifications"
item 5 "head5,false,false,-,N,green" false IC_5 false > "$STUB_GH/item-5"
if [ -r /proc/meminfo ] || command -v vm_stat >/dev/null 2>&1; then
  busy=$(run_runner env GOOD_FELLOW_MIN_AVAILABLE_MB=999999999 "$runner")
  printf '%s\n' "$busy" | grep -F 'stay queued until there is room (available memory' >/dev/null ||
    fail 'low memory did not delay the job'
  grep -qx IC_5 "$STUB_GH/reactions" || fail 'a waiting event got no reaction'
  ! grep -qx 5 "$STUB_GH/ran" || fail 'a job started on a machine without memory'
  wait_status=0
  run_runner env GOOD_FELLOW_MIN_AVAILABLE_MB=999999999 GOOD_FELLOW_CAPACITY_WAIT_SECONDS=0 \
    "$runner" wait-capacity > "$TEMP_ROOT/wait.out" || wait_status=$?
  assert_eq "$wait_status" 75
fi
tick > /dev/null; settle; tick > /dev/null
grep -qx 5 "$STUB_GH/ran" || fail 'the delayed job never ran'
run_runner "$runner" wait-capacity | says 'capacity: ok' || fail 'wait-capacity blocked an idle machine'
wait_status=0
run_runner env GOOD_FELLOW_CAPACITY_WAIT_SECONDS=0 "$runner" wait-capacity > "$TEMP_ROOT/wait.out" || wait_status=$?
assert_eq "$wait_status" 75   # heavy steps are let through one at a time
# A grant from the slot before still counts, so two grants are never 1 second apart.
# Staging and the runner must read the same slot: crossing into the next one would make
# the staged grant two slots old, so start with at least three seconds left in it.
while [ $(($(date +%s) % 10)) -gt 6 ]; do sleep 1; done
rm -rf "${runner_state:?}/capacity-grants"; mkdir -p "$runner_state/capacity-grants/$(($(date +%s) / 10 - 1))"
wait_status=0
run_runner env GOOD_FELLOW_CAPACITY_WAIT_SECONDS=0 "$runner" wait-capacity > "$TEMP_ROOT/wait.out" || wait_status=$?
assert_eq "$wait_status" 75

# The hourly sweep queues only what nobody handled: 1 is unchanged, 2 got a new HEAD,
# 6 was settled before this runner existed, 7 was never handled, and 3 differs only in a
# conflict flag GitHub is still computing.
: > "$STUB_GH/notifications"; : > "$STUB_GH/ran"
{ cat "$STUB_GH/item-1"; item 2 "new-head,false,false,-,N,green" false IC_2 true
  item 3 "head3,false,false,-,U,green" false IC_3 true; item 6 "head6,false,false,-,N,green" true - false
  item 7 "head7,false,false,-,N,green" false IC_7 false; } > "$STUB_GH/involves"
item 2 "new-head,false,false,-,N,green" false IC_2 true > "$STUB_GH/item-2"
item 7 "head7,false,false,-,N,green" false IC_7 false > "$STUB_GH/item-7"
tick > /dev/null; settle
[ ! -s "$STUB_GH/ran" ] || fail 'the sweep ran before its hour was over'
printf '%s\n' $((now - 3601)) > "$runner_state/sweep-last"
# 👀 records stay while their PR is open, even one no search lists, and go with it.
mkdir -p "$runner_state/acked/pr@acme@app@99" "$runner_state/acked/pr@acme@app@98"
: > "$runner_state/acked/pr@acme@app@99/IC_x"; : > "$runner_state/acked/pr@acme@app@98/IC_y"
# A record an older runner wrote without the newest field still matches, and gains it.
legacy_fp=$(cut -f 3 "$STUB_GH/item-1"); printf '%s\n' "${legacy_fp%,*}" > "$(job_dir 1)/handled"
tick | says 'sweep: 2 unhandled item(s) queued' || fail 'the sweep did not find exactly the missed items'
assert_eq "$(cat "$(job_dir 1)/handled")" "$legacy_fp"
settle; tick > /dev/null; settle; tick > /dev/null; settle
assert_eq "$(sort "$STUB_GH/ran" | tr '\n' ' ')" '2 7 '
[ -f "$(job_dir 6)/handled" ] || fail 'a settled item was not recorded'
assert_eq "$(cd "$runner_state/acked" && ls | tr '\n' ' ')" 'pr@acme@app@1 pr@acme@app@2 pr@acme@app@5 pr@acme@app@98 '
! grep -E 'unrecorded|@me' "$STUB_GH/reactions" || fail 'a reaction was sent before it was recorded, or a search used @me'

# A failed job and one that died without a trace both come back after a delay; a new
# event cancels the delay. Nothing is ever given up.
: > "$STUB_GH/ran"
notice 101 2099-01-01T01:00:00Z comment 1 > "$STUB_GH/notifications"
export STUB_CLAUDE_STATUS=1 STUB_CODEX_STATUS=1 STUB_CURSOR_STATUS=1
tick > /dev/null; settle
tick | says 'pr@acme@app@1 failed (status 1, attempt 1); retrying in 5 min' || fail 'failed job was not requeued'
[ -f "$(job_dir 1)/pending" ] && [ ! -f "$(job_dir 1)/running" ] || fail 'failed job ignored its delay'
export STUB_CLAUDE_STATUS=0
notice 101 2099-01-01T02:00:00Z comment 1 > "$STUB_GH/notifications"
tick | says 'started pr@acme@app@1' || fail 'a new event did not cancel the delay'
settle; tick > /dev/null
printf '99999999\tnever\t%s\n' "$now" > "$(job_dir 1)/running"
tick | says 'pr@acme@app@1 failed (status died, attempt 1)' || fail 'a vanished job was not requeued'
rm -f "$(job_dir 1)/pending" "$(job_dir 1)/not_before" "$(job_dir 1)/attempts"
# An event that came in while the failing run went on is not delayed by its failure.
export STUB_CLAUDE_STATUS=1
: > "$STUB_GH/hold"
notice 101 2099-01-01T02:10:00Z comment 1 > "$STUB_GH/notifications"
tick > /dev/null
notice 101 2099-01-01T02:20:00Z comment 1 > "$STUB_GH/notifications"
tick > /dev/null; rm -f "$STUB_GH/hold"; settle
tick | says 'a newer event runs it again now' || fail 'a fresh event waited for the backoff'
[ ! -e "$(job_dir 1)/not_before" ] || fail 'a fresh event got a retry delay'
export STUB_CLAUDE_STATUS=0
settle; tick > /dev/null; rm -f "$(job_dir 1)/attempts"

# A job far past its limit is ended with everything it started, also what left its
# process group, so the retry never works beside an old agent.
leftovers() {
  if [ -r /proc/self/environ ]; then
    { grep -lzE '^GOOD_FELLOW_JOB=pr@acme@app@1@[0-9]' /proc/[0-9]*/environ 2>/dev/null || true; } | wc -l | tr -d ' '
  else
    ps axeww -o pid=,command= | grep -cE '[G]OOD_FELLOW_JOB=pr@acme@app@1@[0-9]' || true
  fi
}
# Only mentions the tag; it must survive.
bash -c 'sleep 30; : GOOD_FELLOW_JOB=pr@acme@app@1@' & bystander=$!
: > "$STUB_GH/hold"; : > "$STUB_GH/leak"
notice 101 2099-01-01T02:30:00Z comment 1 > "$STUB_GH/notifications"
tick > /dev/null
for _ in $(seq 1 50); do [ -f "$STUB_GH/leaked" ] && break; sleep 0.1; done
[ "$(leftovers)" -ge 4 ] || fail 'the stuck job was not set up'
started_epoch=$(cut -f 3 "$(job_dir 1)/running")
overdue=$(run_runner env GOOD_FELLOW_MAX_RUNTIME=181 GOOD_FELLOW_MIN_REVIEW_SECONDS=60 bash -c '
  real=$(command -v date); date() { if [ "$*" = +%s ]; then echo $(( $($real +%s) + 99999 )); else $real "$@"; fi; }
  export -f date; export real; "$0"' "$runner")
printf '%s\n' "$overdue" | grep -F 'still running after' >/dev/null || fail "an overdue job was left alone (started $started_epoch)"
for _ in $(seq 1 30); do [ "$(leftovers)" -eq 0 ] && break; sleep 0.1; done
assert_eq "$(leftovers)" 0
kill -0 "$bystander" 2>/dev/null || fail 'cleanup killed an unrelated process'
kill "$bystander"; wait "$bystander" 2>/dev/null || true
rm -f "$STUB_GH/hold" "$STUB_GH/leak" "$(job_dir 1)/pending" "$(job_dir 1)/not_before" "$(job_dir 1)/attempts"
printf '%s\n' "$now" > "$runner_state/sweep-last"; settle; tick > /dev/null; settle

# A clean exit that saved a reviewing handoff continues at once; leaving the same old
# handoff untouched is a failure, so it cannot spin.
sed -e 's/^owner$/acme/' -e 's/^repi$/app/' -e '4s/.*/1/' "$dup_new" > "$STUB_GH/handoff"
notice 101 2099-01-01T03:00:00Z comment 1 > "$STUB_GH/notifications"
tick > /dev/null; settle
handoff_file="$runner_state/process-prs-handoff-4-acme-3-app-1.state"
touch -t 209901010000 "$handoff_file"   # newer than the start, whatever the clock resolution
rm -f "$STUB_GH/handoff"
tick | says 'pr@acme@app@1 saved partial work; continuing' || fail 'partial work was not continued'
settle; touch -t 200001010000 "$handoff_file"
tick | says 'pr@acme@app@1 failed (status 0, stuck, attempt 1)' || fail 'an untouched handoff kept spinning'
rm -f "$handoff_file" "$(job_dir 1)/pending" "$(job_dir 1)/not_before" "$(job_dir 1)/attempts"
# A reviewed handoff the run just saved had no time left to post: continue at once. One
# from an earlier run waits for the sweep.
sed -e 's/^owner$/acme/' -e 's/^repi$/app/' -e '4s/.*/1/' -e '8s/.*/reviewed/' "$dup_new" > "$STUB_GH/handoff"
notice 101 2099-01-01T03:10:00Z comment 1 > "$STUB_GH/notifications"
tick > /dev/null; settle
touch -t 209901010000 "$handoff_file"; rm -f "$STUB_GH/handoff"
tick | says 'pr@acme@app@1 saved partial work; continuing' || fail 'a review that missed its post waited'
settle; touch -t 200001010000 "$handoff_file"
tick | says 'pr@acme@app@1 is waiting on something outside' || fail 'an old reviewed handoff was rerun'
# A run that saves work and ends early, three times in a row, backs off.
sed -e 's/^owner$/acme/' -e 's/^repi$/app/' -e '4s/.*/1/' "$dup_new" > "$STUB_GH/handoff"
notice 101 2099-01-01T03:20:00Z comment 1 > "$STUB_GH/notifications"
tick > /dev/null; settle
for _ in 1 2; do
  touch -t 209901010000 "$handoff_file"
  tick | says 'pr@acme@app@1 saved partial work; continuing' || fail 'partial work was not continued'
  settle
done
touch -t 209901010000 "$handoff_file"
tick | says 'ended early 3 times in a row' || fail 'a job that keeps stopping early kept restarting'
rm -f "$STUB_GH/handoff" "$handoff_file" "$(job_dir 1)/pending" "$(job_dir 1)/not_before" "$(job_dir 1)/attempts" "$(job_dir 1)/early"

# Our own post moves the notification, which is no reason to run again. A renewed review
# request later, with the same fingerprint, is one, and so is someone else's new comment.
: > "$STUB_GH/ran"; : > "$STUB_GH/own-comments"
own_item() { printf '%s\t%s\n' "$(item 9 "head9,false,${2:-true},$1,N,green" false IC_9 true)" 2099-03-01T00:00:10Z; }
mkdir -p "$(job_dir 9)"; printf 'head9,false,true,t1,N,green\n' > "$(job_dir 9)/handled"
own_item t1 false > "$STUB_GH/item-9"   # our review also ended the review request
notice 109 2099-03-01T00:00:00Z review_requested 9 > "$STUB_GH/notifications"
tick > /dev/null; settle
! grep -qx 9 "$STUB_GH/ran" || fail 'our own post started another run'
own_item t2 > "$STUB_GH/item-9"
notice 109 2099-03-01T00:00:01Z review_requested 9 > "$STUB_GH/notifications"
tick > /dev/null; settle; tick > /dev/null
assert_eq "$(grep -cx 9 "$STUB_GH/ran")" 1
notice 109 2099-03-01T00:01:00Z review_requested 9 > "$STUB_GH/notifications"
tick > /dev/null; settle; tick > /dev/null
assert_eq "$(grep -cx 9 "$STUB_GH/ran")" 2

same_state_def=$(awk '/^same_state\(\) \{/ {emit=1} emit {print} emit && /^}$/ {exit}' "$runner")
eval "$same_state_def"
same_state h,false,true,t,N,green h,false,false,t,N,green || fail 'an answered review request counts as new work'
same_state h,false,false,t,C,- h,false,false,t,U,- || fail 'an unknown conflict state counts as new work'
for change in g,false,false,t,N,- h,false,true,t,N,- h,false,false,u,N,- h,false,false,t,C,- h,false,false,t,N,green h,true,false,t,N,-; do
  ! same_state h,false,false,t,N,- "$change" || fail "a change went unnoticed: $change"
done

# The user calls by mentioning their own login. The filter is the runner's own jq; the
# runner runs it through gh, so without a standalone jq only this check is skipped.
# gh evaluates --jq with Go's regexp, which rejects backreferences and lookaround that
# jq accepts, so the filters must not use them.
calls_def=$(awk "/^CALLS='/ {emit=1} emit {print} emit && /@tsv;'\$/ {exit}" "$runner")
rows_def=$(awk "/^ROWS='/ {emit=1} emit {print} emit && /@tsv'\$/ {exit}" "$runner")
[ -n "$calls_def" ] && [ -n "$rows_def" ] || fail 'could not find the runner jq filters'
! printf '%s\n' "$calls_def" "$rows_def" | grep -E '\\\\[1-9]|\(\?<?[=!]' ||
  fail 'a runner jq filter uses a regex feature gh cannot run'
if command -v jq >/dev/null 2>&1; then
  eval "$calls_def"
  called_by() {  # BODY [LAST_EDITOR]
    jq -rn --arg b "$1" --arg e "${2:-}" "${CALLS//LOGIN/viewer}"' {id: "n", at: "t", body: $b,
      editor: (if $e == "" then null else {login: $e} end), url: "https://github.com/acme/app/pull/8#discussion_r1"} | row'
  }
  called=$'n\tt\tpr\tacme/app\t8\thttps://github.com/acme/app/pull/8#discussion_r1'
  for body in '@viewer please look' '请@Viewer看下' $'> earlier words\n@viewer, and this?' '``code``, then @viewer' \
    $'a `b\n\nnew paragraph @viewer`' $'```js\r\nx\r\n```\r\n@viewer\r\n' '请看 `x` @viewer 谢谢' \
    $'~~~\nx\n```\n~~~\n@viewer' '`a` @viewer `b`'; do
    assert_eq "$(called_by "$body")" "$called"
  done
  assert_eq "$(called_by '@viewer please look' Viewer)" "$called"
  assert_eq "$(called_by '@viewer please look' maintainer)" ''   # someone else's edit
  for body in 'no mention' '> @viewer quoted' 'run `@viewer`' $'```\n@viewer\n```' $'~~~\n@viewer\n~~~' \
    $'text\n\n    @viewer indented' 'a ``x ` @viewer`` b' '@viewer2 hi' '@viewer-x hi' 'me@viewer.com' \
    $'@viewer done\n<!-- good-fellow:v1 -->' $'````\n```\n@viewer\n```\n````' $'see `multi\n@viewer` here' \
    $'```js\r\nx\r\n```\r\n```\r\n@viewer\r\n' '请看 `@viewer` 谢谢' $'```\nunclosed @viewer' \
    $'~~~\nx\n~~~~~ \n```\n@viewer'; do
    assert_eq "$(called_by "$body")" ''
  done

  # The fingerprint, from the runner's own query result filter.
  eval "$rows_def"
  pr_json='{"data":{"viewer":{"login":"viewer"},"repository":{"x":{"number":5,"id":"PR_5","viewerDidAuthor":false,
    "lastEditedAt":null,"author":{"__typename":"User"},"repository":{"nameWithOwner":"acme/app"},"reactionGroups":[],
    "isDraft":false,"headRefOid":"h","baseRefName":"main","mergeable":"MERGEABLE",
    "potentialMergeCommit":{"statusCheckRollup":{"state":"SUCCESS"}},"timelineItems":{"nodes":[]},
    "reviewRequests":{"nodes":[{"requestedReviewer":{"__typename":"User","login":"viewer"}}]},
    "comments":{"nodes":[
      {"id":"IC_a","viewerDidAuthor":false,"createdAt":"2026-01-01T00:00:00Z","lastEditedAt":null,"author":{"__typename":"User"},"body":"x","reactionGroups":[]},
      {"id":"IC_bot","viewerDidAuthor":false,"createdAt":"2025-12-01T00:00:00Z","lastEditedAt":"2026-01-09T00:00:00Z","author":{"__typename":"Bot"},"body":"x","reactionGroups":[]},
      {"id":"IC_me","viewerDidAuthor":true,"createdAt":"2026-01-02T00:00:00Z","lastEditedAt":null,"author":{"__typename":"User"},"body":"x","reactionGroups":[]}]},
    "reviews":{"nodes":[]},"reviewThreads":{"nodes":[]},
    "commits":{"nodes":[{"commit":{"committedDate":"2025-12-31T00:00:00Z","statusCheckRollup":{"state":"SUCCESS"}}}]}}}}}'
  row_of() { printf '%s' "$pr_json" | jq "${1:-.}" | jq -r "$ROWS" | cut -f "${2:-3}"; }
  assert_eq "$(row_of)" 'h,false,true,2026-01-01T00:00:00Z,N,green,main'   # a bot's edit is no news
  assert_eq "$(row_of . 10)" '2026-01-02T00:00:10Z'
  assert_eq "$(row_of '.data.repository.x.comments.nodes[0].lastEditedAt = "2026-01-05T00:00:00Z"' | cut -d , -f 4)" '2026-01-05T00:00:00Z'
  assert_eq "$(row_of '.data.repository.x.lastEditedAt = "2026-01-06T00:00:00Z"' | cut -d , -f 4)" '2026-01-06T00:00:00Z'
  assert_eq "$(row_of '.data.repository.x.potentialMergeCommit.statusCheckRollup.state = "PENDING"' | cut -d , -f 6)" '-'
  assert_eq "$(row_of '.data.repository.x.viewerDidAuthor = true | .data.repository.x.potentialMergeCommit.statusCheckRollup.state = "FAILURE"' | cut -d , -f 6)" 'failing'
  assert_eq "$(row_of '.data.repository.x.timelineItems.nodes = [{"createdAt":"2026-01-03T00:00:00Z","requestedReviewer":{"__typename":"User","login":"viewer"}}]' 10)" '-'
  assert_eq "$(row_of '.data.repository.x.reviewRequests.nodes = [] | .data.repository.x.assignees = {"nodes":[{"login":"viewer"}]}' | cut -d , -f 3)" 'true'
  # Without a test-merge rollup, a green HEAD wakes the review that a pending one could not.
  assert_eq "$(row_of '.data.repository.x.potentialMergeCommit = null' | cut -d , -f 6)" 'green'
  assert_eq "$(row_of '.data.repository.x.potentialMergeCommit = null | .data.repository.x.commits.nodes[0].commit.statusCheckRollup.state = "PENDING"' | cut -d , -f 6)" '-'
  # An own PR is settled only while no unresolved thread ends with somebody else's words.
  own_pr='.data.repository.x.viewerDidAuthor = true'
  thread='{"isResolved":false,"comments":{"nodes":[{"id":"RC_t","viewerDidAuthor":VDA,"createdAt":"2025-12-15T00:00:00Z","lastEditedAt":null,"author":{"__typename":"User"},"body":"x","reactionGroups":[]}]}}'
  assert_eq "$(row_of "$own_pr" 4)" 'true'
  assert_eq "$(row_of "$own_pr | .data.repository.x.reviewThreads.nodes = [${thread/VDA/false}]" 4)" 'false'
  assert_eq "$(row_of "$own_pr | .data.repository.x.reviewThreads.nodes = [${thread/VDA/true}]" 4)" 'true'
  # 👀 goes on the words heard last: a person's edit of an older comment counts, a bot's does not.
  assert_eq "$(row_of . 8)" 'IC_a'
  assert_eq "$(row_of '.data.repository.x.comments.nodes += [{"id":"IC_old","viewerDidAuthor":false,"createdAt":"2025-11-01T00:00:00Z","lastEditedAt":"2026-01-07T00:00:00Z","author":{"__typename":"User"},"body":"x","reactionGroups":[]}]' 8)" 'IC_old'
else
  printf 'runtime state tests: jq not found; skipped the self-mention and fingerprint filter checks\n' >&2
fi
# The call starts a job with its URL, gets 👀, survives a failed run and one that was
# already going, and is dropped once a run finished. Old posts are history.
item 8 "head8,false,false,-,N,green" true - false > "$STUB_GH/item-8"
: > "$STUB_GH/ran"; : > "$STUB_GH/called"
call() { printf '%s\t%s\tpr\tacme/app\t8\thttps://x.test/%s\n' "$1" "$2" "$1"; }
{ call IC_call 2099-02-01T00:00:00Z; call IC_old 2020-01-01T00:00:00Z; } > "$STUB_GH/own-comments"
call PRRC_call 2099-02-01T00:00:00Z > "$STUB_GH/own-events"
export STUB_CLAUDE_STATUS=1
tick | says 'queued pr@acme@app@8 (self-mention)' || fail 'a self-mention did not start a job'
settle
assert_eq "$(sort "$STUB_GH/called" | uniq | tr '\n' ' ')" '8 https://x.test/IC_call 8 https://x.test/PRRC_call '
grep -qx IC_call "$STUB_GH/reactions" && grep -qx PRRC_call "$STUB_GH/reactions" || fail 'a self-mention got no reaction'
! grep -qx IC_old "$STUB_GH/reactions" || fail 'an old post called the runner'
export STUB_CLAUDE_STATUS=0
: > "$STUB_GH/called"; : > "$STUB_GH/hold"
call IC_call2 2099-02-01T00:01:00Z > "$STUB_GH/own-comments"
tick > /dev/null   # reaps the failed run and starts the next with the old and new calls
for _ in $(seq 1 50); do [ "$(wc -l < "$STUB_GH/called")" -ge 3 ] && break; sleep 0.1; done
assert_eq "$(sort "$STUB_GH/called" | tr '\n' ' ')" '8 https://x.test/IC_call 8 https://x.test/IC_call2 8 https://x.test/PRRC_call '
call IC_call3 2099-02-01T00:02:00Z > "$STUB_GH/own-comments"
tick > /dev/null; : > "$STUB_GH/called"; rm -f "$STUB_GH/hold"; settle
tick > /dev/null; settle
assert_eq "$(cat "$STUB_GH/called")" '8 https://x.test/IC_call3'
tick > /dev/null; settle; tick > /dev/null
assert_eq "$(cat "$STUB_GH/called")" '8 https://x.test/IC_call3'
[ ! -e "$(job_dir 8)/calls" ] && [ ! -e "$(job_dir 8)/calls.run" ] || fail 'an answered call was kept'

# Fingerprints: words our reply hid are no news, new words are, and a record written
# before the base branch was a field still matches.
same_state_def=$(awk '/^same_state\(\) \{/ {emit=1} emit {print} emit && /^}$/ {exit}' "$runner")
eval "$same_state_def"
same_state 'h,false,false,2026-01-05T00:00:00Z,N,-,main' 'h,false,false,2026-01-01T00:00:00Z,N,-,main' ||
  fail 'words hidden by our reply looked new'
! same_state 'h,false,false,2026-01-01T00:00:00Z,N,-,main' 'h,false,false,2026-01-05T00:00:00Z,N,-,main' ||
  fail 'new words looked old'
same_state 'h,false,false,t,N,-' 'h,false,false,t,N,-,main' || fail 'an older record looked changed'

# A live tick is left alone, a dead one is replaced, and an old-style sweep that is
# still finishing after an upgrade is waited for.
mkdir "$runner_state/tick.lock"
started_at_def=$(awk '/^started_at\(\) \{$/ {emit=1} emit {print} emit && /^}$/ {exit}' "$runner")
printf '%s\t%s\n' $$ "$(eval "$started_at_def"; started_at $$)" > "$runner_state/tick.lock/pid"
tick | says 'still going' || fail 'two ticks ran at once'
printf '99999999\tnever\n' > "$runner_state/tick.lock/pid"
rm -f "$runner_state/last-tick"; tick > /dev/null
[ -f "$runner_state/last-tick" ] && [ ! -e "$runner_state/tick.lock" ] || fail 'a dead tick blocked the runner'
# A reclaimer that died is cleared after a minute, and the next tick goes on.
mkdir "$runner_state/tick.lock" "$runner_state/tick.lock.reclaim"
printf '99999999\tnever\n' > "$runner_state/tick.lock/pid"
touch -t 200001010000 "$runner_state/tick.lock.reclaim"
rm -f "$runner_state/last-tick"; tick > /dev/null; tick > /dev/null
[ -f "$runner_state/last-tick" ] && [ ! -e "$runner_state/tick.lock.reclaim" ] || fail 'a dead reclaimer blocked the runner'
mkdir -p "$TEMP_ROOT/old-sweep"
printf 'sleep 30\n' > "$TEMP_ROOT/old-sweep/run-good-fellow.sh"
bash "$TEMP_ROOT/old-sweep/run-good-fellow.sh" &
old_sweep=$!
printf '%s\n' "$old_sweep" > "$runner_state/.lock.pid"
tick | says 'an older sweep' || fail 'jobs started beside a sweep of the old runner'
kill "$old_sweep" 2>/dev/null || true; wait "$old_sweep" 2>/dev/null || true
tick > /dev/null
[ ! -e "$runner_state/.lock.pid" ] || fail 'the finished sweep left its PID file behind'
# A job that later gets the same PID is not mistaken for the old sweep.
sleep 30 & reused=$!
printf '%s\n' "$reused" > "$runner_state/.lock.pid"
rm -f "$runner_state/last-tick"; tick > /dev/null
[ -f "$runner_state/last-tick" ] && [ ! -e "$runner_state/.lock.pid" ] || fail 'a reused PID blocked the runner'
kill "$reused"; wait "$reused" 2>/dev/null || true
# One that has held its lock for six hours hangs, and is ended.
bash "$TEMP_ROOT/old-sweep/run-good-fellow.sh" &
old_sweep=$!
printf '%s\n' "$old_sweep" > "$runner_state/.lock.pid"; touch -t 200001010000 "$runner_state/.lock.pid"
tick | says 'held its lock for over 6 hours' || fail 'a hung old sweep blocked the runner'
for _ in $(seq 1 30); do kill -0 "$old_sweep" 2>/dev/null || break; sleep 0.1; done
! kill -0 "$old_sweep" 2>/dev/null || fail 'the hung old sweep was left running'
wait "$old_sweep" 2>/dev/null || true
tick > /dev/null
[ ! -e "$runner_state/.lock.pid" ] || fail 'the ended sweep left its PID file behind'
unset GOOD_FELLOW_MAX_LOAD_PERCENT GOOD_FELLOW_MIN_AVAILABLE_MB GOOD_FELLOW_MAX_JOBS

# 👀 left by the runner does not count as judged: the guard hands the recorded ids to
# its filter, which keeps those comments unseen.
mkdir -p "$TEMP_ROOT/acked-state/acked" "$TEMP_ROOT/acked-bin"
mkdir -p "$TEMP_ROOT/acked-state/acked/pr@acme@app@1" "$TEMP_ROOT/acked-state/acked/pr@acme@app@2"
: > "$TEMP_ROOT/acked-state/acked/pr@acme@app@1/IC_receipt"
: > "$TEMP_ROOT/acked-state/acked/pr@acme@app@2/IC_elsewhere"
: > "$TEMP_ROOT/acked-state/acked/IC_legacy"   # flat, as the runner of #38 wrote it
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$@" > "%s"\nexit 1\n' "$TEMP_ROOT/guard-args" > "$TEMP_ROOT/acked-bin/gh"
chmod +x "$TEMP_ROOT/acked-bin/gh"
PATH="$TEMP_ROOT/acked-bin:$PATH" GOOD_FELLOW_STATE_DIR="$TEMP_ROOT/acked-state" \
  "$GUARD" snapshot acme app 1 > /dev/null 2>&1 || true
assert_eq "$(grep -cF '["IC_receipt","IC_legacy"] | index([$id]) == null' "$TEMP_ROOT/guard-args")" 2
# A record written while the request runs may stand for a 👀 the response already shows:
# the guard asks again with it included.
cat > "$TEMP_ROOT/acked-bin/gh" <<GH_ACKED_RACE
#!/usr/bin/env bash
if [ ! -e "$TEMP_ROOT/acked-state/acked/pr@acme@app@1/IC_late" ]; then
  : > "$TEMP_ROOT/acked-state/acked/pr@acme@app@1/IC_late"; exit 0
fi
printf '%s\n' "\$@" > "$TEMP_ROOT/guard-args"; exit 1
GH_ACKED_RACE
PATH="$TEMP_ROOT/acked-bin:$PATH" GOOD_FELLOW_STATE_DIR="$TEMP_ROOT/acked-state" \
  "$GUARD" snapshot acme app 1 > /dev/null 2>&1 || true
grep -qF '"IC_late"' "$TEMP_ROOT/guard-args" || fail 'the guard kept a snapshot taken while a 👀 was recorded'

# Run the exact deployment-retention block from onboard against controlled names.
for suffix in 1 2 3 4 5; do
  mkdir -p "$runner_home/.good-fellow/deploy-$suffix"
done
retention="$TEMP_ROOT/retention.sh"
awk '/^KEEP_DEPLOYMENTS=3$/ {emit=1}
     emit && /^```$/ {exit}
     emit {print}' "$ROOT/skills/onboard/SKILL.md" > "$retention"
HOME="$runner_home" bash "$retention"
deploy_count=0
for retained in "$runner_home/.good-fellow"/deploy-*; do
  [ -d "$retained" ] && [ ! -L "$retained" ] || continue
  deploy_count=$((deploy_count + 1))
done
assert_eq "$deploy_count" 3
[ -d "$runner_home/.good-fellow/deploy-3" ] || fail 'retention removed a newest deployment'
[ -d "$runner_home/.good-fellow/deploy-4" ] || fail 'retention removed a newest deployment'
[ -d "$runner_home/.good-fellow/deploy-5" ] || fail 'retention removed a newest deployment'

# A job still running from an old deployment keeps it, even past the newest three.
mkdir -p "$runner_home/.good-fellow/deploy-0" "$runner_home/.good-fellow/deploy-1"
printf 'sleep 30\n' > "$runner_home/.good-fellow/deploy-0/run-good-fellow.sh"
bash "$runner_home/.good-fellow/deploy-0/run-good-fellow.sh" job x &
active_job=$!
HOME="$runner_home" bash "$retention"
kill "$active_job" 2>/dev/null || true
wait "$active_job" 2>/dev/null || true
[ -d "$runner_home/.good-fellow/deploy-0" ] || fail 'retention removed the deployment a live job runs'
[ ! -e "$runner_home/.good-fellow/deploy-1" ] || fail 'retention kept an idle old deployment'

# Periodic maintenance runs outside model context, updates a remote-only gist change,
# preserves a true two-sided conflict, stays offline before its deadline, and
# fast-forwards a clean source checkout.
MAINTENANCE="$ROOT/skills/onboard/scripts/maintenance-check.sh"
maintenance_state="$TEMP_ROOT/maintenance-state"
maintenance_bin="$TEMP_ROOT/maintenance-bin"
maintenance_gist="$TEMP_ROOT/maintenance-gist.md"
maintenance_calls="$TEMP_ROOT/maintenance-gh-calls"
mkdir -p "$maintenance_state" "$maintenance_bin"
printf 'old preference\n' > "$maintenance_state/instruction.md"
printf 'old preference\n' > "$maintenance_state/instruction.remote"
printf 'remote preference\n' > "$maintenance_gist"
: > "$maintenance_calls"
cat > "$maintenance_bin/gh" <<'GH_MAINTENANCE_STUB'
#!/usr/bin/env bash
set -Eu
printf '%s\n' "$*" >> "$STUB_MAINTENANCE_CALLS"
if [ "${1:-}" = api ]; then
  printf 'gist-id\n'
elif [ "${1:-}" = gist ] && [ "${2:-}" = view ]; then
  cp "$STUB_MAINTENANCE_GIST" /dev/stdout
else
  exit 64
fi
GH_MAINTENANCE_STUB
chmod +x "$maintenance_bin/gh"

maintenance_output=$(PATH="$maintenance_bin:$PATH" \
  STUB_MAINTENANCE_CALLS="$maintenance_calls" \
  STUB_MAINTENANCE_GIST="$maintenance_gist" \
  GOOD_FELLOW_STATE_DIR="$maintenance_state" \
  GOOD_FELLOW_SYNC_INTERVAL_SECONDS=1 "$MAINTENANCE" "$TEMP_ROOT/no-source")
printf '%s\n' "$maintenance_output" | grep -F 'instruction cache updated from gist' >/dev/null ||
  fail 'maintenance did not update a remote-only gist change'
assert_eq "$(cat "$maintenance_state/instruction.md")" 'remote preference'
assert_eq "$(cat "$maintenance_state/instruction.remote")" 'remote preference'

printf 'local preference\n' > "$maintenance_state/instruction.md"
printf 'new remote preference\n' > "$maintenance_gist"
printf '0\n' > "$maintenance_state/maintenance-last-check"
maintenance_output=$(PATH="$maintenance_bin:$PATH" \
  STUB_MAINTENANCE_CALLS="$maintenance_calls" \
  STUB_MAINTENANCE_GIST="$maintenance_gist" \
  GOOD_FELLOW_STATE_DIR="$maintenance_state" \
  GOOD_FELLOW_SYNC_INTERVAL_SECONDS=1 "$MAINTENANCE" "$TEMP_ROOT/no-source")
printf '%s\n' "$maintenance_output" | grep -F 'both changed; preserving local copy' >/dev/null ||
  fail 'maintenance overwrote or missed a two-sided instruction conflict'
assert_eq "$(cat "$maintenance_state/instruction.md")" 'local preference'

calls_before=$(wc -l < "$maintenance_calls" | tr -d ' ')
PATH="$maintenance_bin:$PATH" \
  STUB_MAINTENANCE_CALLS="$maintenance_calls" \
  STUB_MAINTENANCE_GIST="$maintenance_gist" \
  GOOD_FELLOW_STATE_DIR="$maintenance_state" \
  GOOD_FELLOW_SYNC_INTERVAL_SECONDS=999999 "$MAINTENANCE" "$TEMP_ROOT/no-source" \
  > "$TEMP_ROOT/maintenance-not-due.out"
grep -F 'not due' "$TEMP_ROOT/maintenance-not-due.out" >/dev/null ||
  fail 'maintenance did not honor its offline interval'
assert_eq "$(wc -l < "$maintenance_calls" | tr -d ' ')" "$calls_before"
# An update whose upgrade failed is offered again before the next check, until deployed.
mkdir -p "$maintenance_state/deploy-x"; printf 'old-sha\n' > "$maintenance_state/deploy-x/runtime-version"
printf '%s\n' "$maintenance_state/deploy-x" > "$maintenance_state/deployment-current"
printf 'new-sha\n' > "$maintenance_state/maintenance-source-updated"
GOOD_FELLOW_STATE_DIR="$maintenance_state" GOOD_FELLOW_SYNC_INTERVAL_SECONDS=999999 \
  "$MAINTENANCE" "$TEMP_ROOT/no-source" | grep -F 'source_updated=new-sha' >/dev/null ||
  fail 'a failed upgrade waited for the next check'
printf 'new-sha\n' > "$maintenance_state/deploy-x/runtime-version"
GOOD_FELLOW_STATE_DIR="$maintenance_state" GOOD_FELLOW_SYNC_INTERVAL_SECONDS=999999 \
  "$MAINTENANCE" "$TEMP_ROOT/no-source" | grep -F 'not due' >/dev/null || fail 'a deployed update was offered again'
rm -rf "${maintenance_state:?}/deploy-x" "$maintenance_state/deployment-current" "$maintenance_state/maintenance-source-updated"

source_remote="$TEMP_ROOT/source-remote.git"
source_seed="$TEMP_ROOT/source-seed"
source_checkout="$TEMP_ROOT/source-checkout"
git init --bare -q "$source_remote"
git clone -q "$source_remote" "$source_seed"
git -C "$source_seed" -c user.name=test -c user.email=test@example.com \
  commit --allow-empty -m first >/dev/null
git -C "$source_seed" push -q -u origin HEAD:main
git -C "$source_remote" symbolic-ref HEAD refs/heads/main
git clone -q "$source_remote" "$source_checkout"
original_source_head=$(git -C "$source_checkout" rev-parse HEAD)
git -C "$source_seed" -c user.name=test -c user.email=test@example.com \
  commit --allow-empty -m second >/dev/null
git -C "$source_seed" push -q origin HEAD:main
expected_source_head=$(git -C "$source_seed" rev-parse HEAD)
printf '0\n' > "$maintenance_state/maintenance-last-check"
printf 'new remote preference\n' > "$maintenance_state/instruction.md"
printf 'new remote preference\n' > "$maintenance_state/instruction.remote"
maintenance_deploy="$maintenance_state/deploy-test"
mkdir -p "$maintenance_deploy"
printf '%s\n' "$original_source_head" > "$maintenance_deploy/runtime-version"
printf '%s\n' "$maintenance_deploy" > "$maintenance_state/deployment-current"
PATH="$maintenance_bin:$PATH" \
  STUB_MAINTENANCE_CALLS="$maintenance_calls" \
  STUB_MAINTENANCE_GIST="$maintenance_gist" \
  GOOD_FELLOW_STATE_DIR="$maintenance_state" \
  GOOD_FELLOW_SYNC_INTERVAL_SECONDS=1 "$MAINTENANCE" "$source_checkout" \
  > "$TEMP_ROOT/maintenance-source.out"
assert_eq "$(git -C "$source_checkout" rev-parse HEAD)" "$original_source_head"
assert_eq "$(git -C "$maintenance_state/source" rev-parse HEAD)" "$expected_source_head"
assert_eq "$(cat "$maintenance_state/maintenance-source-updated")" "$expected_source_head"
grep -F "source_updated=$expected_source_head" "$TEMP_ROOT/maintenance-source.out" >/dev/null ||
  fail 'maintenance did not report the source fast-forward'
# An update that a deployment published by hand already contains is not offered again.
printf '%s\n' "$original_source_head" > "$maintenance_state/maintenance-source-updated"
printf '%s\n' "$expected_source_head" > "$maintenance_deploy/runtime-version"
GOOD_FELLOW_STATE_DIR="$maintenance_state" GOOD_FELLOW_SYNC_INTERVAL_SECONDS=999999 \
  "$MAINTENANCE" "$source_checkout" | grep -F 'not due' >/dev/null ||
  fail 'an update older than the deployment was offered again'
[ ! -e "$maintenance_state/maintenance-source-updated" ] || fail 'a stale update marker was kept'

# A rate-limited REST search switches the rest of the run to GraphQL search, and bot
# and deleted authors resolve to their REST login so rows match what handoffs and REST
# emit. One bot costs one lookup across both rounds; a deleted author is looked up per PR.
inventory_bin="$TEMP_ROOT/inventory-bin"
mkdir -p "$inventory_bin"
cat > "$inventory_bin/gh" <<'GH_STUB'
#!/usr/bin/env bash
case "$*" in
  'api user --jq .login') printf 'viewer\n' ;;
  *search/issues*)
    printf 'x\n' >> "$STUB_REST_SEARCHES"
    printf 'gh: You have exceeded a secondary rate limit (HTTP 403)\n' >&2
    exit 1 ;;
  'api graphql '*review-requested:viewer*) printf 'META\t0\tfalse\t0\n' ;;
  'api graphql '*)
    printf 'META\t4\tfalse\t4\n'
    printf 'ITEM\thttps://api.github.com/repos/acme/app\t1\tviewer\thttps://github.com/acme/app/pull/1\tfalse\n'
    printf 'ITEM\thttps://api.github.com/repos/acme/app\t2\t-Bot:copilot-swe-agent\thttps://github.com/acme/app/pull/2\ttrue\n'
    printf 'ITEM\thttps://api.github.com/repos/acme/app\t3\t-Bot:copilot-swe-agent\thttps://github.com/acme/app/pull/3\tfalse\n'
    printf 'ITEM\thttps://api.github.com/repos/acme/app\t4\t-\thttps://github.com/acme/app/pull/4\tfalse\n' ;;
  'api repos/acme/app/pulls/2 --jq .user.login') printf 'pulls/2\n' >> "$STUB_AUTHOR_LOOKUPS"; printf 'Copilot\n' ;;
  'api repos/acme/app/pulls/4 --jq .user.login') printf 'pulls/4\n' >> "$STUB_AUTHOR_LOOKUPS"; printf 'ghost\n' ;;
  *) printf 'unexpected inventory gh invocation: %s\n' "$*" >&2; exit 64 ;;
esac
GH_STUB
chmod +x "$inventory_bin/gh"
inventory_output=$(PATH="$inventory_bin:$PATH" STUB_REST_SEARCHES="$TEMP_ROOT/rest-searches" \
  STUB_AUTHOR_LOOKUPS="$TEMP_ROOT/author-lookups" \
  "$ROOT/skills/process-prs/scripts/pr-inventory.sh" 2> "$TEMP_ROOT/inventory.err")
assert_eq "$inventory_output" "$(printf '%s\n' \
  $'https://api.github.com/repos/acme/app\t1\tviewer\thttps://github.com/acme/app/pull/1\tfalse' \
  $'https://api.github.com/repos/acme/app\t2\tCopilot\thttps://github.com/acme/app/pull/2\ttrue' \
  $'https://api.github.com/repos/acme/app\t3\tCopilot\thttps://github.com/acme/app/pull/3\tfalse' \
  $'https://api.github.com/repos/acme/app\t4\tghost\thttps://github.com/acme/app/pull/4\tfalse')"
assert_eq "$(wc -l < "$TEMP_ROOT/rest-searches" | tr -d ' ')" 1
assert_eq "$(tr '\n' ' ' < "$TEMP_ROOT/author-lookups")" 'pulls/2 pulls/4 '
grep -F 'using GraphQL search' "$TEMP_ROOT/inventory.err" >/dev/null ||
  fail 'inventory did not report the GraphQL fallback'

printf 'runtime state tests passed\n'
