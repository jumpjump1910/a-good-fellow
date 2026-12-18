---
name: check-status
description: Report the health of the good-fellow automation - which jobs are running or waiting right now, whether the cron job is installed and firing every minute, what the recent jobs did, and why they failed or are waiting. Diagnoses a busy machine, expired credentials, timeouts, and blocked writes. Use when the user asks about cron job status, whether the bot is running, why nothing happened, or to check on the automation.
---

# Check Status

Read-only health check of the good-fellow automation. Read `docs/conventions.md`
(repo root of this skill) first.

**Do not change anything without asking.** Every remediation below is a suggestion to
put in front of the user; only act after they say so. The one exception is reading
logs and process state, which is always safe.

This skill is diagnostic, so unlike the sweeps it may ask questions — but it must never
*block* on one. If it is running with no user present (e.g. someone added it to a
schedule), print the findings and the recommended commands and exit; do not wait, and
do not remediate on your own.

Lead the report with a one-line verdict — healthy / running now / degraded / not
running at all — then the supporting detail.

## 1. What is running and waiting right now?

Each PR, issue, or Discussion has a directory `~/.good-fellow/jobs/<type>@<owner>@<repo>@<number>/`:

```bash
cd ~/.good-fellow/jobs && for d in */; do d=${d%/}
  [ -f "$d/running" ] && echo "running $d pid=$(cut -f1 "$d/running") since=$(cat "$d/started")"
  [ -f "$d/pending" ] && echo "waiting $d queued=$(cat "$d/pending") retry_after=$(cat "$d/not_before" 2>/dev/null || echo -) failures=$(cat "$d/attempts" 2>/dev/null || echo 0)"
done; true
```

Both at once is normal: something new arrived during the run, and it runs again afterwards.
A `running` entry whose process is gone is picked up by the next tick. Compare a job's age
with `GOOD_FELLOW_MAX_RUNTIME` (3600s by default); one older than that plus 300s should
have been killed.

## 2. Is the schedule installed and firing?

```bash
crontab -l 2>/dev/null | grep -n 'run-good-fellow'
echo $(( $(date +%s) - $(cat ~/.good-fellow/last-tick) ))s since the last complete tick
tail -20 "$(ls -t ~/.good-fellow/logs/runner-*.log | head -1)"
```

The schedule is `* * * * *`. A tick with nothing to do logs nothing, so judge by
`last-tick` (at most about two minutes old), not by the newest log.

- No crontab entry → onboarding never finished the schedule step. Suggest `/onboard`.
- Entry at `7,27,47` → the schedule of the old runner; events wait up to 20 minutes.
  Suggest `/onboard`.
- `last-tick` missing or old → cron is not executing the job, or every tick fails. Usual
  causes: on macOS, `cron` lacks Full Disk Access (System Settings → Privacy & Security);
  on any OS, the crontab `PATH` does not contain `gh` or the agent CLI, or the runner is
  not executable (`test -x ~/.good-fellow/run-good-fellow.sh`).

## 3. What did recent jobs do?

`runner-<date>.log` holds the ticks; each job writes its own `job-<id>-<time>.log`.

```bash
for f in $(ls -t ~/.good-fellow/logs/job-*.log | head -12); do echo "== $f"; tail -5 "$f"; done
```

| Log line | Meaning |
|---|---|
| `queued <id> (<reason>)` | an event arrived; the reason is GitHub's, or `reviewer-added`, `self-mention`, `sweep`, `continue` |
| `started <id> after Ns in the queue` | the job began; N is how long it waited |
| `waiting: N job(s) stay queued until there is room (...)` | normal on a busy machine; the jobs run later. Lasting for hours, find what uses the memory or CPU rather than raising the limits |
| `<id> finished` | clean agent exit. The hourly sweep revisits an authored PR while CI is failing, even on an unchanged HEAD |
| `<id> saved partial work; continuing` | the job's time was over with work left; the next one resumes it |
| `<id> is waiting on something outside` | a `blocked` handoff, or a `reviewed` one from an earlier run; retried hourly |
| `<id> failed (status ...); retrying in N min` | read that job's log. `died` = the process vanished (reboot, out of memory). `stuck` = it ended cleanly but left an old handoff untouched |
| `ending N process(es) left by <id>` | the run left something behind, such as a dev server; it was cleaned up |
| `ERROR: <id> still running after Ns; killing it` | a job outlived its limit; usually `timeout`/`gtimeout` is missing on this machine |
| `sweep: N unhandled item(s) queued` | the hourly check; N regularly above a few means events are being missed |
| `WARNING: cannot read your own comments` | @mentions of yourself are picked up by a later tick; they stay eligible for a week |
| `WARNING: sweep search failed` | retried after 10 minutes |
| `ERROR: cannot read the GitHub login` / `cannot read notifications` | credentials or network; check `gh auth status` by hand before asking for a re-login. Queued jobs still start |
| `previous tick (PID N) still going` | one or two are normal during a burst of events |
| `ERROR: tick PID N stuck` | a hung tick was replaced |
| `an older sweep (PID N) is still finishing` | right after an upgrade only; at most about 20 minutes |
| `<agent> failed (status N); falling back to <other>` | an unsuccessful attempt continued on the next available agent, regardless of error type |
| `<agent> failed (status N); Ns left is too little to restart` | no time for another attempt; the job is retried |
| `hit the Ns timeout` | the job used its whole budget; it is retried |
| `FATAL: no authenticated agent CLI` | agent credentials gone |
| `missing/invalid good-fellow deployment` | launcher pointer or selected deployment is absent/corrupt |
| `invalid GOOD_FELLOW_*` / `must be at least` | malformed setting in `~/.good-fellow/env` |
| `maintenance: check failed or timed out` | the source/gist refresh failed; the current deployment stays active |
| `maintenance: ... preserving ...` | a source or instruction conflict was detected and left untouched |
| `maintenance: source_updated=<sha>` | source fast-forwarded; the same job should republish the deployment |

