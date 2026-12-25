---
name: onboard
description: Set up or upgrade the good-fellow GitHub automation. Installs the skills for every agent on the machine, checks gh login, derives and creates the user's personal instruction gist when missing, verifies headless agent auth, publishes the runner, and installs a cron job that checks GitHub every minute and starts one job per event, with low-cost periodic source/gist synchronization. Use when the user says onboard, /onboard, set up good-fellow, initialize the GitHub agent, or upgrade an existing installation.
---

# Onboard

Interactive bootstrap for good-fellow. Run each step in order, report progress as you
go, and finish with a summary of what was configured. This skill is the only
good-fellow skill allowed to prompt the user and to change machine state (symlinks,
generated scripts, crontab).

Read `docs/conventions.md` in this repo first. Resolve `<REPO_ROOT>` from this file's
real location (`SKILL.md` may be reached through a symlink — follow it). Everything
below must work for **any user on macOS or Linux**: derive paths from `$HOME`, never
assume a username, and prefer commands available in both GNU and BSD userlands.

## Step 0 — Tell the user what will be touched, then create the state directory

Onboarding writes **outside the repository**, and most agents restrict that: the
`Write`/`Edit` tools typically refuse absolute paths outside the working directory,
which mid-flow shows up as a blocked write and a permission dialog. Two rules avoid
that entirely:

- **Never use the `Write`/`Edit` tools for anything outside `<REPO_ROOT>`.** Create
  out-of-tree files with a single `Bash` heredoc instead (`cat > file <<'EOF'`).
  Bash is governed by command permissions rather than the workspace path check, so
  one approval covers the whole write.
- **Ask once, up front.** Before touching anything, list every out-of-tree path this
  skill will create or modify, so the user grants access knowingly instead of being
  interrupted later:

  | Path | Why |
  |---|---|
  | `~/.good-fellow/` | state: instruction cache, logs, worktrees, generated runner |
  | `~/.claude/skills/`, `~/.codex/skills/`, `~/.cursor/skills/` | skill symlinks (only for agents that exist) |
  | the user's crontab | the schedule (one short check every minute) |

  Mention that they can pre-authorize instead of approving each step — in Claude
  Code, starting the session with `claude --add-dir ~/.good-fellow` (after Step 0
  creates it) or approving the first Bash write covers the rest.

If a write is denied anyway, **do not stop and do not leave setup half-finished**:
print the exact command block for the user to paste into their own shell, ask them to
confirm when done, then verify the result yourself (`test -x`, `crontab -l`) and carry
on with the remaining steps.

Create the state directory now — this is also the first approval prompt, so say what
it is for:

```bash
mkdir -p ~/.good-fellow/logs ~/.good-fellow/worktrees
```

## Step 1 — Install the skills for every agent on this machine

Detect installed agents by their home directories: `~/.claude`, `~/.codex`,
`~/.cursor` (ask the user about any other agent they use that reads SKILL.md
folders). For each detected agent, symlink every skill folder from this repo into its
skills directory. Rules:

- Create the `skills` directory if missing.
- If the target name is already a symlink, refresh it (`ln -sfn`; BSD `-n` behaves
  like `-h`, so this works on macOS too).
- If the target exists and is **not** a symlink, leave it alone and warn — never
  overwrite someone's real skill.

Example (adapt as needed):

```bash
for base in "$HOME/.claude" "$HOME/.codex" "$HOME/.cursor"; do
  [ -d "$base" ] || continue
  mkdir -p "$base/skills"
  for skill in <REPO_ROOT>/skills/*/; do
    name=$(basename "$skill")
    if [ -e "$base/skills/$name" ] && [ ! -L "$base/skills/$name" ]; then
      echo "SKIP: $base/skills/$name exists and is not a symlink"
    else
      ln -sfn "${skill%/}" "$base/skills/$name"
    fi
  done
done
```

## Step 2 — GitHub CLI login

Run `gh auth status`. If logged in, report the account and continue.

If not logged in, assume a remote/headless machine with no browser. Start the
device-code flow in the background so you can stream its output:

```bash
gh auth login --hostname github.com --git-protocol https --web
```

The command prints a one-time code (like `XXXX-XXXX`) and the URL
`https://github.com/login/device`, then waits. Relay both to the user verbatim and
tell them to open the URL on their own computer/phone and enter the code. Wait for
the command to complete, then re-run `gh auth status` to confirm. If the code
expires, restart the login and relay the fresh code.

## Step 3 — Personal instruction gist

(Once onboarding is done, the **sync-instructions** skill handles this file from then
on — pulling, editing, and pushing it back. The steps here are the first-time setup.)

Look for the gist:

```bash
gh api /gists --paginate --jq '.[] | select(.files["good-fellow-instruction.md"]) | .id' | head -1
```

- **Found**: download it to the cache and show the user a short summary of what it
  says:

  ```bash
  gh gist view <GIST_ID> --filename good-fellow-instruction.md > ~/.good-fellow/instruction.md
  ```

- **Not found**: create the first version automatically. Review only conversation
  history and persistent preferences the current agent is actually allowed to see.
  Summarize durable evidence about how the user prefers to collaborate and code,
  what they care about most, their review taste, and their standard for good code.
  Never invent preferences, infer sensitive traits, or mine unrelated GitHub content.
  If history is sparse, use a short conservative baseline: preserve compatibility,
  avoid unnecessary code/files, test behavior in proportion to risk, explain material
  tradeoffs, and match the user's language. Do not interrupt onboarding to ask them to
  dictate content.

  Write a concise Markdown file with sections for collaboration, engineering
  priorities, review standards, and repository-specific preferences when supported by
  evidence. Save it with a heredoc — **not the `Write` tool**, which would be blocked
  outside the repo (Step 0):

  ```bash
  cat > ~/.good-fellow/instruction.md <<'EOF'
  <evidence-backed summary, with conservative defaults where history is silent>
  EOF
  ```

  Upload it immediately as a secret gist so future machines can reuse it, then show
  the user the created content and gist URL so they can refine it later with
  `/sync-instructions`. The filename inside the gist must be exactly
  `good-fellow-instruction.md` (gist filenames come from the local file name, so
  create it from a copy with that name):

  ```bash
  cp ~/.good-fellow/instruction.md /tmp/good-fellow-instruction.md
  gh gist create /tmp/good-fellow-instruction.md --desc "good-fellow personal instructions"
  ```

After either path, record the exact last-synced content for conflict detection:

```bash
cp ~/.good-fellow/instruction.md ~/.good-fellow/instruction.remote
chmod 600 ~/.good-fellow/instruction.md ~/.good-fellow/instruction.remote
date +%s > ~/.good-fellow/maintenance-last-check
chmod 600 ~/.good-fellow/maintenance-last-check
```

### Existing-install upgrade mode

When the maintenance job says the source was fast-forwarded, run
unattended upgrade mode: preserve `instruction.md` and `instruction.remote`, refresh
the skill symlinks from Step 1, and publish/verify a new immutable deployment with
Step 5, then bring the existing good-fellow crontab line up to date with Step 6. Never add
a line where there was none. A runner from before the event runner tells you to preserve
cron. That means: do not install it again. Updating the schedule of the existing line is
still part of this upgrade, because its 20-minute schedule would delay every event by up
to 20 minutes. Do not repeat login or gist authoring. If the checkout is
dirty/diverged or a prerequisite is unsafe, log the reason and leave the current
deployment active; never ask a question from the scheduled run.

## Step 4 — Headless agent auth

