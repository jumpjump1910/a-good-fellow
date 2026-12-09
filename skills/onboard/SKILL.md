---
name: onboard
description: Set up or upgrade the good-fellow GitHub automation. Installs the skills for every agent on the machine, checks gh login, derives and creates the user's personal instruction gist when missing, verifies headless agent auth, publishes the runner, and installs a cron job that runs three times an hour with low-cost periodic source/gist synchronization. Use when the user says onboard, /onboard, set up good-fellow, initialize the GitHub agent, or upgrade an existing installation.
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
  | the user's crontab | the schedule (minutes 7, 27, and 47 each hour) |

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

When the scheduled maintenance prompt says the source was fast-forwarded, run
unattended upgrade mode: preserve `instruction.md` and `instruction.remote`, refresh
the skill symlinks from Step 1, and publish/verify a new immutable deployment with
Step 5. Do not repeat login, gist authoring, or cron installation. If the checkout is
dirty/diverged or a prerequisite is unsafe, log the reason and leave the current
deployment active; never ask a question from the scheduled run.

## Step 4 — Headless agent auth

The scheduled job needs an agent CLI that runs without a human. Check, in order
(matching the runner's auto-detect):

1. `claude`: usable if `~/.good-fellow/env` defines `CLAUDE_CODE_OAUTH_TOKEN`, or
   `~/.claude/.credentials.json` exists.
2. `codex`: usable if `~/.codex/auth.json` exists.
3. `cursor-agent`: usable if installed and `cursor-agent status` shows a login.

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
  Linux. No `flock` on macOS → fall back to an atomic `mkdir` lock. No GNU `timeout`
  on macOS → use `gtimeout` if present, else run without a hard limit.
- **Single instance, orphan-proof**: skip the tick if the previous run still holds
  the lock — but the lock design must make "stuck forever" impossible:
  - The runner **process itself** holds the lock. Never spawn a sentinel/background
    process to hold it: if that child leaks, every later tick sees "concurrent run"
    and silently skips for days (this happened in production).
  - Launch every child that can block or outlive its step — the agent, `gh auth
    status`, the maintenance check, the handoff tool — with the lock fd **closed**
    (`9>&-`), and bound the pre-agent network checks with `timeout`. A child that
    inherits the fd keeps the lock alive after the runner is killed; in production a
    pre-agent check hung on a memory-starved machine and its inherited fd held the
    lock for 15 hours, through every reclaim attempt.
  - Record the holder PID and acquisition time. A contender that finds a lock older
    than ~2×MAX_RUNTIME (healthy runs are hard-capped at MAX_RUNTIME) must treat it
    as stuck: under a separate reclaim lock, re-check, log loudly, kill the recorded
    holder, then (Linux) kill every other process that still has the lock file
    open, and reclaim — never skip. Signal only processes running longer than any
    healthy run (MAX_RUNTIME+300s), so a run that took the lock meanwhile, its
    children, or a reused PID are never killed. Close fd 9 inside a command
    substitution with `exec 9>&-` before its pipeline, since the substitution's own
    shell inherits the fd too.
  - Open the flock file with append (`9>>`), not truncate (`9>`): a truncating open
    happens even when the contender then fails to get the lock, which would reset
    the staleness clock on every tick.
  - Every skip logs the holder PID and lock age so repeated skips are diagnosable.
  - A dry run (`GOOD_FELLOW_DRY_RUN=1`, the smoke test) finding the lock held never
    skips, waits, or reclaims: it logs the holder and runs alongside without the
    lock, skipping maintenance and the early-stop backstop and using its own attempt
    mark. Upgrade mode publishes from inside a sweep that holds the lock; in
    production every scheduled upgrade failed its smoke test on that skip.
- **PATH**: cron strips the environment — rebuild a PATH covering `$HOME/.local/bin`,
  `/opt/homebrew/bin`, `/usr/local/bin`, and the system dirs.
- **Auth checks**: `gh auth status` must pass; agent CLI auto-detect in the order
  claude → codex → cursor-agent (`GOOD_FELLOW_AGENT` selects the first attempt).
  Any unsuccessful attempt falls back to an untried available CLI while the shared
  deadline leaves enough time. Do not classify error text to decide whether to retry.
- **Workspace access**: the sweeps clone into `~/<repo>` and use
  `~/.good-fellow/worktrees/`, both outside the runner's working directory. Grant
  access explicitly (`claude --add-dir "$HOME"`), otherwise those writes are blocked
  with nobody present to approve them and the run fails silently.
- **Claude invocation**: do NOT use `--dangerously-skip-permissions` (claude refuses
  it when running as root); pre-authorize tools with `--allowedTools` instead.
- **Timeout**: default 1080s so a run always ends before the next 20-minute tick.
  Preserve older `1800`-second configurations by clamping any value at or above the
  1200-second cadence to 1199 with a warning instead of bricking every scheduled run.
  Clamp an oversized review floor to the resulting cleanup-safe maximum for the same
  reason.
- **Memory gate**: right after the auth check and before the maintenance check,
  measure available memory (Linux `MemAvailable`, macOS free+inactive+speculative+
  purgeable pages). Below `GOOD_FELLOW_MIN_AVAILABLE_MB` (default 2048; 0 disables),
  never start a sweep that clones, builds, or tests: log the measurement and run the
  agent only for the notice-only pass of `docs/conventions.md` §7, handing it a
  one-line report (host, primary IP, available/total memory, load average, the three
  largest processes by name only). Skip maintenance and the early-stop backstop in
  that mode. An unmeasurable value counts as enough. In production a sweep kept
  starting on a machine at 97% memory with no swap, and everything on it timed out.
- **Early-stop backstop**: a model can end a clean attempt right after saving a
  `reviewing` handoff with most of the tick unused, despite process-prs forbidding it
  (in production one PR held the queue for hours this way). When an attempt exits 0,
  a `reviewing` handoff exists, a handoff file was written during that attempt, and
  the review floor plus 120s still fits, relaunch the same agent on that handoff —
  at most twice per tick. Requiring a write by the attempt that just ended means an
  agent that exits without touching the handoff can never loop.
- **Review priority and deadline**: run `process-prs` first, then the other owner
  sweeps, and run `reply-notifications` last so it can consume their receipts and
  clear only work they actually covered. Export absolute run and stop epochs, and
  reserve at least 120s for cleanup/reporting. Process PRs serially, applying the
  review-time floor only before each next deep item, and preserve HEAD/state handoff.
- **Immutable scheduled deployment**: copy `skills/`, `docs/`, and `AGENTS.md` into a
  versioned deployment alongside its matching runner. Publish only by atomically
  replacing `deployment-current`, a regular pointer file consumed by the stable
  launcher. A dirty/editing source checkout can never change a sweep mid-run.
- **Immutable skill resolution**: Claude must not receive its global `Skill` tool;
  the prompt requires direct reads from the deployment. Codex runs with a paired
  minimal `CODEX_HOME` whose `skills` points only at the deployment runtime (and whose
  auth file may point at the user's credential). Never let scheduled agents resolve
  the interactive skill symlinks in `~/.claude/skills` or `~/.codex/skills`.
- **Log rotation**: delete logs in `~/.good-fellow/logs` older than 14 days.
- **Deployment retention**: after a new pointer is published and verified, retain the
  three newest real `deploy-*` directories and remove older immutable deployments,
  never the one a live lock holder is still running (upgrade mode publishes from
  inside a sweep, and a manual redeploy can overlap one).
- **Token-free maintenance gate**: before invoking an agent, run the bundled
  `maintenance-check.sh`. It stays offline between checks (48 hours by default),
  compares gist content without model context, preserves local edits/conflicts, and
  fast-forwards only its private managed source under `~/.good-fellow/source` (never
  the user's checkout). Invoke upgrade mode in the already scheduled agent run only
  when source code actually changed. Override the cadence
  with `GOOD_FELLOW_SYNC_INTERVAL_SECONDS` (for example `4147200` for 48 days).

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
set -Eeuo pipefail

STATE_DIR="$HOME/.good-fellow"
DEPLOY_DIR=$(cd "$(dirname "$0")" && pwd -P)
REPO_DIR="$DEPLOY_DIR/runtime"
SOURCE_REPO="<REPO_ROOT>"
[ -d "$REPO_DIR/skills" ] && [ -d "$REPO_DIR/docs" ] || { printf 'incomplete good-fellow deployment; run onboard\n' >&2; exit 66; }
[ -f "$STATE_DIR/env" ] && { set -a; . "$STATE_DIR/env"; set +a; }
MAX_RUNTIME="${GOOD_FELLOW_MAX_RUNTIME:-1080}"
GOOD_FELLOW_MIN_REVIEW_SECONDS="${GOOD_FELLOW_MIN_REVIEW_SECONDS:-480}"
case "$MAX_RUNTIME" in ''|0[0-9]*|*[!0-9]*) printf 'invalid GOOD_FELLOW_MAX_RUNTIME\n' >&2; exit 64 ;; esac
case "$GOOD_FELLOW_MIN_REVIEW_SECONDS" in ''|0[0-9]*|*[!0-9]*) printf 'invalid GOOD_FELLOW_MIN_REVIEW_SECONDS\n' >&2; exit 64 ;; esac
GOOD_FELLOW_MIN_AVAILABLE_MB="${GOOD_FELLOW_MIN_AVAILABLE_MB:-2048}"
case "$GOOD_FELLOW_MIN_AVAILABLE_MB" in ''|0[0-9]*|*[!0-9]*) printf 'invalid GOOD_FELLOW_MIN_AVAILABLE_MB\n' >&2; exit 64 ;; esac
export GOOD_FELLOW_MIN_AVAILABLE_MB
[ "$MAX_RUNTIME" -gt 180 ] || { printf 'GOOD_FELLOW_MAX_RUNTIME must be at least 181 seconds\n' >&2; exit 64; }
if [ "$MAX_RUNTIME" -ge 1200 ]; then
  printf 'GOOD_FELLOW_MAX_RUNTIME=%s reaches/exceeds the 20-minute cadence; clamping to 1199\n' "$MAX_RUNTIME" >&2
  MAX_RUNTIME=1199
