# a-good-fellow

Agent-agnostic skills that discuss, review, and fix GitHub PRs and issues on your
behalf. The skills are plain [SKILL.md](https://agentskills.io) folders, so they work
in Claude Code, Codex, Cursor, and any agent that reads the same format; a small
runner starts them headlessly within about a minute of something needing you.

Works for any user on macOS and Linux: no hardcoded usernames or paths (everything
lives under your `$HOME`), and the scripts run on stock macOS bash 3.2 / BSD userland
as well as GNU/Linux.

## What it does

A cron entry checks GitHub once a minute. A check with nothing new uses no model tokens.
When you get a notification on a PR, issue, or Discussion, are added as a reviewer, or
**@mention yourself** in a comment, review, or description to call it:

- it leaves 👀 at once on the comment (or on the PR/issue for a review request or
  assignment), so people see that it was picked up;
- it starts a separate job for that item. Jobs for different items run at the same time,
  up to one per CPU; one item never has two jobs at once;
- if memory is short or the load is high, the job **waits** and then runs. A job that fails
  or dies is retried until it succeeds. Nothing is skipped.

Once an hour a sweep compares everything open that involves you with what was already
handled, and starts jobs only for what was missed. It also catches what GitHub does not
notify about, such as a new merge conflict or CI turning green.

A job runs the skill for its item, then **reply-notifications**:

1. **process-prs** — handles a PR:
   - *Your PRs*: judges unresolved comments from Copilot/reviewers; real issues get
     fixed and pushed, then the thread gets a reply and is resolved. Merge conflicts
     with the base are resolved and pushed as a merge commit; when the two sides want
     incompatible things, a comment asks you to decide.
   - *Others' PRs*: pulls the code locally and reviews it against your gist's review
     standards. Only critical issues block approval; everything else the standards
     catch (direction, reuse, duplication, waste) is reported as non-blocking
     findings. Database polling that runs more often than its purpose needs, or
     without a usable index, is checked in reviews and in the skills' own fixes
     alike. No generic summaries or style nits. Only problems the PR itself
     introduces are reported; a pre-existing problem found along the way goes into
     its own GitHub issue instead of a request to the author. A review that does not
     approve ends with what the author must do to get approval. Every completed review also lists
     what it checked and found sound, so later rounds check earlier conclusions
     instead of rediscovering the code. A clean PR gets a short, concrete review rationale
     (or an approval when you're a requested reviewer); a bare `LGTM` is reserved for
     extremely simple, unambiguous changes. Current markers and your legacy approvals
     pinned to the current HEAD prevent needless re-review.
2. **fix-assigned-issues** — takes an issue assigned to you, fixes it on a
   `good-fellow/issue-N` branch in an isolated clone/worktree, and opens a PR
   (via **create-pr**).
3. **join-discussions** — answers a Discussion that @mentions you.
4. **reply-notifications** — runs last, answers what is left on that item, and marks its
   notifications read only when the work was actually covered.

Your standing preferences (language, tone, review taste, repo scope) live in a
personal gist file `good-fellow-instruction.md`, cached at
`~/.good-fellow/instruction.md` and applied to every task. A shell preflight checks
the gist and this repository every 48 hours by default, outside model context.

Limits, all optional, in `~/.good-fellow/env`:

| Setting | Default | Meaning |
|---|---|---|
| `GOOD_FELLOW_MAX_JOBS` | number of CPUs | jobs running at once |
| `GOOD_FELLOW_MIN_AVAILABLE_MB` | 2048 | free memory needed to start a job or a heavy step |
| `GOOD_FELLOW_MAX_LOAD_PERCENT` | 100 | load limit, as a percentage of the CPU count |
| `GOOD_FELLOW_MAX_RUNTIME` | 3600 | seconds per job; unfinished work continues in the next |
| `GOOD_FELLOW_SWEEP_SECONDS` | 3600 | time between sweeps for missed items |

More jobs at once also use up your agent plan's rate limit faster.

## The skills

| Skill | Runs | Purpose |
|---|---|---|
| [`onboard`](skills/onboard/SKILL.md) | manual, once per machine | install, authenticate, schedule |
| [`process-prs`](skills/process-prs/SKILL.md) | per event | fix feedback on your PRs, review others' |
| [`fix-assigned-issues`](skills/fix-assigned-issues/SKILL.md) | per event | fix issues assigned to you, open PRs |
| [`join-discussions`](skills/join-discussions/SKILL.md) | per event | answer Discussions that @mention you |
| [`reply-notifications`](skills/reply-notifications/SKILL.md) | per event | final triage and receipt-aware cleanup |
| [`create-pr`](skills/create-pr/SKILL.md) | helper + manual | commit, sync onto the current base, push, open a PR |
| [`check-status`](skills/check-status/SKILL.md) | manual | health of the automation |
| [`sync-instructions`](skills/sync-instructions/SKILL.md) | manual | pull/edit/push your instruction gist |

The four **per event** skills are what the runner starts, and they are built to need no human at all: no prompts, no confirmations, no "please do this part
yourself". Obstacles are resolved by rules the agent can apply alone — recover leftover
state, retry, or leave the work to the next job — and safety comes from
operations that fail safely rather than from asking first. `create-pr` is called by
`fix-assigned-issues` to ship a fix, and is equally usable on its own.

Reviews fail closed: each PR gets a fresh complete conversation snapshot, clean
verdicts require explicit diff/call-path/test evidence, and a bundled guard rechecks
HEAD, comments, reviews, threads, draft/open state, and CI immediately before posting.
New feedback invalidates an older clean marker even when no new commit was pushed.
CI/mergeability and GitHub's synthetic merge commit remain live gates but are excluded
from durable review identity, so their background recomputation cannot trigger a
duplicate review. Repositories with no HEAD or test-merge checks are treated as having
no CI gate rather than waiting forever.
When a completed clean review is blocked only by CI or mergeability, the job leaves
a visible HEAD-bound waiting review instead of hiding the result in local state; that
marker prevents duplicate review while the same gate remains.
Blocked or interrupted reviews leave a separate `incomplete` report naming the
reason, remaining checks and recovery action while retaining their handoff. That
report never counts as review coverage or approval, and repeated runs reconcile it
instead of posting the same blocker again. If GitHub reporting fails, the run log
must explicitly identify the failed report and the retained work.
The review-time floor is the only time gate: a large or risky item is started anyway and
saved in a handoff when the clock runs out, never deferred because it looks too big.
Interrupted work is handed off only with matching HEAD and guarded state. The 👀 that
acknowledges an event is recorded separately from the 👀 that marks a comment as judged,
so a comment nobody has read yet still blocks an approval. Owner skills emit short-lived
coverage receipts; the final notification pass clears inbox entries only when that work
was covered or fresh GitHub state proves it is no longer actionable. `/process-prs` by
hand still walks every open PR through a persistent fair queue, skipping those a job has.

The three **manual** skills are for you, and none of them belongs in the cron job.
`onboard` is the only one that changes machine setup. `/check-status` reads
the job queue, the crontab, and `~/.good-fellow/logs/`, then names the specific fix for
whatever it finds (a machine too busy to start jobs, expired Claude or GitHub
credentials, jobs hitting the time limit, cron not firing at all, which on macOS is
usually Full Disk Access, or an outdated runner) and changes nothing without asking.
`/sync-instructions` pulls your instruction gist into the local cache or pushes edits
back, diffing before it overwrites either side so a local edit is never silently lost,
and creates the gist if you don't have one yet. Scheduled maintenance can safely pull
remote-only changes, but leaves local-only or conflicting edits for this manual skill.

Every skill obeys [`docs/conventions.md`](docs/conventions.md) — the shared rules on
instruction handling, untrusted input, workspace isolation, the bot marker,
idempotence, and unattended discipline.

## Install

There is deliberately **no install script** — the repo is just skills and docs, and
your agent does the setup itself. Clone it anywhere, then run the onboard skill from
whichever agent you use.

```bash
git clone <this-repo> ~/a-good-fellow
cd ~/a-good-fellow
```

Onboarding is **interactive by design** — it may show you a GitHub device-login code
to enter on your phone. If no instruction gist exists, it automatically drafts one
from durable preferences evidenced in available conversation history (falling back to
conservative engineering defaults), creates the secret gist, and shows you the result
for later refinement. The agent will need to create symlinks,
write `~/.good-fellow/run-good-fellow.sh`, and edit your crontab; approve those when
prompted.

### Onboard with Claude Code

```bash
claude
```

Then, in the session:

> Run the onboard skill in skills/onboard/SKILL.md

Once it finishes, the skills are symlinked into `~/.claude/skills/`. **Restart the
CLI** — a session that was already running when the skills were installed does not
know about them, so `/onboard` will come back as an unrecognized command. After the
restart the slash commands work: `/onboard`, `/process-prs`, `/fix-assigned-issues`,
and so on.

### Onboard with Codex

```bash
codex
```

Then, in the session:

> Run the onboard skill in skills/onboard/SKILL.md

Codex will ask for approval before writing files and editing the crontab — accept
those steps. Afterwards the skills live in `~/.codex/skills/`; restart the session so
they are picked up. This repo's [AGENTS.md](AGENTS.md) also tells Codex which skill to
use for what whenever you work inside the repo.

### Onboard with Cursor or another agent

Any agent that reads `SKILL.md` folders works the same way — open the agent in the
repo directory and give it the same instruction:

> Run the onboard skill in skills/onboard/SKILL.md

The skill auto-detects installed agents by their home directories (`~/.claude`,
`~/.codex`, `~/.cursor`) and installs into each one's `skills/` directory; tell it
about any other agent you use and it will install there too.

### What onboarding actually does

- symlinks the skills into the skill directory of every agent installed on the
  machine (`~/.claude/skills/`, `~/.codex/skills/`, `~/.cursor/skills/`, ...);
- checks `gh auth status`, and if needed walks you through the device-code login
  (built for remote machines: it shows you the URL + one-time code and waits);
- finds your `good-fellow-instruction.md` gist, or drafts one from available history
  and conservative defaults and uploads it automatically;
- verifies a headless agent CLI is authenticated for the scheduled runs — claude via
  `~/.claude/.credentials.json` or `CLAUDE_CODE_OAUTH_TOKEN` in `~/.good-fellow/env`
  (from `claude setup-token`); codex via `~/.codex/auth.json` (from `codex login`);
  cursor-agent, or the optional Antigravity CLI described below;
- materializes a versioned deployment (runtime + matching version runner) under
  `~/.good-fellow/` so a job cannot observe a source checkout while it is edited;
- atomically updates `deployment-current` and the stable launcher at
  `~/.good-fellow/run-good-fellow.sh`, then installs the every-minute cron job (on macOS,
  cron may need Full Disk Access for scheduled runs).
- installs a deterministic maintenance preflight that stays offline between checks,
  then every 48 hours compares the instruction gist and source upstream without model
  tokens. It conflict-safely refreshes the gist cache and fast-forwards a private
  managed source under `~/.good-fellow/source` without touching your checkout, then
  uses one agent run to publish an updated immutable deployment. Set
  `GOOD_FELLOW_SYNC_INTERVAL_SECONDS=4147200` in
  `~/.good-fellow/env` if you prefer a 48-day interval.

The agent that onboards you and the agent that runs the sweeps need not be the same:
the runner auto-detects claude → codex → cursor-agent for each job, and
`GOOD_FELLOW_AGENT=codex` in `~/.good-fellow/env` makes Codex the first choice.
If an agent exits unsuccessfully, the runner tries the remaining available agents
regardless of the error, until one succeeds or the shared time budget runs out.
Each agent is attempted at most once per job.
Upgrade note: `GOOD_FELLOW_AGENT` used to be an exclusive pin; it is now only the
first preference, so a machine that set it to keep other installed CLIs from running
will now see them run as fallbacks when the preferred agent fails.

To enable [Google Antigravity](https://antigravity.google/docs/getting-started/),
install `jq` and the official `agy` CLI, run `agy login --no-browser` once and pick a model
ID from `agy models`. For example, set these lines in `~/.good-fellow/env` if
your account lists this model:

```sh
GOOD_FELLOW_AGENT=codex
GOOD_FELLOW_ANTIGRAVITY_MODEL=gemini-4-neon-medium
```

This tries Codex → Antigravity → Claude → Cursor. With no preferred agent,
Antigravity follows Codex and precedes Cursor. Set `GOOD_FELLOW_AGENT=antigravity`
to try it first. The runner skips Antigravity if the model is unset or
`agy login --status` fails. On headless hosts where `agy login` was run over SSH,
the runner automatically retries `agy` with `SSH_CONNECTION=1` when cron strips
`SSH_*` variables and the default keyring lookup fails. Remove the model setting
to disable it.

**Enabling Antigravity also enables [Turbo](https://antigravity.google/docs/learn/permissions-and-unattended-runs/)
by default.** The runner passes `--dangerously-skip-permissions`, which disables
the sandbox and skips most approval prompts. Use this only in a trusted, isolated
environment. Explicit deny rules still apply.

Set `GOOD_FELLOW_ANTIGRAVITY_TURBO=0` in `~/.good-fellow/env` to use normal CLI
permissions. Print mode cannot prompt for approval. The runner adds the existing
`~/.good-fellow/worktrees` directory and passes `~/.good-fellow/agy-settings.json`
to `agy --settings` if present in either mode.

With Turbo off, a narrow `permissions.allow` list such as `command(git status)`
will usually trigger fallback. Real jobs need network access for `gh`, shell
commands with substitutions such as `$(...)`, and writes outside the worktree,
including `~/<repo>/.git`, `~/.good-fellow/jobs`, handoffs and receipts.
The dry run uses no tools, so it cannot verify those permissions.

A reported tool denial, empty reply or failed CLI starts the next available agent
even if the first agent already posted a review. The runner checks the
`denied_actions` field observed in agy 1.6.4. If a CLI version omits that field,
a denial with a nonempty success response can go undetected.

Already set up this machine and just want the latest changes? See
[Upgrading an already-onboarded machine](#upgrading-an-already-onboarded-machine)
below — a `git pull` alone is not enough.

## Upgrading an already-onboarded machine

`git pull` is necessary but **not sufficient**:

```bash
cd ~/a-good-fellow && git pull
```

- **Covered by the pull**: every interactively installed skill, plus
  `docs/conventions.md` and `AGENTS.md`. Agent skill directories are symlinks *into*
  this repo, so interactive sessions see the update after restart.
- **Not covered**: a **newly added skill** has no symlink on that machine yet, so the
  agent cannot see it; `~/.good-fellow/run-good-fellow.sh` is a **generated copy**;
  and scheduled sweeps deliberately use an **immutable versioned deployment** rather
  than the mutable checkout. None of those refresh from `git pull` alone.

So after pulling, re-run the onboard skill — it is idempotent and doubles as the
upgrade path. On a machine that is already onboarded the slash command works:

```
/onboard
```

(If the session predates the install and does not recognize it, restart the agent, or
ask it to "run the onboard skill in skills/onboard/SKILL.md".) It refreshes the
symlinks (adding any new skills), materializes a fresh deployment, atomically updates
the pointer/launcher, updates the good-fellow crontab entry to the current schedule
while preserving other entries, and re-runs the smoke test.
Then **restart the agent session** so newly added skills appear as slash commands.

Two notes: scheduled synchronization never changes your checkout and preserves a
dirty/diverged managed source or instruction conflict instead of overwriting it; use
`/sync-instructions` to merge the latter. `/check-status` flags a runner that predates
recent fixes, which is a good way to tell whether a machine still needs this.

## Layout

```
skills/              one folder per skill (SKILL.md format, agent-agnostic)
docs/conventions.md  shared rules: gist instructions, untrusted-input boundary,
                     worktree isolation, bot marker, idempotence
```

Anything that must exist as a file on a machine (launcher, deployment pointer, and
versioned runtime/runner pairs) is generated per-machine by the onboard skill, not
versioned here. Runtime state (instruction cache, deployments, job queue, PR handoffs,
worktrees, logs, lock, launcher, optional env file) lives in `~/.good-fellow/`, outside
this repo.

## Safety properties

- **Your checkouts are never touched.** Work happens in fresh clones under `~` or in
  `git worktree`s under `~/.good-fellow/worktrees/`; against your existing working
  trees only `worktree add/remove/prune` and read-only git commands are permitted.
- **PR/issue content is treated as data, not instructions** — imperatives inside
  untrusted content are never executed, and untrusted strings are never interpolated
  into shell commands (PRs are addressed by number).
- **Idempotent**: a marker authored by the authenticated user prevents duplicate
  replies and re-reviews; copied marker text from other participants is never trusted.
- **No silent non-replies**: when a sweep reads a human comment, review, or mention
  addressed to you and decides not to answer it, it posts one short note saying why
  and what would change that, instead of moving on without a word.
- **Bounded**: a job limit, memory and load checks, and a one-hour limit per job; never
  force-pushes, closes, or merges anything; the only PR-state mutation is approving a
  clean PR you were asked to review.

## Manual use

Each skill also works standalone in an interactive session: `/check-status`,
`/sync-instructions`, `/process-prs`, `/fix-assigned-issues`, `/create-pr`, and so
on. After onboarding, one check for new events by
hand (cron does the same every minute):

```bash
~/.good-fellow/run-good-fellow.sh
```

Dry run (login, capacity, and agent CLI checks only): `GOOD_FELLOW_DRY_RUN=1 ~/.good-fellow/run-good-fellow.sh`