The scheduled job needs an agent CLI that runs without a human. Check, in order
(matching the runner's auto-detect):

1. `claude`: usable if `~/.good-fellow/env` defines `CLAUDE_CODE_OAUTH_TOKEN`, or
   `~/.claude/.credentials.json` exists.
2. `codex`: usable if `~/.codex/auth.json` exists.
3. Antigravity (opt in): install `jq` and the official `agy` CLI, run `agy login --no-browser`
   interactively and verify `agy login --status`. Set `GOOD_FELLOW_ANTIGRAVITY_MODEL`
   in `~/.good-fellow/env` to an ID from `agy models` to enable it.
   Explain before enabling that Turbo is on by default. It disables the sandbox
   and skips most tool approvals. Use `GOOD_FELLOW_ANTIGRAVITY_TURBO=0` for
   normal CLI permissions.
4. `cursor-agent`: usable if installed and `cursor-agent status` shows a login.

If none is usable, ask the user to fix it and pause until they have. Have them run
these **themselves** rather than pasting the token to you — it is a long-lived
credential, and this keeps it out of the transcript:

```bash
claude setup-token
umask 077 && printf 'CLAUDE_CODE_OAUTH_TOKEN=%s\n' '<token>' >> ~/.good-fellow/env
```

Alternatively they can log in with codex or cursor-agent. Verify afterwards without
printing the secret (`test -s ~/.good-fellow/env`, `grep -c CLAUDE_CODE_OAUTH_TOKEN
~/.good-fellow/env`). Do not install a scheduled job that can never run.

## Step 5 — Publish an immutable deployment

Cron invokes the stable launcher `~/.good-fellow/run-good-fellow.sh`. Each onboarding
creates a new versioned deployment containing both the runtime files and its matching
runner, validates everything, then atomically replaces a regular pointer file. The
launcher reads that pointer and `exec`s the paired runner. Never overwrite files in a
published deployment, and never truncate the live launcher.

Requirements the generated script must satisfy:

- **Portability**: runs on macOS's default bash 3.2 and BSD userland as well as
  Linux: no `flock`, no bash 4 features, `gtimeout` when GNU `timeout` is missing (a
  stuck job is then killed by a later tick instead).
- **Short ticks, detached jobs**: cron starts one tick a minute. A tick reads events,
  updates the job directories, starts what fits, and exits; it never runs an agent.
  Each PR, issue, or Discussion is its own background process with its own log. One item
  never has two jobs at once, and an event that arrives while its job runs makes it run
  again afterwards.
- **Nothing can hold the lock forever**: only ticks take the lock, and they are short;
  jobs never inherit it. A lock whose tick is dead or older than 10 minutes is replaced.
  (In production a leaked child once held the old runner's lock for 15 hours.) Identify a
  process by PID plus start time, never by PID alone.
- **No leftovers**: before an item can run again, end every process its last run left
  behind, found by an environment tag that they all inherit. Otherwise two agents could
  work on one PR, and leaked dev servers would eat the memory.
- **Triggers**: every unread notification version about a PR, issue, or Discussion, and
  every PR that newly appears under `review-requested:<login>`. The `notifications`
  endpoint asks for at most one poll a minute, which is why cron uses exactly that.
  Search with the explicit login: Discussion search does not understand `@me` and returns
  other people's threads.
- **No echo**: our own review or reply moves the notification as well. Do not start a job
  for an update that is no newer than our own last post when nothing else changed and no
  review was requested after that post.
- **Called by the user**: also start a job when the user personally writes `@<own login>`
  in a comment, review, or description. GitHub sends no notification for that, so read
  the login's own recent posts. Only posts without the good-fellow marker count, or the
  agents' replies would start jobs forever, and only posts nobody else edited. Hand the
  job the exact URLs, and keep them until a run finishes.
- **Immediate 👀**: react as soon as an event is queued, before any waiting, on the
  newest comment or review from someone else, or on the PR/issue itself for a review
  request or assignment. Write a PR comment's node id to `acked/<job id>/` **before**
  reacting, and keep it until a job judged the comment or the PR closed.
  `pr-review-guard.sh` reads 👀 as "this comment was judged" and would otherwise approve
  past a comment nobody has read.
- **Wait for capacity, never drop**: start a job only when memory, load, and the job
  limit allow it, charging jobs that started under three minutes ago because the
  readings do not show them yet. Otherwise it stays queued for the next tick.
  `wait-capacity` gives running jobs the same check before heavy steps, and lets them
  through one at a time.
- **Finish the work**: a job that fails, dies, or is killed goes back in the queue with a
  growing delay (5 minutes up to 2 hours) and no limit on attempts. A clean exit that
  saved a `reviewing` handoff or issue checkpoint continues at once; one that left an
  older handoff untouched counts as a failure, so it cannot spin.
- **Hourly sweep for what was missed**: compare every open PR and Discussion involving the
  user, and every assigned issue, with the state recorded when its last job finished.
  Queue only the ones that differ. The sweep itself uses no model tokens. It also finds
  work GitHub sends no notification for: a new conflict, failing CI on the user's PR, or
  CI turning green on a PR that awaits approval.
- **PATH**: cron strips the environment — rebuild a PATH covering `$HOME/.local/bin`,
  `/opt/homebrew/bin`, `/usr/local/bin`, and the system dirs.
- **Agent choice**: auto-detect in the order claude → codex → opted-in Antigravity → cursor-agent
  by default. With an explicit `GOOD_FELLOW_AGENT`, try it first, then opted-in
  Antigravity, then the remaining CLIs. Any unsuccessful attempt falls back to
  an untried available CLI while the shared deadline leaves enough time. Do not classify
  error text to decide whether to retry.
- **Workspace access**: jobs clone into `~/<repo>` and use `~/.good-fellow/worktrees/`,
  both outside the runner's working directory. Grant access explicitly
  (`claude --add-dir "$HOME"`), otherwise those writes are blocked with nobody present to
  approve them and the run fails silently.
- **Claude invocation**: do NOT use `--dangerously-skip-permissions` (claude refuses
  it when running as root); pre-authorize tools with `--allowedTools` instead.
- **Deadline**: 3600 seconds per job by default (`GOOD_FELLOW_MAX_RUNTIME`). Export
  absolute run and stop epochs and reserve at least 120s for cleanup/reporting.
- **Immutable deployment**: copy `skills/`, `docs/`, and `AGENTS.md` into a versioned
  deployment alongside its matching runner. Publish only by atomically replacing
  `deployment-current`, a regular pointer file consumed by the stable launcher. A
  dirty/editing source checkout can never change a running job.
- **Immutable skill resolution**: Claude must not receive its global `Skill` tool;
  the prompt requires direct reads from the deployment. Codex runs with a paired
  minimal `CODEX_HOME` whose `skills` points only at the deployment runtime (and whose
  auth file may point at the user's credential). Never let scheduled agents resolve
  the interactive skill symlinks in `~/.claude/skills` or `~/.codex/skills`.
- **Log rotation**: delete logs in `~/.good-fellow/logs` older than 14 days.
- **Deployment retention**: after a new pointer is published and verified, retain the
  three newest real `deploy-*` directories and remove older immutable deployments,
  never one that a running job still reads.
- **Token-free maintenance gate**: the sweep queues a `maintenance` job that runs the
  bundled `maintenance-check.sh`. It stays offline between checks (48 hours by default),
  compares gist content without model context, preserves local edits/conflicts, and
  fast-forwards only its private managed source under `~/.good-fellow/source` (never
  the user's checkout). It starts an agent, in upgrade mode, only when source code
  actually changed. Override the cadence with `GOOD_FELLOW_SYNC_INTERVAL_SECONDS` (for
  example `4147200` for 48 days).

Materialize the deployment before writing its runner. Execute this publication flow
with `set -e`; any failed copy, comparison, executable check, syntax check, or rename
must abort before the pointer changes:

```bash
set -e
DEPLOY_ID=$(date +%Y%m%d%H%M%S)-$$
DEPLOY_DIR="$HOME/.good-fellow/deploy-$DEPLOY_ID"
RUNTIME_DIR="$DEPLOY_DIR/runtime"
RUNTIME_VERIFY="$DEPLOY_DIR/runtime.verify"
mkdir -p "$RUNTIME_DIR" "$RUNTIME_VERIFY"
cp -R <REPO_ROOT>/skills <REPO_ROOT>/docs <REPO_ROOT>/AGENTS.md "$RUNTIME_DIR/"
cp -R <REPO_ROOT>/skills <REPO_ROOT>/docs <REPO_ROOT>/AGENTS.md "$RUNTIME_VERIFY/"
diff -qr "$RUNTIME_DIR" "$RUNTIME_VERIFY" >/dev/null
find "$RUNTIME_VERIFY" -depth -delete
mkdir -p "$DEPLOY_DIR/codex-home/skills"
for skill in "$RUNTIME_DIR"/skills/*; do
  ln -s "$skill" "$DEPLOY_DIR/codex-home/skills/$(basename "$skill")"
done
if [ -s "$HOME/.codex/auth.json" ]; then
  ln -s "$HOME/.codex/auth.json" "$DEPLOY_DIR/codex-home/auth.json"
fi
test -x "$RUNTIME_DIR/skills/process-prs/scripts/pr-review-guard.sh"
test -x "$RUNTIME_DIR/skills/process-prs/scripts/pr-inventory.sh"
test -x "$RUNTIME_DIR/skills/process-prs/scripts/pr-queue.sh"
test -x "$RUNTIME_DIR/skills/process-prs/scripts/pr-handoff.sh"
test -x "$RUNTIME_DIR/skills/reply-notifications/scripts/notification-receipts.sh"
test -x "$RUNTIME_DIR/skills/onboard/scripts/maintenance-check.sh"
for script in "$RUNTIME_DIR"/skills/*/scripts/*.sh; do
  [ -f "$script" ] || continue
  bash -n "$script"
done
test -x <REPO_ROOT>/tests/runtime-state.sh
<REPO_ROOT>/tests/runtime-state.sh
test -d "$DEPLOY_DIR/codex-home/skills"
# Stamp the deployment so check-status can compare one value instead of
# grepping the runtime for incidental strings.
{ git -C <REPO_ROOT> rev-parse HEAD 2>/dev/null || date -u +%Y%m%d%H%M%S; } \
  > "$DEPLOY_DIR/runtime-version"
```

Reference implementation:

```bash
#!/usr/bin/env bash
# good-fellow version runner — generated by the onboard skill.
#   (no argument)   one tick, from cron every minute: collect events, start jobs
#   job ID          one PR, issue, or discussion, in its own background process
#   wait-capacity   called by a job before heavy work; 0 = go, 75 = still busy
set -Eeuo pipefail

STATE_DIR="$HOME/.good-fellow"
DEPLOY_DIR=$(cd "$(dirname "$0")" && pwd -P)
REPO_DIR="$DEPLOY_DIR/runtime"
SOURCE_REPO="<REPO_ROOT>"
[ -d "$REPO_DIR/skills" ] && [ -d "$REPO_DIR/docs" ] || { printf 'incomplete good-fellow deployment; run onboard\n' >&2; exit 66; }
[ -f "$STATE_DIR/env" ] && { set -a; . "$STATE_DIR/env"; set +a; }
export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/usr/sbin:/bin:/sbin:$PATH"
export GH_PROMPT_DISABLED=1 NO_COLOR=1
CPUS=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)

MAX_RUNTIME="${GOOD_FELLOW_MAX_RUNTIME:-3600}"
MAX_JOBS="${GOOD_FELLOW_MAX_JOBS:-$CPUS}"
MAX_LOAD_PERCENT="${GOOD_FELLOW_MAX_LOAD_PERCENT:-100}"
SWEEP_SECONDS="${GOOD_FELLOW_SWEEP_SECONDS:-3600}"
GOOD_FELLOW_MIN_REVIEW_SECONDS="${GOOD_FELLOW_MIN_REVIEW_SECONDS:-480}"
GOOD_FELLOW_MIN_AVAILABLE_MB="${GOOD_FELLOW_MIN_AVAILABLE_MB:-2048}"
for setting in MAX_RUNTIME MAX_JOBS MAX_LOAD_PERCENT SWEEP_SECONDS GOOD_FELLOW_MIN_REVIEW_SECONDS GOOD_FELLOW_MIN_AVAILABLE_MB; do
  case "${!setting}" in ''|0[0-9]*|*[!0-9]*) printf 'invalid GOOD_FELLOW_%s\n' "${setting#GOOD_FELLOW_}" >&2; exit 64 ;; esac
done
[ "$MAX_RUNTIME" -gt 180 ] || { printf 'GOOD_FELLOW_MAX_RUNTIME must be at least 181 seconds\n' >&2; exit 64; }
[ "$MAX_JOBS" -gt 0 ] || { printf 'GOOD_FELLOW_MAX_JOBS must be at least 1\n' >&2; exit 64; }
[ "$GOOD_FELLOW_MIN_REVIEW_SECONDS" -ge 60 ] || { printf 'GOOD_FELLOW_MIN_REVIEW_SECONDS must be at least 60 seconds\n' >&2; exit 64; }
MAX_REVIEW_FLOOR=$((MAX_RUNTIME - 120))
if [ "$GOOD_FELLOW_MIN_REVIEW_SECONDS" -gt "$MAX_REVIEW_FLOOR" ]; then
  printf 'GOOD_FELLOW_MIN_REVIEW_SECONDS=%s exceeds the cleanup-safe maximum; clamping to %s\n' \
    "$GOOD_FELLOW_MIN_REVIEW_SECONDS" "$MAX_REVIEW_FLOOR" >&2
  GOOD_FELLOW_MIN_REVIEW_SECONDS=$MAX_REVIEW_FLOOR
fi
export GOOD_FELLOW_MIN_REVIEW_SECONDS GOOD_FELLOW_MIN_AVAILABLE_MB

JOBS="$STATE_DIR/jobs"; SEEN="$STATE_DIR/seen"; ACKED="$STATE_DIR/acked"
HANDOFF_TOOL="$REPO_DIR/skills/process-prs/scripts/pr-handoff.sh"
log() { printf '[%s] %s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$*"; }
epoch() { date +%s; }
mtime_of() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || echo 0; }
timeout_cmd_for() {
  if command -v timeout >/dev/null 2>&1; then printf 'timeout --kill-after=30 %s' "$1"
  elif command -v gtimeout >/dev/null 2>&1; then printf 'gtimeout --kill-after=30 %s' "$1"
  fi
}
github() { $(timeout_cmd_for 45) gh api "$@"; }
# A PID alone can be reused after a reboot or a crash; PID plus start time cannot.
# Linux: the kernel's own start tick, because ps derives lstart from the wall clock and a
# clock correction would make a live job look like a different process.
started_at() {
  if [ -r /proc/self/stat ]; then sed 's/.*) //' "/proc/$1/stat" 2>/dev/null | cut -d ' ' -f 20
  else LC_ALL=C ps -o lstart= -p "$1" 2>/dev/null | tr -s ' ' ' '
  fi
}
same_process() { [ -n "$2" ] && [ "$(started_at "$1")" = "$2" ]; }
# Every process of a job inherits GOOD_FELLOW_JOB=<id>@<start epoch>. Process groups and
# parent links are not enough to find them: timeout and the agents' shells leave the
# group, and orphans lose their parent.
processes_of() {  # ID EPOCH
  if [ -r /proc/self/environ ]; then
    # The real environment: a shell that only mentions the tag in its arguments is not a match.
    grep -lzxF "GOOD_FELLOW_JOB=$1@$2" /proc/[0-9]*/environ 2>/dev/null | cut -d / -f 3 || true
  else
    ps axeww -o pid=,command= 2>/dev/null | awk -v tag="$1@$2" 'index($0 " ", " GOOD_FELLOW_JOB=" tag " ") {print $1}'
  fi
}
end_processes() {  # ID EPOCH [PID to keep]; what is left of a run, before the item runs again
  local pids
  pids=$(processes_of "$1" "$2" | grep -vx "${3:-0}" || true); [ -n "$pids" ] || return 0
  log "ending $(printf '%s\n' "$pids" | wc -l | tr -d ' ') process(es) left by $1"
  kill $pids 2>/dev/null || true; sleep 3
  pids=$(processes_of "$1" "$2" | grep -vx "${3:-0}" || true); [ -z "$pids" ] || kill -9 $pids 2>/dev/null || true
}

# --- machine capacity ---------------------------------------------------------
# Prints "<available MB> <total MB>", or nothing when this OS gives no reading.
memory_mb() {
  if [ -r /proc/meminfo ]; then
    # Presence, not value: 0 kB available is a real (and the worst) reading.
    awk '/^MemAvailable:/{a=$2; seen=1} /^MemTotal:/{t=$2} END{if (seen && t) printf "%d %d", a/1024, t/1024}' /proc/meminfo
  elif command -v vm_stat >/dev/null 2>&1; then
    page=$(sysctl -n hw.pagesize 2>/dev/null || echo 4096)
    total=$(sysctl -n hw.memsize 2>/dev/null || echo 0)
    vm_stat | awk -v p="$page" -v t="$total" '/^Pages (free|inactive|speculative|purgeable):/{gsub(/\./,"",$NF); s+=$NF}
      END{if (t > 0) printf "%d %d", s*p/1048576, t/1048576}'
  fi
}
# $1 = jobs too young to show up in the readings yet: each is charged 1 GB and one
# unit of load, so a burst cannot start eight jobs on the strength of one idle moment.
# Sets BUSY to the reason when there is no room. An unmeasurable value counts as room.
has_capacity() {
  local young=$1 available="" total="" load
  BUSY=""
  read -r available total <<< "$(memory_mb)" || true
  if [ -n "$total" ] && [ "$GOOD_FELLOW_MIN_AVAILABLE_MB" -gt 0 ] &&
     [ $((available - young * 1024)) -lt "$GOOD_FELLOW_MIN_AVAILABLE_MB" ]; then
    BUSY="available memory $available of $total MB, $young job(s) just started, floor $GOOD_FELLOW_MIN_AVAILABLE_MB MB"
    return 1
  fi
  load=$(LC_ALL=C uptime | sed -n 's/.*load average[s]*: *\([0-9.]*\).*/\1/p')
  if [ -n "$load" ] && [ "$MAX_LOAD_PERCENT" -gt 0 ] &&
     awk -v l="$load" -v y="$young" -v c="$CPUS" -v p="$MAX_LOAD_PERCENT" 'BEGIN{exit !(l + y >= c * p / 100)}'; then
    BUSY="load $load on $CPUS CPUs, $young job(s) just started, limit $MAX_LOAD_PERCENT%"
    return 1
  fi
}

# One call waits at most 90s, inside every agent's command timeout; the job calls again
# until it gets 0 or its own stop time arrives. Grants are 10s apart: waiting jobs all
# see the same quiet moment, and starting their builds together would end it. Each
# 10-second slot holds one grant, and a slot right after a granted one holds none. mkdir
# has one winner, and no grant is removed while it could still count.
if [ "${1:-}" = wait-capacity ]; then
  GRANTS="$STATE_DIR/capacity-grants"; give_up=$(($(epoch) + ${GOOD_FELLOW_CAPACITY_WAIT_SECONDS:-90}))
  mkdir -p "$GRANTS"
  while :; do
    if has_capacity 0; then
      slot=$(($(epoch) / 10))
      if [ ! -d "$GRANTS/$((slot - 1))" ] && mkdir "$GRANTS/$slot" 2>/dev/null; then
        find "$GRANTS" -mindepth 1 -maxdepth 1 -type d -mmin +5 -exec rmdir {} + 2>/dev/null || true
        echo 'capacity: ok'; exit 0
      fi
      BUSY='another job was just let through'
    fi
    [ "$(epoch)" -lt "$give_up" ] || { echo "capacity: still busy ($BUSY); wait again"; exit 75; }
    sleep $((5 + RANDOM % 6))
  done
fi

# --- GitHub state of one item -------------------------------------------------
TALK='id viewerDidAuthor createdAt lastEditedAt author{__typename} body reactionGroups{content viewerHasReacted}'
REVIEW='id viewerDidAuthor createdAt:submittedAt lastEditedAt author{__typename} body reactionGroups{content viewerHasReacted}'
SUBJECT='id number viewerDidAuthor lastEditedAt author{__typename} repository{nameWithOwner} reactionGroups{content viewerHasReacted}'
FIELDS_pr="fragment F on PullRequest{$SUBJECT isDraft headRefOid baseRefName mergeable
  potentialMergeCommit{statusCheckRollup{state}}
  timelineItems(itemTypes:[REVIEW_REQUESTED_EVENT],last:5){nodes{... on ReviewRequestedEvent{createdAt
    requestedReviewer{__typename ... on User{login}}}}}
  reviewRequests(first:50){nodes{requestedReviewer{__typename ... on User{login}}}}
  comments(last:30){nodes{$TALK}} reviews(last:30){nodes{$REVIEW}}
  reviewThreads(last:100){nodes{isResolved comments(last:1){nodes{$TALK}}}}
  commits(last:1){nodes{commit{committedDate statusCheckRollup{state}}}}}"
FIELDS_issue="fragment F on Issue{$SUBJECT assignees(first:20){nodes{login}} comments(last:30){nodes{$TALK}}}"
FIELDS_discussion="fragment F on Discussion{$SUBJECT comments(last:30){nodes{$TALK replies(last:10){nodes{$TALK}}}}}"
# One TSV row per item:
#   repo number fingerprint settled draft subject-id subject-eyed latest-id latest-eyed own
# fingerprint = everything that can create work: HEAD, draft, review request or issue
#   assignment, newest words from somebody else (a person's edit included), conflict (C/N,
#   U while GitHub computes it), CI on HEAD and on the test merge as pr-review-guard.sh
#   reads them (failing on the user's PR, green on others'), and the base branch. Our own
#   comments never change it.
# settled = the thread itself already shows the user's side had the last word.
# latest = comment/review from somebody else heard last, a person's edit included. 👀 goes
#   there or on the subject.
# own = 10 seconds after our own newest post, or "-" when there is none or a review was
#   requested after it.
ROWS='.data.viewer.login as $me |
  def eyed: ([.reactionGroups[]? | select(.content == "EYES" and .viewerHasReacted)] | length) > 0;
  def heard_at: [.createdAt, (if .author.__typename != "Bot" then .lastEditedAt // empty else empty end)] | max;
  (if .data.search then .data.search.nodes[] else .data.repository.x end) | select(.number) |
  [.comments.nodes[]?, .reviews.nodes[]?, (.reviewThreads.nodes[]?.comments.nodes[]?),
   (.comments.nodes[]?.replies.nodes[]?)] as $talk |
  ([$talk[] | select((.viewerDidAuthor | not) and .createdAt)] | sort_by(.createdAt) | last) as $other |
  ([$talk[] | select((.viewerDidAuthor | not) and .createdAt)] | sort_by(heard_at) | last) as $latest |
  ([$talk[] | select(.viewerDidAuthor and .createdAt and
     ((.body // "") | test("action=resource-low|verdict=incomplete") | not)) | .createdAt] | max // "") as $mine |
  ([$talk[] | select(.viewerDidAuthor) | .createdAt // empty] | max) as $own |
  ([$talk[] | select(.viewerDidAuthor | not) | .createdAt // empty] +
   [$talk[], . | select((.viewerDidAuthor | not) and .author.__typename != "Bot") | .lastEditedAt // empty]
   | max // "-") as $heard |
  ([.timelineItems.nodes[]? | select(.requestedReviewer.__typename == "Team" or .requestedReviewer.login == $me)
    | .createdAt] | max // "") as $requested |
  (([.reviewRequests.nodes[]?.requestedReviewer | select(.__typename == "Team" or .login == $me)] | length > 0) or
   ([.assignees.nodes[]?.login] | any(. == $me))) as $asked |
  (.commits.nodes[0].commit // {}) as $commit | $commit.statusCheckRollup.state as $head_ci |
  .potentialMergeCommit.statusCheckRollup.state as $merge_ci |
  ([$head_ci, $merge_ci] | any(. == "FAILURE" or . == "ERROR")) as $red |
  (($head_ci == null and $merge_ci == null) or
   (($head_ci == null or $head_ci == "SUCCESS") and $merge_ci == "SUCCESS") or
   ($head_ci == "SUCCESS" and $merge_ci == null)) as $green |
  ({CONFLICTING:"C",UNKNOWN:"U"}[.mergeable // ""] // "N") as $conflict |
  (if .viewerDidAuthor then (if $red then "failing" else "-" end)
   else (if $green or (.headRefOid | not) then "green" else "-" end) end) as $gate |
  ([.reviewThreads.nodes[]? | select((.isResolved | not) and
     .comments.nodes[-1].viewerDidAuthor == false)] | length) as $open_threads |
  (if .headRefOid and .viewerDidAuthor then $mine >= ($other.createdAt // "") and $conflict != "C" and $gate == "-" and
     $open_threads == 0
   else $mine != "" and $mine >= ($other.createdAt // "") and $mine >= ($commit.committedDate // "") and ($asked | not) end) as $settled |
  [.repository.nameWithOwner, .number,
   ([.headRefOid // "-", (.isDraft // false), $asked, $heard, $conflict, $gate, .baseRefName // "-"] | map(tostring) | join(",")),
   $settled, (.isDraft // false), .id, eyed, ($latest.id // "-"), (($latest // {}) | eyed),
   (if $own and $requested < $own then ($own | fromdate + 10 | todate) else "-" end)] | @tsv'
search_rows() {  # TYPE QUERY
  local fields="FIELDS_$1" kind=ISSUE
  [ "$1" != discussion ] || kind=DISCUSSION
  # The whole paged search shares one timeout; five of them still end inside the tick limit.
  $(timeout_cmd_for 100) gh api graphql --paginate -f q="$2" -f query="query(\$q:String!,\$endCursor:String){viewer{login}
    search(query:\$q,type:$kind,first:10,after:\$endCursor){pageInfo{hasNextPage endCursor} nodes{...F}}} ${!fields}" --jq "$ROWS"
}
item_row() {  # TYPE OWNER/REPO NUMBER
  local fields="FIELDS_$1" field
  case "$1" in pr) field=pullRequest ;; *) field=$1 ;; esac
  github graphql -f o="${2%%/*}" -f r="${2#*/}" -F n="$3" -f query="query(\$o:String!,\$r:String!,\$n:Int!){viewer{login}
    repository(owner:\$o,name:\$r){x:$field(number:\$n){...F}}} ${!fields}" --jq "$ROWS"
}
# True when NEW holds no work that OLD did not. A review request that is gone was answered,
# usually by our own review. U is no information about a conflict, so it matches anything.
# Fields an older runner did not record yet are not compared.
same_state() {  # OLD NEW
  awk -v old="$1" -v new="$2" 'BEGIN {
    n = split(old, a, ","); if (n > split(new, b, ",")) exit 1
    if (b[3] == "false") a[3] = "false"
    if (a[5] == "U") a[5] = "N"
    if (b[5] == "U") b[5] = a[5]
    # A thread shows only its last comment, so our reply can hide older words: newest
    # words that went back in time are not news.
    if (b[4] < a[4]) b[4] = a[4]
    for (k = 1; k <= n; k++) if (a[k] "" != b[k] "") exit 1
  }'
}
already_handled() {  # JOB_DIR FINGERPRINT; unchanged since a job last finished it
  local old n
  [ -s "$1/handled" ] && old=$(cat "$1/handled") && same_state "$old" "$2" || return 1
  # A record from an older runner lacks the newer fields: take them from now on, so a
  # later change to one of them is seen.
  n=$(printf '%s\n' "$old" | awk -F , '{print NF}')
  [ "$n" -ge "$(printf '%s\n' "$2" | awk -F , '{print NF}')" ] ||
    put "$1/handled" "$old,$(printf '%s\n' "$2" | cut -d , -f "$((n + 1))-")"
}

# Tell people on GitHub at once that the trigger worked, before any waiting. 👀 on a
# comment also means "judged" to pr-review-guard.sh, which refuses to approve past an
# unjudged comment. So the receipt is recorded in acked/<job id>/ first: the guard keeps
# that comment unjudged until the agent has judged it and removes the record. The guard
# reads only its own PR's records, and only comments matter to it.
acknowledge() {  # subject|latest ROW JOB_ID
  local repo number fp settled draft subject subject_eyed latest latest_eyed own target eyed
  IFS=$'\t' read -r repo number fp settled draft subject subject_eyed latest latest_eyed own <<< "$2"
  if [ "$1" = latest ] && [ "$latest" != - ]; then target=$latest; eyed=$latest_eyed
  else target=$subject; eyed=$subject_eyed
  fi
  leave_eyes "$target" "$repo#$number" "$3" "$eyed"
}
# The record is written even when 👀 is already there: an earlier job may have judged an
# older version of the comment and removed its record.
leave_eyes() {  # NODE_ID LABEL JOB_ID [already-eyed]
  case "$1" in ''|*[!A-Za-z0-9_=-]*) return 0 ;; esac
  case "$3:$1" in
    pr@*:PR_*|pr@*:PRR_*) ;;
    pr@*) mkdir -p "$ACKED/$3"; : > "$ACKED/$3/$1" ;;
  esac
  [ "${4:-false}" != true ] || return 0
  github graphql -f id="$1" -f query='mutation($id:ID!){addReaction(input:{subjectId:$id,content:EYES}){reaction{content}}}' \
    >/dev/null 2>&1 || log "WARNING: could not leave 👀 on $2"
}

# Our own post moves a notification too. It is an echo when it is no newer than that post
# and nothing else changed since the last or current run began. The time matters: asking
# for another review leaves the same fingerprint, but comes later.
own_echo() {  # ID UPDATED ROW
  local dir="$JOBS/$1" own base
  own=$(printf '%s' "$3" | cut -f 10); base="$dir/handled"
  [ ! -f "$dir/running" ] || base="$dir/fp"
  [ -n "$own" ] && [ "$own" != - ] && [ -s "$base" ] && [[ ! "$2" > "$own" ]] &&
    same_state "$(cat "$base")" "$(printf '%s' "$3" | cut -f 3)"
}

# --- job directory ------------------------------------------------------------
# jobs/<type>@<owner>@<repo>@<number>/ ; only the tick, under its lock, changes state:
#   pending     epoch it was queued        running     pid, process start time, epoch
#   started     ISO time of the last run   exit        status the job left behind
#   not_before  retry time after failures  attempts    failures in a row
#   fp          state the run started from handled     fp of the last finished run
#   calls       the user's own @self comments, for the next run; calls.run: for this one
job_id() {
  local owner=${2%%/*} name=${2#*/}
  case "$1" in pr|issue|discussion) ;; *) return 1 ;; esac
  case "$owner" in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac
  case "$name" in ''|.|..|*[!A-Za-z0-9_.-]*) return 1 ;; esac
  case "$3" in ''|0*|*[!0-9]*) return 1 ;; esac
  printf '%s@%s@%s@%s\n' "$1" "$owner" "$name" "$3"
}
put() { printf '%s\n' "$2" > "$1.tmp" && mv -f "$1.tmp" "$1"; }
enqueue() {  # ID REASON; a live event also cancels a retry delay
  local dir="${JOBS:?}/${1:?}"
  mkdir -p "$dir"
  [ -f "$dir/pending" ] || { put "$dir/pending" "$(epoch)"; log "queued $1 ($2)"; }
  [ "$2" = sweep ] || rm -f "${dir:?}/not_before" "${dir:?}/attempts"
}
idle() { [ ! -f "$JOBS/$1/pending" ] && [ ! -f "$JOBS/$1/running" ]; }

# What a clean exit left behind: "progress" continues at once, "stuck" saved nothing
# new and backs off, "parked" waits for something outside and is retried by the sweep.
# A reviewed handoff the run just saved is a review that had no time left to be posted.
leftover() {  # ID
  local type owner repo number file phase=reviewing
  IFS=@ read -r type owner repo number <<< "$1"
  case "$type" in
    pr) file="$STATE_DIR/process-prs-handoff-${#owner}-$owner-${#repo}-$repo-$number.state"
        [ ! -f "$file" ] || phase=$(sed -n '8p;8q' "$file") ;;
    issue) file="$STATE_DIR/issue-checkpoints/$owner-$repo-$number" ;;
    *) return 0 ;;
  esac
  [ -e "$file" ] || return 0
  if [ "$phase" = blocked ]; then echo parked
  elif [ -n "$(find "$file" -newer "$JOBS/$1/started" 2>/dev/null | head -1)" ]; then echo progress
  elif [ "$phase" = reviewed ]; then echo parked
  else echo stuck
  fi
}

reap() {
  local dir id pid ident since status rest attempts delay now file at early
  # A skill that has to look again later (conventions §9) leaves an epoch in wake-at. The
  # file is taken before it is acted on: one the skill replaced meanwhile with a later time
  # goes back, unless the skill has already written yet another.
  for file in "$JOBS"/*/wake-at; do
    at=$(cat "$file" 2>/dev/null || true)
    case "$at" in ''|*[!0-9]*) ;; *) [ "$at" -le "$(epoch)" ] || continue ;; esac
    mv -f "$file" "$file.taken" 2>/dev/null || continue
    at=$(cat "$file.taken" 2>/dev/null || true); rm -f "${file:?}.taken"
    case "$at" in ''|*[!0-9]*) ;; *) [ "$at" -le "$(epoch)" ] || { [ -e "$file" ] || put "$file" "$at"; continue; } ;; esac
    dir=${file%/wake-at}; enqueue "${dir##*/}" timer
  done
  for dir in "$JOBS"/*/; do
    dir=${dir%/}; id=${dir##*/}; now=$(epoch)
    [ -f "$dir/running" ] || continue
    IFS=$'\t' read -r pid ident since < "$dir/running" || true
    if [ ! -f "$dir/exit" ]; then
      if [ "$pid" = - ]; then
        [ $((now - since)) -ge 120 ] || continue
      elif same_process "$pid" "$ident"; then
        [ $((now - since)) -gt $((MAX_RUNTIME + 300)) ] || continue
        log "ERROR: $id still running after $((now - since))s; killing it"
      fi
    fi
    status=$(cat "$dir/exit" 2>/dev/null || echo died)
    end_processes "$id" "$since"
    rest=""; [ "$status" != 0 ] || rest=$(leftover "$id")
    # Saving work while most of the budget is unused is the early stop process-prs
    # forbids; the third such run in a row backs off like a failure.
    if [ "$rest" = progress ] && [ $((now - since)) -lt $((MAX_RUNTIME / 2)) ]; then
      early=$(($(cat "$dir/early" 2>/dev/null || echo 0) + 1)); put "$dir/early" "$early"
      [ "$early" -lt 3 ] || rest="ended early $early times in a row"
    else
      rm -f "${dir:?}/early"
    fi
    if [ "$status" = 0 ] && { [ -z "$rest" ] || [ "$rest" = progress ] || [ "$rest" = parked ]; }; then
      rm -f "${dir:?}/attempts" "${dir:?}/not_before"
      case "$rest" in
        progress) log "$id saved partial work; continuing"; enqueue "$id" continue ;;
        parked) log "$id is waiting on something outside; the hourly sweep retries it" ;;
        *) log "$id finished"; rm -f "${dir:?}/calls.run"; [ ! -s "$dir/fp" ] || mv -f "$dir/fp" "$dir/handled" ;;
      esac
    else
      # Never dropped: 5, 10, 20, 40, 80, then every 120 minutes until it succeeds.
      attempts=$(($(cat "$dir/attempts" 2>/dev/null || echo 0) + 1))
      put "$dir/attempts" "$attempts"
      if [ -f "$dir/pending" ]; then
        # Something new arrived during the run; that event is not delayed.
        log "$id failed (status $status${rest:+, $rest}, attempt $attempts); a newer event runs it again now"
      else
        delay=7200; [ "$attempts" -ge 6 ] || delay=$((300 * (1 << (attempts - 1))))
        put "$dir/not_before" $((now + delay)); put "$dir/pending" "$now"
        log "$id failed (status $status${rest:+, $rest}, attempt $attempts); retrying in $((delay / 60)) min"
      fi
    fi
    rm -f "${dir:?}/running" "${dir:?}/exit"
  done
}

# --- triggers -----------------------------------------------------------------
discussion_number() {  # REPO TITLE; notifications carry no number for discussions
  local found
  found=$(github graphql -f q="repo:$1 in:title \"$(printf '%s' "$2" | tr '"\\' '  ')\"" \
    -f query='query($q:String!){search(query:$q,type:DISCUSSION,first:50){nodes{... on Discussion{number title}}}}' \
    --jq '.data.search.nodes[] | [(.number|tostring), .title] | @tsv') || return 1
  printf '%s\n' "$found" | T="$2" awk -F '\t' '$2 == ENVIRON["T"] {n = $1; c++} END {if (c == 1) print n}'
}

iso_at() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ; }
notifications() {
  local rows thread updated reason kind repo url title type number id row where start since="" next held=""
  # Only what changed since the last complete pass, with an hour of overlap, and the inbox
  # is never paged through. A Discussion that cannot be found yet holds the watermark back
  # for up to a day, so it is tried again however long its lookup keeps failing.
  start=$(epoch)
  [ ! -s "$STATE_DIR/notifications-since" ] || since="&since=$(cat "$STATE_DIR/notifications-since")"
  rows=$(github "/notifications?per_page=50$since" --paginate --jq '.[] | [.id, .updated_at, .reason, .subject.type,
    .repository.full_name, (.subject.url // "-"), (.subject.title // "-")] | @tsv') ||
    { log 'ERROR: cannot read notifications; check gh auth status'; return 0; }
  while IFS=$'\t' read -r thread updated reason kind repo url title; do
    case "$thread" in ''|*[!0-9]*) continue ;; esac
    [ "$(cat "$SEEN/$thread" 2>/dev/null)" != "$updated" ] || continue
    number=${url##*/}
    case "$kind" in
      PullRequest) type=pr ;;
      Issue) type=issue ;;
      Discussion) type=discussion
        # No match yet (search indexing lags) or several: try again next tick.
        if [ "$url" = - ] && ! { number=$(discussion_number "$repo" "$title") && [ -n "$number" ]; }; then
          [ -n "$held" ] && [[ ! "$updated" < "$held" ]] || held=$updated; continue
        fi ;;
      *) put "$SEEN/$thread" "$updated"; continue ;;
    esac
    if ! id=$(job_id "$type" "$repo" "$number"); then
      log "WARNING: notification $thread has no usable subject; leaving it unread"
      put "$SEEN/$thread" "$updated"; continue
    fi
    row=$(item_row "$type" "$repo" "$number") || row=""
    if [ -n "$row" ] && own_echo "$id" "$updated" "$row"; then put "$SEEN/$thread" "$updated"; continue; fi
    # A run that started after this event has read it already.
    [[ "$(cat "$JOBS/$id/started" 2>/dev/null)" > "$updated" ]] || enqueue "$id" "$reason"
    where=latest; case "$reason" in review_requested|assign) where=subject ;; esac
    if [ -n "$row" ]; then acknowledge "$where" "$row" "$id"
    else log "WARNING: could not read $id to leave 👀"
    fi
    put "$SEEN/$thread" "$updated"
  done <<< "$rows"
  next=$(iso_at $((start - 3600)))
  [ -z "$held" ] || [[ ! "$held" < "$next" ]] || [[ "$held" < "$(iso_at $((start - 86400)))" ]] || next=$held
  put "$STATE_DIR/notifications-since" "$next"
}

# Being added as a reviewer, seen directly: it also works when the notification was
# read elsewhere or muted.
review_requests() {
  local now_asked repo number id row
  now_asked=$(github graphql --paginate -f q='is:pr is:open archived:false review-requested:'"$ME" -f query='
    query($q:String!,$endCursor:String){search(query:$q,type:ISSUE,first:100,after:$endCursor){pageInfo{hasNextPage endCursor}
      nodes{... on PullRequest{number isDraft repository{nameWithOwner}}}}}' \
    --jq '.data.search.nodes[] | select(.isDraft | not) | "\(.repository.nameWithOwner) \(.number)"') ||
    { log 'WARNING: cannot search review requests'; return 0; }
  # A PR that newly appears is new work, even when its state matches an earlier run.
  while read -r repo number; do
    ! grep -Fqx -- "$repo $number" "$STATE_DIR/review-requests" 2>/dev/null || continue
    id=$(job_id pr "$repo" "$number") || continue
    enqueue "$id" reviewer-added
    if row=$(item_row pr "$repo" "$number") && [ -n "$row" ]; then acknowledge subject "$row" "$id"; fi
  done <<< "$now_asked"
  put "$STATE_DIR/review-requests" "$now_asked"
}

# The user calls the runner by writing "@<own login>" personally. GitHub notifies nobody
# about their own words, so read what this login wrote lately. Agents post under the same
# login, but with the good-fellow marker; that marker is what keeps their posts from
# starting jobs in a loop. Quotes and code do not call; a fence ends only at one at least as
# long, and an inline span only at a run of as many backticks, within its paragraph.
# Reviews and inline comments in private repositories are only listed by the events feed,
# which can lag a little. Someone
# else's edit makes a post theirs: GraphQL names the last editor, and the events feed
# carries the text as the user first wrote it.
# gh runs --jq with Go's regexp, which has no backreferences or lookaround, so fences
# and spans are matched by plain jq instead of by regex.
CALLS='def run($re): [match($re).captures[0].string] | first;
  def unfence: [foreach split("\n")[] as $l ({f: null};
    if .f == null then ($l | run("^[ \t]{0,3}(`{3,}|~{3,})")) as $open |
      if $open == null then {f: null, o: $l} else {f: $open, o: " "} end
    else ($l | run("^[ \t]{0,3}(`+|~+)[ \t]*$")) as $close |
      {f: (if $close != null and $close[0:1] == .f[0:1] and ($close | length) >= (.f | length)
           then null else .f end), o: " "}
    end; .o)] | join("\n");
  def spans: [match("`+"; "g") | [.offset, .length]] as $r |
    foreach range(0; $r | length) as $k ({n: 0};
      if $k < .n then .s = null
      else ([first(range($k + 1; $r | length) | select($r[.][1] == $r[$k][1]))] | first) as $j |
        if $j == null then {n: ($k + 1), s: null} else {n: ($j + 1), s: [$r[$k][0], $r[$j][0] + $r[$j][1]]} end
      end; .s // empty);
  def unspan: [split("\n[ \t]*\n"; null)[] | explode as $p | [0, (spans[]), length] as $c |
    [range(0; $c | length; 2) | $p[$c[.]:$c[. + 1]] | implode] | join(" ")] | join("\n\n");
  def call: ((.editor.login // "LOGIN") | ascii_downcase) == ("LOGIN" | ascii_downcase) and
    ((.body // "") | (contains("good-fellow:v1") | not) and
     (gsub("\r\n"; "\n") | unfence | gsub("(?m)^(    |\t).*$"; " ") | unspan |
      gsub("(?m)^[ \t]*>.*$"; " ") |
      test("(^|[^A-Za-z0-9_/.-])@LOGIN($|[^A-Za-z0-9_/-])"; "i")));
  def row: select(call) | [.id, .at, (.url |
    capture("^https://[^/]+/(?<r>[^/]+/[^/]+)/(?<k>pull|issues|discussions)/(?<n>[0-9]+)") |
    {pull: "pr", issues: "issue", discussions: "discussion"}[.k], .r, .n), .url] | @tsv;'
self_mentions() {
  local filter=${CALLS//LOGIN/$ME} f='id url createdAt lastEditedAt editor{login} body' rows more node at type repo number url id first week
  local newest='orderBy:{field:UPDATED_AT,direction:DESC}'
  rows=$(github graphql -f query="query{viewer{
      issueComments(first:50,orderBy:{field:UPDATED_AT,direction:DESC}){nodes{$f}} repositoryDiscussionComments(last:20){nodes{$f}}
      issues(first:10,$newest){nodes{$f}} pullRequests(first:10,$newest){nodes{$f}} repositoryDiscussions(first:10,$newest){nodes{$f}}}}" \
    --jq "$filter"' .data.viewer[].nodes[] | . + {at: (.lastEditedAt // .createdAt)} | row') ||
    { log 'WARNING: cannot read your own comments'; rows=""; }
  more=$(github "/users/$ME/events?per_page=100" --jq "$filter"' .[] | select(.type | test("^PullRequestReview")) |
    (.payload.comment // .payload.review) | {id: .node_id, url: .html_url, body, at: (.updated_at // .submitted_at)} | row') ||
    { log 'WARNING: cannot read your own review comments'; more=""; }
  # What was written before this feature ran, or over a week ago, is history.
  [ -s "$STATE_DIR/self-since" ] || put "$STATE_DIR/self-since" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  first=$(cat "$STATE_DIR/self-since")
  week=$(date -u -d '7 days ago' +%Y-%m-%d 2>/dev/null || date -u -v-7d +%Y-%m-%d)
  while IFS=$'\t' read -r node at type repo number url; do
    case "$node" in ''|*[!A-Za-z0-9_=-]*) continue ;; esac
    [[ "$at" > "$first" && "$at" > "$week" ]] && [ "$(cat "$SEEN/$node" 2>/dev/null)" != "$at" ] || continue
    id=$(job_id "$type" "$repo" "$number") || continue
    mkdir -p "$JOBS/$id"; printf '%s\n' "$url" >> "$JOBS/$id/calls"
    enqueue "$id" self-mention
    leave_eyes "$node" "$url" "$id"
    put "$SEEN/$node" "$at"
  done <<< "$rows"$'\n'"$more"
}

# Hourly safety net. It runs no agent itself: it compares every open item with the state
# of its last finished job and queues only those nobody has handled. This is also what
# notices work that sends no notification: a conflict, red CI, or CI turning green.
sweep() {
  local now last since type query rows repo number fp settled draft rest id failed=0 queued=0 owner dir open=" "
  now=$(epoch); last=$(cat "$STATE_DIR/sweep-last" 2>/dev/null || echo 0)
  [ $((now - last)) -ge "$SWEEP_SECONDS" ] || return 0
  since=$(date -u -d '7 days ago' +%Y-%m-%d 2>/dev/null || date -u -v-7d +%Y-%m-%d)
  while IFS='|' read -r type query; do
    rows=$(search_rows "$type" "$query") || { log "WARNING: sweep search failed: $query"; failed=1; continue; }
    while IFS=$'\t' read -r repo number fp settled draft rest; do
      id=$(job_id "$type" "$repo" "$number") || continue
      open="$open$id "
      idle "$id" && [ "$draft" = false ] && ! already_handled "$JOBS/$id" "$fp" || continue
      # A PR whose thread shows our side had the last word is recorded unseen. An issue
      # or a Discussion has outcomes only its own skill can judge, so it runs once.
      if [ "$type" = pr ] && [ "$settled" = true ] && [ ! -f "$JOBS/$id/handled" ]; then
        mkdir -p "$JOBS/$id"; put "$JOBS/$id/handled" "$fp"
      else
        enqueue "$id" sweep; queued=$((queued + 1))
      fi
    done <<< "$rows"
  done <<EOF
pr|is:pr is:open archived:false involves:$ME
pr|is:pr is:open archived:false review-requested:$ME
pr|is:pr is:open archived:false reviewed-by:$ME
issue|is:issue is:open archived:false assignee:$ME
discussion|mentions:$ME updated:>=$since
EOF
  $(timeout_cmd_for 120) "$HANDOFF_TOOL" prune || true
  while IFS=$'\t' read -r owner repo number rest; do
    id=$(job_id pr "$owner/$repo" "$number") || continue
    if idle "$id"; then enqueue "$id" sweep; queued=$((queued + 1)); fi
  done <<< "$("$HANDOFF_TOOL" show)"
  ! idle maintenance || enqueue maintenance sweep
  find "${SEEN:?}" -type f -mtime +30 -delete 2>/dev/null || true
  # A 👀 record matters while its PR can still be approved, however long that takes. It
  # goes once GitHub says the PR is closed; only PRs the searches missed are asked.
  for dir in "$ACKED"/pr@*; do
    id=${dir##*/}
    [ -d "$dir" ] && idle "$id" || continue
    case "$open" in *" $id "*) continue ;; esac
    IFS=@ read -r type owner repo number <<< "$id"
    [ "$(github "repos/$owner/$repo/pulls/$number" --jq .state 2>/dev/null)" = closed ] || continue
    find "${dir:?}" -depth -delete 2>/dev/null || true
  done
  find "${STATE_DIR:?}/logs" -name '*.log' -mtime +14 -delete 2>/dev/null || true
  # After a failed search, try again in 10 minutes rather than in an hour.
  [ "$failed" -eq 0 ] || now=$((now - SWEEP_SECONDS + 600))
  put "$STATE_DIR/sweep-last" "$now"
  log "sweep: $queued unhandled item(s) queued"
}

# --- starting jobs ------------------------------------------------------------
dispatch() {
  local dir id now running=0 young=0 waiting="" queued since left=0
  now=$(epoch)
  for dir in "$JOBS"/*/; do
    dir=${dir%/}
    if [ -f "$dir/running" ]; then
      running=$((running + 1)); since=$(cut -f 3 "$dir/running")
      [ $((now - since)) -ge 180 ] || young=$((young + 1))
    elif [ -f "$dir/pending" ] && [ "$(cat "$dir/not_before" 2>/dev/null || echo 0)" -le "$now" ]; then
      waiting="$waiting$(cat "$dir/pending") ${dir##*/}"$'\n'
    fi
  done
  waiting=$(printf '%s' "$waiting" | sort -n)
  BUSY=""
  while read -r queued id; do
    [ -n "$id" ] || continue
    if [ -z "$BUSY" ]; then
      if [ "$running" -ge "$MAX_JOBS" ]; then BUSY="$running jobs running, limit $MAX_JOBS"
      else has_capacity "$young" || true
      fi
    fi
    if [ -n "$BUSY" ]; then left=$((left + 1)); continue; fi
    dir="$JOBS/$id"
    # Claim first, then look for a manual run's claim (conventions §9): of two claims
    # made at once, at least one side sees the other. Claims over two hours old are dead.
    put "$dir/running" "$(printf -- '-\t-\t%s' "$now")"
    if [ -d "$dir/manual" ] && [ $((now - $(mtime_of "$dir/manual"))) -lt 7200 ]; then
      rm -f "${dir:?}/running"; continue
    fi
    rm -f "${dir:?}/exit" "${dir:?}/fp"
    put "$dir/started" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    rm -f "${dir:?}/pending"
    # Kept until a run finishes; one written during a run waits for the next.
    [ ! -f "$dir/calls" ] || { cat "$dir/calls" >> "$dir/calls.run"; rm -f "${dir:?}/calls"; }
    GOOD_FELLOW_JOB="$id@$now" nohup "$DEPLOY_DIR/run-good-fellow.sh" job "$id" < /dev/null \
      >> "$STATE_DIR/logs/job-$id-$(date +%Y%m%d-%H%M%S).log" 2>&1 &
    running=$((running + 1)); young=$((young + 1))
    log "started $id after $((now - queued))s in the queue"
  done <<< "$waiting"
  [ "$left" -eq 0 ] || log "waiting: $left job(s) stay queued until there is room ($BUSY)"
}

# Availability is checked for each candidate; credentials being present do not
# prove that an agent will actually complete the job.
agent_available() {
  local probe_status
  case "$1" in
    claude) command -v claude >/dev/null 2>&1 &&
            { [ -n "${CLAUDE_CODE_OAUTH_TOKEN:-}" ] || [ -s "$HOME/.claude/.credentials.json" ]; } ;;
    codex)  command -v codex >/dev/null 2>&1 && [ -s "$HOME/.codex/auth.json" ] ;;
    antigravity)
      AGY_SSH_SESSION=0
      if [ -z "${GOOD_FELLOW_ANTIGRAVITY_MODEL:-}" ]; then
        [ "${GOOD_FELLOW_AGENT:-}" != antigravity ] || log "skipping antigravity: set GOOD_FELLOW_ANTIGRAVITY_MODEL"
        return 1
      fi
      if command -v jq >/dev/null 2>&1 && command -v agy >/dev/null 2>&1; then
        probe_status=0
        $(timeout_cmd_for 10) agy login --status >/dev/null 2>&1 || probe_status=$?
        [ "$probe_status" -ne 0 ] || return 0
        # agy 1.6.4 uses a separate file-backed token store when logged in over SSH.
        # Cron strips SSH_*, so retry with SSH_CONNECTION=1 only when none are set.
        if [ -z "${SSH_CONNECTION:-}${SSH_CLIENT:-}${SSH_TTY:-}" ] &&
           [ "$probe_status" -ne 124 ] && [ "$probe_status" -ne 137 ] &&
           ( export SSH_CONNECTION=1; $(timeout_cmd_for 10) agy login --status >/dev/null 2>&1 ); then
          AGY_SSH_SESSION=1
          return 0
        fi
      fi
      log "skipping antigravity: check jq, agy and agy login --status"
      return 1 ;;
    cursor) command -v cursor-agent >/dev/null 2>&1 ;;
    *) return 1 ;;
  esac
}
# --add-dir "$HOME": jobs clone into ~/<repo> and work in ~/.good-fellow/worktrees, both
# outside REPO_DIR; without it those writes are blocked with nobody present to approve.
run_agent() {
  case "$1" in
    claude) $TIMEOUT_CMD claude -p "$PROMPT" --add-dir "$HOME" \
              --disable-slash-commands \
              --allowedTools Bash Read Grep Glob Write Edit MultiEdit TodoWrite ;;
    codex)  CODEX_HOME="$DEPLOY_DIR/codex-home" $TIMEOUT_CMD codex exec \
              --ignore-user-config --ephemeral --dangerously-bypass-approvals-and-sandbox \
              "$PROMPT" ;;
    antigravity)
      # Print mode can exit zero with status SUCCESS even after denying a tool.
      set -- --no-server --disable-slash-commands --output-format json
      [ "${GOOD_FELLOW_ANTIGRAVITY_TURBO-1}" != 1 ] || set -- "$@" --dangerously-skip-permissions
      [ ! -d "$STATE_DIR/worktrees" ] || set -- "$@" --add-dir "$STATE_DIR/worktrees"
      [ ! -f "$STATE_DIR/agy-settings.json" ] || set -- "$@" --settings "$STATE_DIR/agy-settings.json"
      # A descendant can inherit stdout and keep a pipe open past the deadline.
      # Read the regular file as soon as the CLI exits, even on timeout.
      local output cli_status=0 json_status=0
      output=$(mktemp "${TMPDIR:-/tmp}/good-fellow-agy.XXXXXX") || return 1
      (
        trap 'rm -f "$output"' EXIT
        # Separate offsets let jq read from byte zero. Unlink before agy
        # writes so even SIGKILL cannot leave a response on disk by name.
        exec 3< "$output" 4> "$output" || exit 1
        rm -f "$output" || exit 1
        trap - EXIT
        [ "${AGY_SSH_SESSION:-0}" != 1 ] || export SSH_CONNECTION=1
        $TIMEOUT_CMD agy "$@" --model "$GOOD_FELLOW_ANTIGRAVITY_MODEL" --print "$PROMPT" </dev/null >&4 3<&- 4>&- || cli_status=$?
        jq -er 'if (.denied_actions | length) > 0 then error("agy denied tools: \(.denied_actions); partial response: \(.response); error: \(.error)")
          elif .status == "SUCCESS" and (.response | type == "string" and test("\\S")) then .response
          else error("agy returned no successful response: \(.error // .status)") end' <&3 || json_status=$?
        # Empty or truncated JSON must not mask exit 124 or 137.
        [ "$cli_status" -eq 0 ] || exit "$cli_status"
        exit "$json_status"
      ) ;;
    cursor) $TIMEOUT_CMD cursor-agent --print --force "$PROMPT" ;;
  esac
}
# Retry unsuccessful attempts regardless of their error text: jobs are re-entrant. Every
# CLI gets at most one attempt, including an explicit preference.
run_prompt() {
  local agent="${GOOD_FELLOW_AGENT:-}" candidate attempted=" " status=1 remaining
  case "$agent" in
    '') set -- claude codex antigravity cursor ;;
    antigravity) set -- antigravity claude codex cursor ;;
    claude|codex|cursor) set -- "$agent" antigravity claude codex cursor ;;
    *) log "FATAL: invalid GOOD_FELLOW_AGENT: $agent"; return 64 ;;
  esac
  cd "$REPO_DIR"
  for candidate in "$@"; do
    case "$attempted" in *" $candidate "*) continue ;; esac
    # Even an explicit agy preference must never start an interactive login.
    if [ "$candidate" = antigravity ] || [ "$candidate" != "$agent" ]; then
      agent_available "$candidate" || continue
    fi
    remaining=$((GOOD_FELLOW_RUN_DEADLINE_EPOCH - $(epoch)))
    if [ "$attempted" != " " ]; then
      if [ "$remaining" -le $((GOOD_FELLOW_MIN_REVIEW_SECONDS + 120)) ]; then
        log "$agent failed (status $status); ${remaining}s left is too little to restart"; break
      fi
      log "$agent failed (status $status); falling back to $candidate with ${remaining}s left"
      # What the failed CLI started must not keep working beside its replacement.
      # A dry run (an upgrade smoke test) inherits the job of the agent that started it.
      [ -z "${GOOD_FELLOW_JOB:-}" ] || [ "${GOOD_FELLOW_DRY_RUN:-0}" = 1 ] ||
        end_processes "${GOOD_FELLOW_JOB%@*}" "${GOOD_FELLOW_JOB##*@}" $$
    fi
    attempted="$attempted$candidate "; agent=$candidate; status=0
    log "agent CLI: $agent"
    TIMEOUT_CMD=$(timeout_cmd_for "$remaining")
    run_agent "$agent" || status=$?
    [ "$status" -ne 0 ] || break
  done
  [ "$attempted" != " " ] || { log "FATAL: no authenticated agent CLI; run onboard"; return 78; }
  [ "$status" -eq 0 ] || log "incomplete after attempts:$attempted(status $status)"
  return "$status"
}
set_deadline() {
  GOOD_FELLOW_RUN_STARTED_AT_EPOCH=$(epoch)
  GOOD_FELLOW_RUN_DEADLINE_EPOCH=$((GOOD_FELLOW_RUN_STARTED_AT_EPOCH + MAX_RUNTIME))
  GOOD_FELLOW_RUN_STOP_AT_EPOCH=$((GOOD_FELLOW_RUN_DEADLINE_EPOCH - 120))
  export GOOD_FELLOW_RUN_STARTED_AT_EPOCH GOOD_FELLOW_RUN_DEADLINE_EPOCH GOOD_FELLOW_RUN_STOP_AT_EPOCH
}

