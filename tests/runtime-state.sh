#!/usr/bin/env bash
set -Eeuo pipefail

ROOT=$(CDPATH='' cd "$(dirname "$0")/.." && pwd -P)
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

# Duplicate reviewing handoffs self-heal: the newest file wins, the older one
# is deleted with a warning, and the sweep keeps running.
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
dup_key=$(GOOD_FELLOW_STATE_DIR="$dup_state" "$HANDOFF" reviewing-key 2> "$TEMP_ROOT/dup.err")
assert_eq "$dup_key" $'https://api.github.com/repos/owner/repi\t2'
[ ! -e "$dup_old" ] || fail 'older duplicate reviewing handoff survived'
[ -f "$dup_new" ] || fail 'newest reviewing handoff was deleted'
grep -F 'serial ownership violated' "$TEMP_ROOT/dup.err" >/dev/null ||
  fail 'missing duplicate reviewing warning'

# Exercise the exact runner embedded in onboard with legacy 1800-second settings.
# Stubbed CLIs keep this test offline while proving both values clamp and the run
# still reaches its dry-run sentinel.
runner_home="$TEMP_ROOT/runner-home"
runner_deploy="$runner_home/.good-fellow/candidate"
mkdir -p "$runner_deploy/runtime/skills" "$runner_deploy/runtime/docs" \
  "$runner_home/.local/bin"