fi
[ "$GOOD_FELLOW_MIN_REVIEW_SECONDS" -ge 60 ] || { printf 'GOOD_FELLOW_MIN_REVIEW_SECONDS must be at least 60 seconds\n' >&2; exit 64; }
MAX_REVIEW_FLOOR=$((MAX_RUNTIME - 120))
if [ "$GOOD_FELLOW_MIN_REVIEW_SECONDS" -gt "$MAX_REVIEW_FLOOR" ]; then
  printf 'GOOD_FELLOW_MIN_REVIEW_SECONDS=%s exceeds the cleanup-safe maximum; clamping to %s\n' \
    "$GOOD_FELLOW_MIN_REVIEW_SECONDS" "$MAX_REVIEW_FLOOR" >&2
  GOOD_FELLOW_MIN_REVIEW_SECONDS=$MAX_REVIEW_FLOOR
fi
GOOD_FELLOW_RUN_STARTED_AT_EPOCH=$(date +%s)
GOOD_FELLOW_RUN_DEADLINE_EPOCH=$((GOOD_FELLOW_RUN_STARTED_AT_EPOCH + MAX_RUNTIME))
GOOD_FELLOW_RUN_STOP_AT_EPOCH=$((GOOD_FELLOW_RUN_DEADLINE_EPOCH - 120))
export GOOD_FELLOW_MIN_REVIEW_SECONDS GOOD_FELLOW_RUN_STARTED_AT_EPOCH
export GOOD_FELLOW_RUN_DEADLINE_EPOCH GOOD_FELLOW_RUN_STOP_AT_EPOCH
export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/usr/sbin:/bin:/sbin:$PATH"
mkdir -p "$STATE_DIR/logs" "$STATE_DIR/worktrees"
log() { printf '[%s] %s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$*"; }

# Parameterised by seconds so a fallback run inherits only the time this tick has
# left, never a fresh full MAX_RUNTIME that would overrun the cron cadence.
timeout_cmd_for() {
  if command -v timeout >/dev/null 2>&1; then printf 'timeout --kill-after=30 %s' "$1"
  elif command -v gtimeout >/dev/null 2>&1; then printf 'gtimeout --kill-after=30 %s' "$1"
  fi
}

# --- single-instance lock, orphan-proof ---------------------------------------
# The runner PROCESS holds the lock (flock on Linux, atomic mkdir on macOS). Every
# child that can block or outlive a step is started with the lock fd closed (9>&-), so
# a hung or leaked subprocess can never keep the lock. A lock older than STALE_AFTER
# cannot belong to a healthy run (runs are capped at MAX_RUNTIME): one reclaimer at a
# time kills the holder and every process still holding the lock file open — but only
# processes older than any healthy run — and reclaims, never skipping forever.
LOCK="$STATE_DIR/.lock"; PIDFILE="$STATE_DIR/.lock.pid"
STALE_AFTER=$((MAX_RUNTIME * 2 + 300))
STALE_PID_AGE=$((MAX_RUNTIME + 300))
age_of() { m=$(stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || echo 0); echo $(( $(date +%s) - m )); }
# Seconds PID has been running; empty when it is gone. etime ([[dd-]hh:]mm:ss) is the
# portable column (etimes is procps-only).
pid_age() {
  ps -o etime= -p "$1" 2>/dev/null | awk '{n = split($1, a, /[-:]/); s = a[n] + a[n-1] * 60
    if (n >= 3) s += a[n-2] * 3600; if (index($1, "-")) s += a[1] * 86400; print s}'
}
# True only for a live process older than any healthy run, so a run that took the
# lock meanwhile — and its children — is never signalled, nor a reused PID.
is_stale_pid() { a=$(pid_age "$1"); [ -n "$a" ] && [ "$a" -gt "$STALE_PID_AGE" ]; }
LOCK_REAL="$(cd "$STATE_DIR" && pwd -P)/.lock"
# Linux only: sets LEAKED to the stale PIDs other than this runner that have the lock
# file open. A child that inherited fd 9 from a killed holder keeps the flock alive
# after the holder is gone. find runs straight from this shell (no subshell or
# pipeline, which would themselves inherit fd 9 and be listed) with the lock fd closed.
lock_users() {
  LEAKED=""
  [ -d /proc/self/fd ] || return 0
  find /proc/[0-9]*/fd -maxdepth 1 -lname "$LOCK_REAL" > "$LOCK.users" 2>/dev/null 9>&- || true
  while IFS=/ read -r _ _ pid _; do
    [ "$pid" = "$$" ] && continue
    case " $LEAKED " in *" $pid "*) continue ;; esac
    is_stale_pid "$pid" && LEAKED="$LEAKED $pid"
  done < "$LOCK.users"
  rm -f "$LOCK.users"
}