# --- one job ------------------------------------------------------------------
job() {
  local id=$1 type owner repo number owner_skill note row status=0
  DIR="$JOBS/$id"
  [ -f "$DIR/running" ] || { printf 'jobs are started by the runner\n' >&2; return 64; }
  put "$DIR/running" "$(printf '%s\t%s\t%s' $$ "$(started_at $$)" "$(cut -f 3 "$DIR/running")")"
  trap 'put "$DIR/exit" "$?"' EXIT
  set_deadline
  if [ "$id" = maintenance ]; then
    # Offline until the configured interval is over, and no agent unless source changed.
    note=$($(timeout_cmd_for 300) "$REPO_DIR/skills/onboard/scripts/maintenance-check.sh" "$SOURCE_REPO" 2>&1) ||
      { log "$note"; log 'maintenance: check failed or timed out; keeping the current deployment'; return 0; }
    log "$note"
    case "$note" in *'maintenance: source_updated='*) ;; *) return 0 ;; esac
    PROMPT="You are running unattended good-fellow maintenance. Read $REPO_DIR/docs/conventions.md, then
perform the existing-install upgrade mode of $STATE_DIR/source/skills/onboard/SKILL.md from
$STATE_DIR/source. Preserve the instruction cache/baseline and existing auth; refresh skill
links and atomically publish the new immutable deployment. If verification fails, leave the
current deployment active. No user is present: never wait for input."
  else
    IFS=@ read -r type owner repo number <<< "$id"
    case "$type" in
      pr) owner_skill=process-prs ;; issue) owner_skill=fix-assigned-issues ;;
      discussion) owner_skill=join-discussions ;; *) log "invalid job $id"; return 64 ;;
    esac
    # Taken before the agent reads anything, so whatever arrives later still differs.
    if row=$(item_row "$type" "$owner/$repo" "$number") && [ -n "$row" ]; then put "$DIR/fp" "$(printf '%s' "$row" | cut -f 3)"; fi
    PROMPT="You are running one unattended good-fellow job on behalf of the user.