runner="$runner_deploy/run-good-fellow.sh"
awk '/^# good-fellow version runner — generated by the onboard skill\.$/ {
       print "#!/usr/bin/env bash"; print; emit=1; next
     }
     emit && /^```$/ {exit}
     emit {print}' "$ROOT/skills/onboard/SKILL.md" > "$runner"
cat > "$runner_home/.local/bin/gh" <<'GH_AUTH_STUB'
#!/usr/bin/env bash
exit 0
GH_AUTH_STUB
cat > "$runner_home/.local/bin/claude" <<'CLAUDE_STUB'
#!/usr/bin/env bash
printf 'GOOD_FELLOW_DRY_RUN_OK.\n'
CLAUDE_STUB
chmod +x "$runner" "$runner_home/.local/bin/gh" "$runner_home/.local/bin/claude"
runner_output=$(HOME="$runner_home" CLAUDE_CODE_OAUTH_TOKEN=test \
  GOOD_FELLOW_DRY_RUN=1 GOOD_FELLOW_MAX_RUNTIME=1800 \
  GOOD_FELLOW_MIN_REVIEW_SECONDS=1800 "$runner" 2>&1)
printf '%s\n' "$runner_output" | grep -F 'clamping to 1199' >/dev/null ||
  fail 'legacy max runtime was not clamped'
printf '%s\n' "$runner_output" | grep -F 'clamping to 1079' >/dev/null ||
  fail 'oversized review floor was not clamped'
printf '%s\n' "$runner_output" | grep -E '^[^[:alnum:]]*GOOD_FELLOW_DRY_RUN_OK[^[:alnum:]]*$' >/dev/null ||
  fail 'clamped runner did not reach the dry-run sentinel'
printf '%s\n' "$runner_output" | grep -F 'done (status 0)' >/dev/null ||
  fail 'clamped runner did not finish cleanly'

# A dry run while another process holds the lock (upgrade mode smoke-tests from inside
# the sweep that holds it) runs alongside without taking it and leaves the holder's
# PID file and attempt mark alone. A real run on the same lock still skips the tick.
runner_state="$runner_home/.good-fellow"
printf 'sweep-holder\n' > "$runner_state/.lock.pid"
touch -t 202001010000 "$runner_state/.attempt-started" "$TEMP_ROOT/mark-ref"
lock_holder=""
if command -v flock >/dev/null 2>&1; then
  ( exec 9>>"$runner_state/.lock"; flock 9; exec sleep 60 ) & lock_holder=$!
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    flock -n "$runner_state/.lock" true || break; sleep 0.1
  done
  ! flock -n "$runner_state/.lock" true || fail 'test lock holder never took the lock'
else
  mkdir "$runner_state/.lock.d"; printf 'sweep-holder\n' > "$runner_state/.lock.d/pid"
fi
shared_output=$(HOME="$runner_home" CLAUDE_CODE_OAUTH_TOKEN=test \
  GOOD_FELLOW_DRY_RUN=1 "$runner" 2>&1)
printf '%s\n' "$shared_output" | grep -F 'dry run: lock held by sweep-holder' >/dev/null ||
  fail 'dry run did not report the held lock'
printf '%s\n' "$shared_output" | grep -F 'GOOD_FELLOW_DRY_RUN_OK' >/dev/null ||
  fail 'dry run under a held lock did not reach the sentinel'
printf '%s\n' "$shared_output" | grep -F 'done (status 0)' >/dev/null ||
  fail 'dry run under a held lock did not finish cleanly'
assert_eq "$(cat "$runner_state/.lock.pid")" sweep-holder
[ -z "$(find "$runner_state/.attempt-started" -newer "$TEMP_ROOT/mark-ref")" ] ||
  fail 'dry run under a held lock touched the holder attempt mark'
skip_output=$(HOME="$runner_home" CLAUDE_CODE_OAUTH_TOKEN=test "$runner" 2>&1)
printf '%s\n' "$skip_output" | grep -F 'previous run still going (holder sweep-holder' >/dev/null ||
  fail 'a real run did not skip a held lock'
if [ -n "$lock_holder" ]; then kill "$lock_holder"; wait "$lock_holder" 2>/dev/null || true
else rm -rf "$runner_state/.lock.d"
fi
rm -f "$runner_state/.lock.pid" "$runner_state/.attempt-started" \
  "$runner_state/.attempt-started.dry-run"

# Retry any unsuccessful agent, including an explicit preference. Stubs record
# attempts and deadlines so a successful fallback cannot hide duplicate attempts
# or a refreshed per-agent budget.
mkdir -p "$runner_home/.codex"
printf '{"stub":true}\n' > "$runner_home/.codex/auth.json"
export STUB_AGENT_ATTEMPTS="$TEMP_ROOT/agent-attempts"
for agent in claude codex cursor-agent; do
  cat > "$runner_home/.local/bin/$agent" <<'AGENT_STUB'
#!/usr/bin/env bash
agent=${0##*/}
printf '%s %s\n' "$agent" "$GOOD_FELLOW_RUN_DEADLINE_EPOCH" >> "$STUB_AGENT_ATTEMPTS"
case "$agent" in
  claude) status=${STUB_CLAUDE_STATUS:-1} ;;
  codex) status=${STUB_CODEX_STATUS:-0} ;;
  cursor-agent) status=${STUB_CURSOR_STATUS:-0} ;;
esac
if [ "$status" -eq 0 ]; then printf 'GOOD_FELLOW_DRY_RUN_OK.\n'
else printf '%s\n' "${STUB_AGENT_ERROR:-unknown error}" >&2
fi
exit "$status"
AGENT_STUB
  chmod +x "$runner_home/.local/bin/$agent"
done

for failure in quota revoked unknown silent timeout killed; do
  failure_status=1
  case "$failure" in
    quota) failure_text="You've reached your Fable limit." ;;
    revoked) failure_text='401 OAuth access token has been revoked.' ;;
    unknown) failure_text='unexpected internal error' ;;
    silent) failure_text='' ;;
    timeout) failure_text=''; failure_status=124 ;;
    killed) failure_text=''; failure_status=137 ;;
  esac
  : > "$STUB_AGENT_ATTEMPTS"
  fallback_output=$(HOME="$runner_home" CLAUDE_CODE_OAUTH_TOKEN=test \
    STUB_CLAUDE_STATUS="$failure_status" STUB_AGENT_ERROR="$failure_text" \
    GOOD_FELLOW_DRY_RUN=1 "$runner" 2>&1)
  printf '%s\n' "$fallback_output" | grep -F 'falling back to codex' >/dev/null ||
    fail "$failure did not fall back to codex"
  printf '%s\n' "$fallback_output" | grep -F 'done (status 0)' >/dev/null ||
    fail "$failure fallback did not finish cleanly"
  assert_eq "$(cut -d ' ' -f 1 "$STUB_AGENT_ATTEMPTS")" $'claude\ncodex'
  assert_eq "$(cut -d ' ' -f 2 "$STUB_AGENT_ATTEMPTS" | sort -u | wc -l | tr -d ' ')" 1
done

# Preference affects order, never disables recovery. No agent may be retried.
: > "$STUB_AGENT_ATTEMPTS"
pinned_output=$(HOME="$runner_home" CLAUDE_CODE_OAUTH_TOKEN=test GOOD_FELLOW_AGENT=codex \
  STUB_CODEX_STATUS=2 GOOD_FELLOW_DRY_RUN=1 "$runner" 2>&1)
assert_eq "$(cut -d ' ' -f 1 "$STUB_AGENT_ATTEMPTS")" $'codex\nclaude\ncursor-agent'
printf '%s\n' "$pinned_output" | grep -F 'done (status 0)' >/dev/null ||
  fail 'preferred agent failure prevented recovery'

# A successful first agent stops rotation immediately.
: > "$STUB_AGENT_ATTEMPTS"
HOME="$runner_home" CLAUDE_CODE_OAUTH_TOKEN=test STUB_CLAUDE_STATUS=0 \
  GOOD_FELLOW_DRY_RUN=1 "$runner" > "$TEMP_ROOT/success.out" 2>&1
assert_eq "$(cut -d ' ' -f 1 "$STUB_AGENT_ATTEMPTS")" claude

# Exhaustion remains a visible failure, with each available agent tried once.
: > "$STUB_AGENT_ATTEMPTS"
exhausted_status=0
exhausted_output=$(HOME="$runner_home" CLAUDE_CODE_OAUTH_TOKEN=test \
  STUB_CODEX_STATUS=2 STUB_CURSOR_STATUS=3 GOOD_FELLOW_DRY_RUN=1 \
  "$runner" 2>&1) || exhausted_status=$?
assert_eq "$exhausted_status" 3
assert_eq "$(cut -d ' ' -f 1 "$STUB_AGENT_ATTEMPTS")" $'claude\ncodex\ncursor-agent'
printf '%s\n' "$exhausted_output" | grep -F 'sweep incomplete after attempts:' >/dev/null ||
  fail 'exhausted agents did not report unfinished work'

# Skip a fallback without credentials and continue to the next candidate.
mv "$runner_home/.codex/auth.json" "$runner_home/.codex/auth.saved"
: > "$STUB_AGENT_ATTEMPTS"
HOME="$runner_home" CLAUDE_CODE_OAUTH_TOKEN=test GOOD_FELLOW_DRY_RUN=1 \
  "$runner" > "$TEMP_ROOT/unavailable.out" 2>&1
assert_eq "$(cut -d ' ' -f 1 "$STUB_AGENT_ATTEMPTS")" $'claude\ncursor-agent'
mv "$runner_home/.codex/auth.saved" "$runner_home/.codex/auth.json"

# Too little of the tick left to restart: report and roll forward, never half-run.
: > "$STUB_AGENT_ATTEMPTS"
short_status=0
short_output=$(HOME="$runner_home" CLAUDE_CODE_OAUTH_TOKEN=test \
  GOOD_FELLOW_DRY_RUN=1 GOOD_FELLOW_MAX_RUNTIME=200 GOOD_FELLOW_MIN_REVIEW_SECONDS=190 \
  "$runner" 2>&1) || short_status=$?
assert_eq "$short_status" 1
assert_eq "$(cut -d ' ' -f 1 "$STUB_AGENT_ATTEMPTS")" claude
printf '%s\n' "$short_output" | grep -F 'too little to restart' >/dev/null ||
  fail 'failed attempt did not report the exhausted tick budget'

# Early-stop backstop: a clean attempt that just saved a `reviewing` handoff with the
# floor still fitting is relaunched on it, at most twice; a handoff the attempt did
# not write never triggers a continuation. The stub ages the attempt marker before
# "saving", so the newer-than check does not depend on timestamp resolution.
mkdir -p "$runner_deploy/runtime/skills/process-prs"
cp -R "$ROOT/skills/process-prs/scripts" "$runner_deploy/runtime/skills/process-prs/"
export STUB_HANDOFF_FIXTURE="$dup_new"
export STUB_SAVES="$TEMP_ROOT/stub-saves"
cat > "$runner_home/.local/bin/claude" <<'EARLY_STOP_STUB'
#!/usr/bin/env bash
state="$HOME/.good-fellow"
printf 'claude %s\n' "$(printf '%s\n' "$2" | head -1 | cut -c 1-40)" >> "$STUB_AGENT_ATTEMPTS"
saves=$(cat "$STUB_SAVES")
if [ "$saves" -gt 0 ]; then
  printf '%s\n' $((saves - 1)) > "$STUB_SAVES"
  touch -t 200001010000 "$state/.attempt-started"
  cp "$STUB_HANDOFF_FIXTURE" "$state/"
fi
exit 0
EARLY_STOP_STUB
chmod +x "$runner_home/.local/bin/claude"
fixture_copy="$runner_home/.good-fellow/${dup_new##*/}"

for case in always once never; do
  case "$case" in
    always) printf '9\n' > "$STUB_SAVES"; expected=3 ;;
    once) printf '1\n' > "$STUB_SAVES"; expected=2 ;;
    never)
      printf '0\n' > "$STUB_SAVES"; expected=1
      cp "$dup_new" "$fixture_copy"; touch -t 200001010000 "$fixture_copy" ;;
  esac
  : > "$STUB_AGENT_ATTEMPTS"
  early_output=$(HOME="$runner_home" CLAUDE_CODE_OAUTH_TOKEN=test "$runner" 2>&1)
  assert_eq "$(wc -l < "$STUB_AGENT_ATTEMPTS" | tr -d ' ')" "$expected"
  printf '%s\n' "$early_output" | grep -F 'done (status 0)' >/dev/null ||
    fail "early-stop $case did not finish cleanly"
  if [ "$expected" -gt 1 ]; then
    printf '%s\n' "$early_output" | grep -F 'owner/repi 2 is reviewing; continuing it' >/dev/null ||
      fail "early-stop $case did not log the continuation"
    assert_eq "$(sed -n 2p "$STUB_AGENT_ATTEMPTS")" 'claude You are continuing an unattended good-fe'
  elif printf '%s\n' "$early_output" | grep -F 'continuing it' >/dev/null; then
    fail 'an untouched handoff triggered a continuation'
  fi
  rm -f "$fixture_copy"
done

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

# A sweep still running an old deployment keeps it, even past the newest three.
mkdir -p "$runner_home/.good-fellow/deploy-0" "$runner_home/.good-fellow/deploy-1"
printf 'sleep 30\n' > "$runner_home/.good-fellow/deploy-0/run-good-fellow.sh"
bash "$runner_home/.good-fellow/deploy-0/run-good-fellow.sh" &
active_holder=$!
printf '%s\n' "$active_holder" > "$runner_home/.good-fellow/.lock.pid"
HOME="$runner_home" bash "$retention"
kill "$active_holder" 2>/dev/null || true
wait "$active_holder" 2>/dev/null || true
rm -f "$runner_home/.good-fellow/.lock.pid"
[ -d "$runner_home/.good-fellow/deploy-0" ] || fail 'retention removed the deployment a live sweep runs'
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