# A dry run (the onboard smoke test) changes nothing, so a held lock never makes it
# skip, wait, or reclaim: upgrade mode publishes from inside a sweep and runs its smoke
# test while that sweep holds the lock. It runs alongside without taking the lock.
LOCK_SHARED=0
if [ "${GOOD_FELLOW_DRY_RUN:-0}" = "1" ]; then
  if command -v flock >/dev/null 2>&1; then flock -n "$LOCK" true || LOCK_SHARED=1
  elif [ -d "$LOCK.d" ]; then LOCK_SHARED=1
  fi
fi
if [ "$LOCK_SHARED" -eq 1 ]; then
  holder=$(cat "$PIDFILE" 2>/dev/null || cat "$LOCK.d/pid" 2>/dev/null || echo unknown)
  log "dry run: lock held by $holder; checking without it"
elif command -v flock >/dev/null 2>&1; then
  exec 9>>"$LOCK"   # >> not >: opening must not reset the staleness clock
  if ! flock -n 9; then
    holder=$(cat "$PIDFILE" 2>/dev/null || echo unknown); age=$(age_of "$PIDFILE")
    if [ "$age" -le "$STALE_AFTER" ]; then
      log "previous run still going (holder $holder, ${age}s); skipping this tick"; exit 0
    fi
    # One reclaimer at a time, re-checked under the reclaim lock: another runner may
    # have reclaimed, or a new run taken the lock, since the first look.
    exec 8>>"$LOCK.reclaim"
    flock -n 8 || { log "another runner is reclaiming the lock; skipping this tick"; exit 0; }
    if ! flock -n 9; then
      holder=$(cat "$PIDFILE" 2>/dev/null || echo unknown); age=$(age_of "$PIDFILE")
      if [ "$age" -le "$STALE_AFTER" ]; then
        log "previous run still going (holder $holder, ${age}s); skipping this tick"; exit 0
      fi
      log "ERROR: lock stuck for ${age}s (holder $holder); killing holder and reclaiming"
      if is_stale_pid "$holder"; then
        kill "$holder" 2>/dev/null || true; sleep 5; kill -9 "$holder" 2>/dev/null || true
      fi
      if ! flock -w 5 9; then
        lock_users
        if [ -n "$LEAKED" ]; then
          log "ERROR: lock still held by leaked processes:$LEAKED; killing them"
          kill $LEAKED 2>/dev/null || true; sleep 5; kill -9 $LEAKED 2>/dev/null || true
        fi
        flock -w 30 9 || { log "FATAL: lock still held after killing $holder$LEAKED; manual cleanup needed"; exit 75; }
      fi
    fi
    exec 8>&-
  fi
  echo $$ > "$PIDFILE"