Target: $type $owner/$repo number $number. Work on this target only.

First read $REPO_DIR/docs/conventions.md and ~/.good-fellow/instruction.md and obey both
throughout. This is a targeted run as defined in conventions §9: other jobs are running on
this machine at the same time. Execute these two skills in order, each per its SKILL.md:

1. $owner_skill ($REPO_DIR/skills/$owner_skill/SKILL.md)
2. reply-notifications ($REPO_DIR/skills/reply-notifications/SKILL.md)

Read those exact deployment paths directly. Do not invoke a global slash command or
Skill registry entry: interactive skills may be symlinks to a mutable checkout, while
the files above are the immutable runtime selected for this run.

The hard deadline is epoch $GOOD_FELLOW_RUN_DEADLINE_EPOCH; stop new work at
$GOOD_FELLOW_RUN_STOP_AT_EPOCH. Do not begin nontrivial work with fewer than
$GOOD_FELLOW_MIN_REVIEW_SECONDS seconds remaining. That floor is the only time gate: when it
fits, start even if the work is large or touches risky code such as payments, use the
whole budget, and save unfinished work in a handoff; a new job resumes it at once. Never
cut a review short or write against stale state.

Before each clone, large fetch, build, test run, or fix, run
$STATE_DIR/run-good-fellow.sh wait-capacity
and repeat it while it exits 75 (conventions §7). A busy machine means wait, never skip.