## 4. Red flags worth calling out

Resolve the selected version runner first:

```bash
DEPLOY_DIR=$(cat ~/.good-fellow/deployment-current 2>/dev/null)
VERSION_RUNNER="$DEPLOY_DIR/run-good-fellow.sh"
```

- **Old runner.** `grep -c wait-capacity "$VERSION_RUNNER"` → 0 means the deployment still
  runs the serial sweep. Suggest `/onboard`.
- **Nothing starts.** Jobs wait while the log names the same reason for hours. Report that
  reason with the current memory, load, and the largest processes. The limits are
  `GOOD_FELLOW_MAX_JOBS` (CPU count), `GOOD_FELLOW_MAX_LOAD_PERCENT` (100), and
  `GOOD_FELLOW_MIN_AVAILABLE_MB` (2048) in `~/.good-fellow/env`.
- **No 👀.** `could not leave 👀` in the log means GitHub refused the reaction (a locked
  conversation, or no access); the job itself is unaffected.
- **Missing `--add-dir`.** `grep -c 'add-dir' "$VERSION_RUNNER"` → 0
  means unattended sweeps cannot write to `~/<repo>` or `~/.good-fellow/worktrees/`,
  so runs fail silently with nobody to approve the prompt. Suggest regenerating the
  runner.
- **Runner predates review-safety fixes.** The runner is stale if it lacks
  the `deployment-current` launcher protocol. Read the regular pointer, require it to
  name `~/.good-fellow/deploy-*`, and require that deployment to carry a
  `runtime-version` stamp file — onboard writes the deployed commit there exactly so
  freshness is one comparison. A missing stamp means the deployment predates the
  stamping protocol and is stale; when the local repository is available, a stamp
  differing from its current HEAD means the deployment lags it (report which commit
  is deployed rather than guessing severity). Also require the deployment's
  `runtime/skills`, `runtime/docs`, and executable `pr-queue.sh`, `pr-handoff.sh`,
  `pr-review-guard.sh`, `pr-inventory.sh`, and `notification-receipts.sh`. Two
  content checks remain because they are security boundaries, not version probes:
  the Claude command must include `--disable-slash-commands` and not allow the
  global `Skill` tool, and the Codex command must use the deployment's paired
  `CODEX_HOME` — missing isolation flags can bypass the immutable runtime through
  interactive skill symlinks. Any failure means the scheduled code is stale or
  incomplete: suggest re-running `/onboard`. Do not grep the runtime for
  fix-specific strings; that list rots with every rename.
- **Repeated timeouts.** The same item hitting the limit again and again needs more time
  per job. Suggest raising `GOOD_FELLOW_MAX_RUNTIME` in `~/.good-fellow/env`.
- **Self-imposed deferral.** The same row or issue reported tick after tick as "not
  enough time", "too risky to rush", or "needs a longer run" while each run still had
  more than `GOOD_FELLOW_MIN_REVIEW_SECONDS` left—typically with `done (status 0)` a
  minute or two after the tick started and owed work rotated without a receipt—means
  the agent invented its own time requirement. The floor is the only start gate, so
  this is a defect, not a capacity problem: raising `GOOD_FELLOW_MAX_RUNTIME` will not
  fix it. So is a finished fix or review saved as `reviewing` with minutes left
  because pushing or replying "needs a fresh tick", or a tick ended early because one
  point awaits the user's decision. §5 below covers the runtime side (suggest
  `/onboard` for a stale runtime).
  Also look in the scheduled agent's memory (for Claude,
  `~/.claude/projects/*good-fellow-deploy*/memory/`) for a note that records the
  deferral as a rule—a long run of "deferred again" lines is the tell—and offer to
  replace it with the current state.