else
  if ! mkdir "$LOCK.d" 2>/dev/null; then
    holder=$(cat "$LOCK.d/pid" 2>/dev/null || echo unknown); age=$(age_of "$LOCK.d")
    if kill -0 "$holder" 2>/dev/null && [ "$age" -le "$STALE_AFTER" ]; then
      log "previous run still going (holder $holder, ${age}s); skipping this tick"; exit 0
    fi
    log "reclaiming stale lock (holder $holder no longer valid, age ${age}s)"
    kill "$holder" 2>/dev/null || true
    rm -rf "$LOCK.d"; mkdir "$LOCK.d" || { log "FATAL: cannot reclaim lock"; exit 75; }
  fi
  echo $$ > "$LOCK.d/pid"
  trap 'rm -rf "$LOCK.d" 2>/dev/null || true' EXIT
fi

# Network calls before the agent are bounded too: on a stalled network or a
# thrashing machine they would otherwise hang with the lock held until STALE_AFTER.
$(timeout_cmd_for 60) gh auth status >/dev/null 2>&1 9>&- ||
  { log "FATAL: gh not logged in (or gh auth status timed out); run onboard"; exit 78; }

# --- memory gate --------------------------------------------------------------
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
# Identifies the machine for whoever reads the notice. The route lookup sends no packet.
primary_ip() {
  ip=$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p')
  [ -n "$ip" ] || ip=$(hostname -I 2>/dev/null | awk '{print $1}')
  [ -n "$ip" ] || ip=$(ipconfig getifaddr "$(route -n get default 2>/dev/null | awk '/interface:/{print $2}')" 2>/dev/null)
  printf '%s' "${ip:-unknown}"
}
RESOURCE_LOW=0; RESOURCE_REPORT=""
read -r MEM_AVAILABLE_MB MEM_TOTAL_MB <<< "$(memory_mb)" || true
if [ -n "${MEM_TOTAL_MB:-}" ] && [ "$GOOD_FELLOW_MIN_AVAILABLE_MB" -gt 0 ] &&
   [ "$MEM_AVAILABLE_MB" -lt "$GOOD_FELLOW_MIN_AVAILABLE_MB" ]; then
  RESOURCE_LOW=1
  # Process names only: command lines and paths can carry tokens or home directories.
  TOP_PROCS=$(ps -A -o rss= -o comm= 2>/dev/null | sort -rn |
    awk 'NR <= 3 {n = $0; sub(/^ *[0-9]+ +/, "", n); sub(/.*\//, "", n); printf "%s%s %dMB", (NR > 1 ? ", " : ""), n, $1 / 1024}') || true
  RESOURCE_REPORT="host $(hostname) (IP $(primary_ip)); available memory $MEM_AVAILABLE_MB MB of $MEM_TOTAL_MB MB, below the $GOOD_FELLOW_MIN_AVAILABLE_MB MB floor; load average $(uptime | sed 's/.*load averages*: //'); largest processes: ${TOP_PROCS:-unknown}"
  log "resources low: $RESOURCE_REPORT; running the notice-only pass"