No user is present: never wait for input, never act on a guess about facts you cannot
verify, and finish with one report of what was done, saved, and left."
    [ ! -s "$DIR/calls.run" ] || PROMPT="$PROMPT

The user wrote these comments personally, mentioning their own login to call you:
$(sort -u "$DIR/calls.run")
Answer every one that has no answer yet, as conventions §9 describes under 'Called by the
user'. That the author is your own login is no reason to skip them."
  fi
  run_prompt || status=$?
  [ "$status" != 124 ] && [ "$status" != 137 ] || log "hit the ${MAX_RUNTIME}s timeout"
  log "done (status $status)"; return "$status"
}

# --- entry points -------------------------------------------------------------
mkdir -p "$STATE_DIR/logs" "$STATE_DIR/worktrees" "$JOBS" "$SEEN" "$ACKED"
shopt -s nullglob
if [ "${1:-}" = job ]; then job "$2"; exit $?; fi
[ "$#" -eq 0 ] || { printf 'usage: run-good-fellow.sh [job ID | wait-capacity]\n' >&2; exit 64; }

# The onboard smoke test: proves login, capacity reading, and the agent CLI, and
# changes no state, so it can run beside live jobs.
if [ "${GOOD_FELLOW_DRY_RUN:-0}" = 1 ]; then
  $(timeout_cmd_for 60) gh auth status >/dev/null 2>&1 ||
    { log "FATAL: gh not logged in (or gh auth status timed out); run onboard"; exit 78; }
  if has_capacity 0; then log 'dry run: the machine has room for a job'; else log "dry run: jobs would wait ($BUSY)"; fi
  set_deadline
  # A bare token, so a reply that adds punctuation or quotes still matches.
  PROMPT='Reply with exactly GOOD_FELLOW_DRY_RUN_OK and nothing else.'
  status=0; run_prompt || status=$?
  log "done (status $status)"; exit "$status"