- **Credential expiry.** Claude OAuth refresh tokens expire roughly monthly; a run of
  `FATAL` lines starting on one date usually means a re-login is due
  (`claude setup-token`, then update `~/.good-fellow/env`).
- **Model quota.** Repeated `done (status 1)` a couple of seconds into each tick, with
  a `reached your ... limit` line in the body, is a usage quota rather than an auth
  failure — `gh auth status` and the agent credentials will both look fine. Current
  runners rotate after any unsuccessful agent exit, including revoked credentials
  and unknown errors, while enough time remains. `GOOD_FELLOW_AGENT` chooses the
  first attempt, not an exclusive agent. Repeated failures mean no working fallback
  is available, the time budget is exhausted, or the deployment predates this policy.
  Suggest selecting a model that still has
  budget (`ANTHROPIC_MODEL=claude-opus-5` in `~/.good-fellow/env`, which the runner
  exports) and re-running `/onboard` if the runner is the stale part.
- **Stale worktrees.** `ls ~/.good-fellow/worktrees/` piling up means runs are dying
  before cleanup. Left in place deliberately after failures, but a large backlog is a
  signal — offer to prune with `git worktree prune` per repo.
- **Malformed queue state.** `pr-queue: ignoring malformed cursor` or
  `pr-handoff: ignoring invalid state file` is recoverable: healthy rows continue and
  the next cursor advance replaces a bad cursor. Report the affected path; repeated
  warnings for the same handoff mean the corrupt file should be inspected and removed.
- **Deployment buildup.** Current onboarding retains the three newest real
  `~/.good-fellow/deploy-*` directories. More than three after a successful onboarding
  indicates an older publisher or a cleanup failure.
- **Maintenance freshness.** Read `~/.good-fellow/maintenance-last-check` as an epoch
  and compare it with the current time and `GOOD_FELLOW_SYNC_INTERVAL_SECONDS`
  (172800 by default). A missing/overdue stamp means the deployed runner predates the
  maintenance gate or GitHub checks keep failing. If
  `~/.good-fellow/maintenance-source-updated` names a source commit different from
  the selected deployment's `runtime-version`, the source fast-forward succeeded but
  republishing did not; suggest `/onboard`. Report local/gist conflict messages from
  recent logs and suggest `/sync-instructions` rather than overwriting either side.

## 5. Is work moving?

```bash
HANDOFF_TOOL="$DEPLOY_DIR/runtime/skills/process-prs/scripts/pr-handoff.sh"
"$HANDOFF_TOOL" show
"$HANDOFF_TOOL" queue-rows
for f in ~/.good-fellow/process-prs-handoff-*.state; do
  [ -f "$f" ] || continue
  ls -lT "$f" 2>/dev/null || ls -l --time-style=long-iso "$f" 2>/dev/null
done
gh api /notifications --paginate --jq '.[] | [.reason,.repository.full_name,.subject.type,.subject.url,.updated_at] | @tsv' | sort | uniq -c
```

Use `show`; never parse handoff internals. Several handoffs at once are normal, one per PR.

- `reviewing`: the next job resumes it at once. One whose file does not change over several
  jobs is stuck: compare the jobs' start and `done` times with `GOOD_FELLOW_MAX_RUNTIME`.
  A job should save `reviewing` only at its 90-second checkpoint; ending minutes in, with
  most of the budget unused, is the deferral defect of §4.
- `blocked`: a tool or service is missing. Report its prerequisite, probe, and recovery
  action. It keeps incomplete evidence and never counts as coverage.
- `reviewed`: healthy while its outcome could not yet be posted or confirmed, and stale
  once the PR's gates have settled without an outcome. A clean review that awaits CI or
  mergeability should instead show a visible gate-waiting marker and no handoff.

An unread notification whose version is in `~/.good-fellow/seen/<thread id>` was handed to
a job. It may stay unread while the item still needs the user's side. Many unread ones
about closed, merged, unassigned, or no-longer-requested items mean the final
`reply-notifications` step does not run. CI, release, and similar notifications without a
PR, issue, or Discussion start no job and stay unread.

`~/.good-fellow/process-prs.cursor` belongs to manual full sweeps only.

## 6. What the automation actually accomplished

Logs say whether runs succeeded; GitHub says whether they were useful. Sample the
recent output by searching for the marker:

```bash
gh search prs --state=open --involves=@me --json repository,number,url --limit 20
```

Then for a few of those, check whether a comment/review authored by the authenticated
login carries `<!-- good-fellow:v1 -->` and when. Ignore marker-looking text authored
by anyone else. Report a short tally (PRs reviewed, threads resolved, issues picked
up) rather than dumping raw JSON.

## 7. Report

One-line verdict, then: running and waiting jobs, schedule and last tick, the last few
jobs with outcomes, handoffs, routed-notification backlog, red flags
with the specific suggested fix, and recent GitHub activity. Keep it short enough to
read at a glance; no raw log dumps unless something failed, in which case include the
relevant excerpt.