fi

# Network/model economy: this deterministic gate is fully offline between due
# checks and never places gist/repository metadata in the model context. A dry run
# without the lock leaves it to the run that holds the lock.
MAINTENANCE_NOTE=""
MAINTENANCE_TOOL="$REPO_DIR/skills/onboard/scripts/maintenance-check.sh"
if [ "$RESOURCE_LOW" -eq 0 ] && [ "$LOCK_SHARED" -eq 0 ] && [ -x "$MAINTENANCE_TOOL" ]; then
  # exec 9>&- first: the substitution's own shell must not hold the lock either.
  MAINTENANCE_OUTPUT=$(exec 9>&-; $(timeout_cmd_for 300) "$MAINTENANCE_TOOL" "$SOURCE_REPO" 2>&1) || {
    log "maintenance: check failed or timed out; keeping the current deployment"
    log "$MAINTENANCE_OUTPUT"
    MAINTENANCE_OUTPUT=""
  }
  [ -z "$MAINTENANCE_OUTPUT" ] || log "$MAINTENANCE_OUTPUT"
  case "$MAINTENANCE_OUTPUT" in
    *'maintenance: source_updated='*)
      MAINTENANCE_NOTE="Before the owner sweeps, perform onboard existing-install upgrade mode from $STATE_DIR/source. Preserve the instruction cache/baseline and existing auth/cron; refresh skill links and atomically publish the new immutable deployment. If verification fails, leave the current deployment active and continue this sweep."
      ;;
  esac
fi

# Availability is checked for each candidate; credentials being present do not
# prove that an agent will actually complete the sweep.
agent_available() {
  case "$1" in
    claude) command -v claude >/dev/null 2>&1 &&
            { [ -n "${CLAUDE_CODE_OAUTH_TOKEN:-}" ] || [ -s "$HOME/.claude/.credentials.json" ]; } ;;
    codex)  command -v codex >/dev/null 2>&1 && [ -s "$HOME/.codex/auth.json" ] ;;
    cursor) command -v cursor-agent >/dev/null 2>&1 ;;
    *) return 1 ;;
  esac
}

AGENT="${GOOD_FELLOW_AGENT:-}"
if [ -z "$AGENT" ]; then
  for AGENT_CANDIDATE in claude codex cursor; do
    if agent_available "$AGENT_CANDIDATE"; then AGENT=$AGENT_CANDIDATE; break; fi
  done
  [ -n "$AGENT" ] || { log "FATAL: no authenticated agent CLI (claude/codex/cursor-agent); run onboard"; exit 78; }
fi
case "$AGENT" in claude|codex|cursor) ;; *) log "FATAL: invalid GOOD_FELLOW_AGENT: $AGENT"; exit 64 ;; esac
log "agent CLI: $AGENT"

# Shared by the sweep prompt and the early-stop continuation prompt below.
PROMPT_RULES="Read those exact deployment paths directly. Do not invoke a global slash command or
Skill registry entry: interactive skills may be symlinks to a mutable checkout, while
the files above are the immutable runtime selected for this sweep.