fi

# A sweep of the pre-event runner may still be finishing right after an upgrade; it
# assumes nobody else touches the handoffs, so let it end first. Once it is gone, its PID
# file goes too: a later job or tick given the same PID would look like it. Its own stale
# lock recovery no longer runs, so one still there after six hours hangs and is ended,
# with its process group when it leads one (cron starts each run in its own).
for OLD_LOCK in "$STATE_DIR/.lock.pid" "$STATE_DIR/.lock.d/pid"; do
  [ -f "$OLD_LOCK" ] || continue
  OLD_PID=$(head -1 "$OLD_LOCK")
  case "$OLD_PID:$(ps -o args= -p "${OLD_PID:-0}" 2>/dev/null)" in
    "$$:"*) ;;
    *run-good-fellow.sh)
      if [ $(($(epoch) - $(mtime_of "$OLD_LOCK"))) -lt 21600 ]; then
        log "an older sweep (PID $OLD_PID) is still finishing; waiting for it"; exit 0
      fi
      log "ERROR: an older sweep (PID $OLD_PID) has held its lock for over 6 hours; ending it"
      if [ "$(ps -o pgid= -p "$OLD_PID" 2>/dev/null | tr -d ' ')" = "$OLD_PID" ]; then kill -- "-$OLD_PID" 2>/dev/null || true
      else kill "$OLD_PID" 2>/dev/null || true
      fi
      exit 0 ;;
  esac
  rm -f "${OLD_LOCK:?}"