The hard deadline is epoch $GOOD_FELLOW_RUN_DEADLINE_EPOCH; stop new work at
$GOOD_FELLOW_RUN_STOP_AT_EPOCH. Do not begin a nontrivial PR review with fewer than
$GOOD_FELLOW_MIN_REVIEW_SECONDS seconds remaining. That floor is the only time gate:
when it fits, start the current item even if it is large or touches risky code such
as payments, use the whole budget on it, and checkpoint unfinished work in a handoff
that the next tick resumes. Never defer or rotate past work merely because it looks too big
for the time left, and never cut a review short or write against stale state. The
final reply-notifications cleanup may use its explicit cutoff near the hard deadline;
it is reserved cleanup, not new owner work.

Process PRs one at a time. Before each next deep PR item, use the review-time floor:
continue when enough time remains, otherwise stop without bulk-skipping the queue tail.
Respect the persistent queue and resume only a valid HEAD/state-bound handoff.
If a required runtime/service is unavailable, follow process-prs' blocked-handoff
path: retain incomplete evidence, rotate the visited row without a coverage receipt,
and continue to the next row while time permits. Do not end the PR sweep early merely
because this item needs an unavailable prerequisite.

No user is present: never wait for input, never act on a guess about facts you cannot
verify, and finish with one consolidated report of everything done, checkpointed,
and skipped."
PROMPT="You are running an unattended good-fellow sweep on behalf of the user.

$MAINTENANCE_NOTE

First read $REPO_DIR/docs/conventions.md and ~/.good-fellow/instruction.md and obey
both throughout. Then execute these four skills in order, each per its SKILL.md:

1. process-prs         ($REPO_DIR/skills/process-prs/SKILL.md)
2. fix-assigned-issues ($REPO_DIR/skills/fix-assigned-issues/SKILL.md)
3. join-discussions    ($REPO_DIR/skills/join-discussions/SKILL.md)
4. reply-notifications ($REPO_DIR/skills/reply-notifications/SKILL.md)

$PROMPT_RULES"
if [ "$RESOURCE_LOW" -eq 1 ]; then
  PROMPT="You are running an unattended good-fellow sweep on behalf of the user, but this
machine is below its memory floor, measured just before this run:

$RESOURCE_REPORT

First read $REPO_DIR/docs/conventions.md and ~/.good-fellow/instruction.md and obey
both throughout. Run only the notice-only pass of conventions.md §7 with the report
above, using the selection rules of process-prs, fix-assigned-issues, join-discussions,
and reply-notifications under $REPO_DIR/skills/ to find the items owed a response. Do
not clone, fetch, build, test, fix, or review anything, and change no local queue,
handoff, receipt, or notification-read state.

No user is present: never wait for input, and finish with one report listing every
notice posted and every item that already had a current one."
fi
# A bare token, so a reply that adds punctuation or quotes still matches the smoke test.
DRY_RUN_PROMPT='Reply with exactly GOOD_FELLOW_DRY_RUN_OK and nothing else.'
[ "${GOOD_FELLOW_DRY_RUN:-0}" = "1" ] && PROMPT=$DRY_RUN_PROMPT

TIMEOUT_CMD=$(timeout_cmd_for "$MAX_RUNTIME")

# 9>&- everywhere: the agent (and anything it leaks) must never inherit the lock fd.
# --add-dir "$HOME": sweeps clone into ~/<repo> and work in ~/.good-fellow/worktrees,
# both outside REPO_DIR; without it those writes are blocked and nobody is present to
# approve them, so the run would fail silently.
run_agent() {
  case "$1" in
    claude) $TIMEOUT_CMD claude -p "$PROMPT" --add-dir "$HOME" \
              --disable-slash-commands \
              --allowedTools Bash Read Grep Glob Write Edit MultiEdit TodoWrite 9>&- ;;
    codex)  CODEX_HOME="$DEPLOY_DIR/codex-home" $TIMEOUT_CMD codex exec \
              --ignore-user-config --ephemeral --dangerously-bypass-approvals-and-sandbox \
              "$PROMPT" 9>&- ;;
    cursor) $TIMEOUT_CMD cursor-agent --print --force "$PROMPT" 9>&- ;;
  esac
}

# Retry unsuccessful attempts regardless of their error text. The sweeps are
# re-entrant: resume their durable queue/handoffs and check existing marked outcomes
# before writing. Every CLI gets at most one attempt, including an explicit preference.
cd "$REPO_DIR"
# Touched before every agent attempt; the early-stop backstop below only continues a
# handoff that the attempt which just ended actually wrote. A dry run without the lock
# keeps its own mark, so it cannot hide the lock holder's handoff writes.
ATTEMPT_MARK="$STATE_DIR/.attempt-started"
[ "$LOCK_SHARED" -eq 0 ] || ATTEMPT_MARK="$STATE_DIR/.attempt-started.dry-run"
STATUS=1
ATTEMPTED=" "
for AGENT_CANDIDATE in "$AGENT" claude codex cursor; do
  case "$ATTEMPTED" in *" $AGENT_CANDIDATE "*) continue ;; esac
  # Try the explicitly selected first agent even if availability detection would
  # reject it, then let failure fall through to the remaining available CLIs.
  if [ "$ATTEMPTED" != " " ] && ! agent_available "$AGENT_CANDIDATE"; then continue; fi
  REMAINING=$((GOOD_FELLOW_RUN_DEADLINE_EPOCH - $(date +%s)))
  if [ "$ATTEMPTED" != " " ]; then
    if [ "$REMAINING" -le $((GOOD_FELLOW_MIN_REVIEW_SECONDS + 120)) ]; then
      log "$AGENT failed (status $STATUS); ${REMAINING}s left is too little to restart; rolls to next tick"
      break
    fi
    log "$AGENT failed (status $STATUS); falling back to $AGENT_CANDIDATE with ${REMAINING}s left"
  fi
  ATTEMPTED="$ATTEMPTED$AGENT_CANDIDATE "
  TIMEOUT_CMD=$(timeout_cmd_for "$REMAINING")
  AGENT=$AGENT_CANDIDATE; STATUS=0
  touch "$ATTEMPT_MARK"
  run_agent "$AGENT" || STATUS=$?
  [ "$STATUS" -ne 0 ] || break
done
if [ "$STATUS" -ne 0 ]; then
  log "sweep incomplete after attempts:$ATTEMPTED(status $STATUS); remaining work rolls to next tick"
fi

# Early-stop backstop. process-prs forbids ending a tick right after saving a
# `reviewing` handoff while the floor still fits, but a model can do it anyway and
# starve every later row for hours. Continue that handoff in this tick instead. Only
# a handoff written by the attempt that just ended qualifies, so an agent that exits
# without touching it cannot loop; the floor and a cap of two bound the rest.
HANDOFF_TOOL="$REPO_DIR/skills/process-prs/scripts/pr-handoff.sh"
CONTINUATIONS=0
while [ "$RESOURCE_LOW" -eq 0 ] && [ "$LOCK_SHARED" -eq 0 ] && [ "$STATUS" -eq 0 ] && [ "$CONTINUATIONS" -lt 2 ] && [ -x "$HANDOFF_TOOL" ]; do
  REVIEWING=$(exec 9>&-; "$HANDOFF_TOOL" reviewing-key 2>/dev/null | tr '\t' ' ') || REVIEWING=""
  [ -n "$REVIEWING" ] || break
  WRITTEN=$(find "$STATE_DIR" -maxdepth 1 -name 'process-prs-handoff-*.state' \
    -newer "$ATTEMPT_MARK" 2>/dev/null) || WRITTEN=""
  [ -n "$WRITTEN" ] || break
  REMAINING=$((GOOD_FELLOW_RUN_DEADLINE_EPOCH - $(date +%s)))
  [ "$REMAINING" -gt $((GOOD_FELLOW_MIN_REVIEW_SECONDS + 120)) ] || break
  CONTINUATIONS=$((CONTINUATIONS + 1))
  log "$AGENT stopped with ${REMAINING}s left while $REVIEWING is reviewing; continuing it (continuation $CONTINUATIONS)"
  PROMPT="You are continuing an unattended good-fellow sweep on behalf of the user. The
previous agent attempt in this tick exited with ${REMAINING}s left right after saving
a reviewing handoff for $REVIEWING. Under process-prs that is a scheduling defect: a
reviewing save is a checkpoint, not a pause, and only the 90-second checkpoint before
the stop time ends work on the item.

First read $REPO_DIR/docs/conventions.md and ~/.good-fellow/instruction.md and obey
both throughout. Then:

1. process-prs         ($REPO_DIR/skills/process-prs/SKILL.md): the reviewing handoff
   is row 1. Resume it and keep working it — fix, test, commit, push, reply — until it
   finalizes, hits a real blocker, or the 90-second checkpoint arrives. Then continue
   the queue while the floor fits.
2. reply-notifications ($REPO_DIR/skills/reply-notifications/SKILL.md) as the final
   cleanup. fix-assigned-issues and join-discussions already ran this tick; skip them.

$PROMPT_RULES"
  [ "${GOOD_FELLOW_DRY_RUN:-0}" = "1" ] && PROMPT=$DRY_RUN_PROMPT
  TIMEOUT_CMD=$(timeout_cmd_for "$REMAINING")
  touch "$ATTEMPT_MARK"
  STATUS=0
  run_agent "$AGENT" || STATUS=$?
done

if [ "$STATUS" = 124 ] || [ "$STATUS" = 137 ]; then
  log "hit the ${MAX_RUNTIME}s timeout; rest rolls to next tick"