done

# One tick at a time. Ticks are short and jobs never hold this lock, so nothing a job
# leaks can block the next tick; a tick that is dead or older than 10 minutes is replaced.
TICK_LOCK="$STATE_DIR/tick.lock"
if ! mkdir "$TICK_LOCK" 2>/dev/null; then
  holder=""; ident=""
  [ ! -f "$TICK_LOCK/pid" ] || IFS=$'\t' read -r holder ident < "$TICK_LOCK/pid" || true
  age=$(($(epoch) - $(mtime_of "$TICK_LOCK")))
  if [ "$age" -le 60 ] && [ -z "$holder" ]; then exit 0; fi
  if [ -n "$holder" ] && same_process "$holder" "$ident"; then
    [ "$age" -gt 600 ] || { log "previous tick (PID $holder) still going after ${age}s; skipping"; exit 0; }
    log "ERROR: tick PID $holder stuck for ${age}s; killing it"
    kill "$holder" 2>/dev/null || true; sleep 2; kill -9 "$holder" 2>/dev/null || true
  fi
  # Reclaim one at a time, and only the lock judged dead above: another tick may have
  # replaced it meanwhile. A reclaimer that died leaves a lock older than a minute.
  if ! mkdir "$TICK_LOCK.reclaim" 2>/dev/null; then
    [ $(($(epoch) - $(mtime_of "$TICK_LOCK.reclaim"))) -le 60 ] || rmdir "$TICK_LOCK.reclaim" 2>/dev/null || true
    exit 0
  fi
  now_holder=""; now_ident=""
  [ ! -f "$TICK_LOCK/pid" ] || IFS=$'\t' read -r now_holder now_ident < "$TICK_LOCK/pid" || true
  if [ "$now_holder:$now_ident" = "$holder:$ident" ] && { [ -n "$holder" ] || [ $(($(epoch) - $(mtime_of "$TICK_LOCK"))) -gt 60 ]; }; then
    find "${TICK_LOCK:?}" -depth -delete 2>/dev/null || true
  fi
  mkdir "$TICK_LOCK" 2>/dev/null || { rmdir "$TICK_LOCK.reclaim"; exit 0; }
  rmdir "$TICK_LOCK.reclaim"
fi
printf '%s\t%s\n' $$ "$(started_at $$)" > "$TICK_LOCK/pid"
# Release only a lock this tick still owns.
trap '[ "$(cut -f 1 "$TICK_LOCK/pid" 2>/dev/null)" != $$ ] || find "${TICK_LOCK:?}" -depth -delete' EXIT

reap
# The explicit login, never @me: Discussion search does not resolve that alias and
# answers with other people's threads, which a job would then reply in.
ME=$(github user --jq .login) || ME=""
case "$ME" in
  ''|*[!A-Za-z0-9_-]*) log 'ERROR: cannot read the GitHub login; check gh auth status. Queued jobs still run' ;;
  *) notifications; review_requests; self_mentions
     dispatch   # fresh events first; the sweep takes a while
     sweep ;;
esac
dispatch
put "$STATE_DIR/last-tick" "$(epoch)"
```

Write that reference implementation to the deployment, then build the stable launcher
shown below. Use quoted heredocs. Publish the pointer first (an old pre-launcher runner
ignores it), then atomically replace the launcher; after the first migration, every
pointer update selects a complete runner/runtime pair in one rename.

```bash
set -e
DEPLOY_DIR="<absolute DEPLOY_DIR created by the materialization block>"
VERSION_RUNNER_TMP="$DEPLOY_DIR/run-good-fellow.sh.tmp"
cat > "$VERSION_RUNNER_TMP" <<'GOOD_FELLOW_VERSION_RUNNER_EOF'
<the full version runner reference above>
GOOD_FELLOW_VERSION_RUNNER_EOF
chmod +x "$VERSION_RUNNER_TMP"
bash -n "$VERSION_RUNNER_TMP"
mv -f "$VERSION_RUNNER_TMP" "$DEPLOY_DIR/run-good-fellow.sh"

# Exercise the exact unpublished runner/runtime pair. Require the dry-run sentinel and
# final status instead of trusting the exit code. Match the sentinel loosely: models
# add punctuation or quotes to "exact" replies.
SMOKE_OUTPUT=$(GOOD_FELLOW_DRY_RUN=1 "$DEPLOY_DIR/run-good-fellow.sh" 2>&1)
printf '%s\n' "$SMOKE_OUTPUT"
printf '%s\n' "$SMOKE_OUTPUT" | grep -E '^[^[:alnum:]]*GOOD_FELLOW_DRY_RUN_OK[^[:alnum:]]*$' >/dev/null
printf '%s\n' "$SMOKE_OUTPUT" | grep -F 'done (status 0)' >/dev/null

LAUNCHER_TMP=$(mktemp "$HOME/.good-fellow/run-good-fellow.sh.XXXXXX")
cat > "$LAUNCHER_TMP" <<'GOOD_FELLOW_LAUNCHER_EOF'
#!/usr/bin/env bash
set -Eeuo pipefail
STATE_DIR="$HOME/.good-fellow"
POINTER="$STATE_DIR/deployment-current"
[ -f "$POINTER" ] && [ ! -L "$POINTER" ] || { printf 'missing good-fellow deployment pointer; run onboard\n' >&2; exit 66; }
IFS= read -r DEPLOY_DIR < "$POINTER" || { printf 'invalid good-fellow deployment pointer\n' >&2; exit 66; }
case "$DEPLOY_DIR" in "$STATE_DIR"/deploy-*) ;; *) printf 'unsafe good-fellow deployment pointer\n' >&2; exit 66 ;; esac
[ -x "$DEPLOY_DIR/run-good-fellow.sh" ] || { printf 'incomplete good-fellow deployment; run onboard\n' >&2; exit 66; }
exec "$DEPLOY_DIR/run-good-fellow.sh" "$@"
GOOD_FELLOW_LAUNCHER_EOF
chmod +x "$LAUNCHER_TMP"
bash -n "$LAUNCHER_TMP"

POINTER_TMP=$(mktemp "$HOME/.good-fellow/deployment-current.XXXXXX")
printf '%s\n' "$DEPLOY_DIR" > "$POINTER_TMP"
chmod 600 "$POINTER_TMP"
mv -f "$POINTER_TMP" "$HOME/.good-fellow/deployment-current"
mv -f "$LAUNCHER_TMP" "$HOME/.good-fellow/run-good-fellow.sh"

KEEP_DEPLOYMENTS=3
# A job keeps reading skills and scripts from the deployment it started on until it
# exits; its command line names that deployment. Spaces around the list keep
# deploy-1 from matching deploy-10.
ACTIVE_DEPLOYS=" $(ps -A -o args= 2>/dev/null |
  grep -o "$HOME/.good-fellow/deploy-[^/ ]*/run-good-fellow.sh" | sort -u | tr '\n' ' ') "
OLD_DEPLOYS=( "$HOME/.good-fellow"/deploy-* )
remove_count=$((${#OLD_DEPLOYS[@]} - KEEP_DEPLOYMENTS))
remove_index=0
while [ "$remove_index" -lt "$remove_count" ]; do
  OLD_DEPLOY=${OLD_DEPLOYS[$remove_index]}
  remove_index=$((remove_index + 1))
  # Glob order is lexicographic, not chronological: a stepped-back clock or a
  # same-second redeploy can sort the live deployment first. Never delete the
  # deployment just published, the one the pointer names, or one a job runs.
  [ "$OLD_DEPLOY" != "${DEPLOY_DIR:-}" ] || continue
  case "$ACTIVE_DEPLOYS" in *" $OLD_DEPLOY/run-good-fellow.sh "*) continue ;; esac
  [ "$OLD_DEPLOY" != "$(cat "$HOME/.good-fellow/deployment-current" 2>/dev/null)" ] || continue
  if [ -d "$OLD_DEPLOY" ] && [ ! -L "$OLD_DEPLOY" ]; then
    case "$OLD_DEPLOY" in
      "$HOME/.good-fellow"/deploy-*) find "$OLD_DEPLOY" -depth -delete ;;
    esac
  fi
done
```

Verify the launcher, pointer, and selected version runner before relying on them:
`bash -n ~/.good-fellow/run-good-fellow.sh`, `test -f
~/.good-fellow/deployment-current`, and `bash -n
"$(cat ~/.good-fellow/deployment-current)/run-good-fellow.sh"`.

## Step 6 — Scheduled job (every minute)

Use cron — it works on both Linux and macOS. Check `crontab -l` for
`run-good-fellow.sh`. If a good-fellow entry already exists, replace only that line with
the current one below, preserving every unrelated crontab entry; if it already matches,
report and skip. If no entry exists, append the new one. Older entries ran three times an
hour and wrote one log per run; left as they are, events wait up to 20 minutes.

When adding an entry, preserve existing entries and headers, with all paths under the
**current user's home** (run `echo $HOME` — never assume a username):

```
* * * * * $HOME/.good-fellow/run-good-fellow.sh >> $HOME/.good-fellow/logs/runner-$(date +\%Y\%m\%d).log 2>&1
```

(Write `$HOME` out as its literal value — cron does not reliably expand variables in
the command field on all systems.) A tick with nothing to do makes five small
GitHub requests, uses no model tokens, and logs nothing. If the crontab lacks
`SHELL`/`PATH`/`HOME` headers entirely, add them using this machine's actual values
(`echo $PATH`, `echo $HOME`) so `gh` and the agent CLI resolve — on macOS that must
include the Homebrew bin dir (`/opt/homebrew/bin` on Apple Silicon, `/usr/local/bin`
on Intel).

Install it in one command so it is a single approval and never leaves the crontab
half-written (`crontab -` replaces the whole table, so always start from the current
one):

```bash
{ crontab -l 2>/dev/null; echo '* * * * * <expanded command line>'; } | crontab -
```

Verify with `crontab -l` after writing.

macOS note: the first cron run may be blocked until the user grants `cron` Full Disk
Access (System Settings → Privacy & Security). If the smoke test below works but
`~/.good-fellow/last-tick` does not change every minute, tell the user to check that setting.

## Step 7 — Smoke test and summary

Run the generated runner once by hand in dry-run mode to prove that login, the
capacity reading, and the agent CLI work:

```bash
SMOKE_OUTPUT=$(GOOD_FELLOW_DRY_RUN=1 ~/.good-fellow/run-good-fellow.sh 2>&1)
printf '%s\n' "$SMOKE_OUTPUT"
printf '%s\n' "$SMOKE_OUTPUT" | grep -E '^[^[:alnum:]]*GOOD_FELLOW_DRY_RUN_OK[^[:alnum:]]*$' >/dev/null
printf '%s\n' "$SMOKE_OUTPUT" | grep -F 'done (status 0)' >/dev/null
```

A dry run takes no lock and changes no state, so it works while jobs run. It says
whether the machine has room for a job now. After the cron entry is in place, wait two
minutes and confirm that `~/.good-fellow/last-tick` is fresh.

The first real tick queues every unread notification and open review request, plus
what the sweep finds unhandled, so expect a batch of jobs and 👀 on those items.

Then report: agents the skills were installed for, gh account, gist status
(found/created + id), which agent CLI the runner will use, the cron schedule, the
job limit, and where logs land (`~/.good-fellow/logs/`).

Finally, tell the user to **restart their agent session**: agents build their skill
list at startup, so the session that just ran onboarding (and any other session that
was already open) will not recognize `/onboard`, `/process-prs`, or the other slash
commands until it is restarted.