fi
find "$STATE_DIR/logs" -name '*.log' -mtime +14 -delete 2>/dev/null || true
log "done (status $STATUS)"; exit "$STATUS"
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
# A sweep keeps reading skills and scripts from the deployment it started on until
# it exits. The lock records the runner PID; its command line names that deployment.
ACTIVE_DEPLOY=""
for LOCK_PID_FILE in "$HOME/.good-fellow/.lock.pid" "$HOME/.good-fellow/.lock.d/pid"; do
  LOCK_PID=$(cat "$LOCK_PID_FILE" 2>/dev/null) || continue
  kill -0 "$LOCK_PID" 2>/dev/null || continue
  ACTIVE_DEPLOY=$(ps -o args= -p "$LOCK_PID" 2>/dev/null |
    grep -o "$HOME/.good-fellow/deploy-[^/ ]*" | head -n 1) || ACTIVE_DEPLOY=""
  break
done
OLD_DEPLOYS=( "$HOME/.good-fellow"/deploy-* )
remove_count=$((${#OLD_DEPLOYS[@]} - KEEP_DEPLOYMENTS))
remove_index=0
while [ "$remove_index" -lt "$remove_count" ]; do
  OLD_DEPLOY=${OLD_DEPLOYS[$remove_index]}
  remove_index=$((remove_index + 1))
  # Glob order is lexicographic, not chronological: a stepped-back clock or a
  # same-second redeploy can sort the live deployment first. Never delete the
  # deployment just published, the one the pointer names, or the one a sweep runs.
  [ "$OLD_DEPLOY" != "${DEPLOY_DIR:-}" ] || continue
  [ "$OLD_DEPLOY" != "$ACTIVE_DEPLOY" ] || continue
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

## Step 6 — Scheduled job (three times an hour)

Use cron — it works on both Linux and macOS. Check `crontab -l` for
`run-good-fellow.sh`. If a good-fellow entry already exists, update only its schedule
to the current one below, preserving its command and every unrelated crontab entry;
if it already matches, report and skip. If no entry exists, append the new one.

When adding an entry, preserve existing entries and headers, with all paths under the
**current user's home** (run `echo $HOME` — never assume a username):

```
7,27,47 * * * * $HOME/.good-fellow/run-good-fellow.sh >> $HOME/.good-fellow/logs/cron-$(date +\%Y\%m\%d-\%H\%M).log 2>&1
```

(Write `$HOME` out as its literal value — cron does not reliably expand variables in
the command field on all systems.) Use minutes 7, 27, and 47, off the hour, to avoid the
top-of-hour cron rush and other jobs on the machine. If the crontab lacks
`SHELL`/`PATH`/`HOME` headers entirely, add them using this machine's actual values
(`echo $PATH`, `echo $HOME`) so `gh` and the agent CLI resolve — on macOS that must
include the Homebrew bin dir (`/opt/homebrew/bin` on Apple Silicon, `/usr/local/bin`
on Intel).

Install it in one command so it is a single approval and never leaves the crontab
half-written (`crontab -` replaces the whole table, so always start from the current
one):

```bash
{ crontab -l 2>/dev/null; echo '7,27,47 * * * * <expanded command line>'; } | crontab -
```

Verify with `crontab -l` after writing.

macOS note: the first cron run may be blocked until the user grants `cron` Full Disk
Access (System Settings → Privacy & Security). If the smoke test below works but
scheduled runs produce no logs, tell the user to check that setting.

## Step 7 — Smoke test and summary

Run the generated runner once by hand in dry-run mode to prove auth + locking +
logging work end to end:

```bash
SMOKE_OUTPUT=$(GOOD_FELLOW_DRY_RUN=1 ~/.good-fellow/run-good-fellow.sh 2>&1)
printf '%s\n' "$SMOKE_OUTPUT"
printf '%s\n' "$SMOKE_OUTPUT" | grep -E '^[^[:alnum:]]*GOOD_FELLOW_DRY_RUN_OK[^[:alnum:]]*$' >/dev/null
printf '%s\n' "$SMOKE_OUTPUT" | grep -F 'done (status 0)' >/dev/null
```

A dry run never skips on a held lock: while a sweep is in flight it logs `dry run:
lock held by N; checking without it` and must still print the sentinel. A `previous
run still going ... skipping this tick` line means the runner predates that rule and
is **not** a smoke-test pass; wait for that sweep to finish, then retry.

Then report: agents the skills were installed for, gh account, gist status
(found/created + id), which agent CLI the runner will use, the cron schedule, and
where logs land (`~/.good-fellow/logs/`).

Finally, tell the user to **restart their agent session**: agents build their skill
list at startup, so the session that just ran onboarding (and any other session that
was already open) will not recognize `/onboard`, `/process-prs`, or the other slash
commands until it is restarted.
