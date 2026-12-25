# vision-skill

One `boss` skill and one small autonomous loop for OpenSpec projects.

The boss takes an optional short goal (`openspec/goal.md`) and a visible ordered
queue (`openspec/queue.md`), runs one active OpenSpec change at a time through
planning (an explore and a propose turn), apply, a hard test gate, optional
review, commit and archival, and continues until the operator stops it or the
chat session finds nothing more to derive from the goal. Work
happens directly in the project checkout on a `boss/<change>` branch.

`vision` and its planning surface are retired: there is no `vision/SKILL.md`,
`openspec/vision.md`, phase plan, milestone or mission document. The single
`boss` skill describes goal/queue intake, per-change exploration, native Herdr
workers, tests, optional review, archive and stop/recovery.

## Install

```bash
./install.sh
```

The installer needs `bash`, `jq`, `python3` 3.11 or newer (`tomllib`),
`openspec` and `herdr` on `PATH`. It installs, as regular files and never as
symlinks:

- the `boss` skill into `~/.config/opencode/skills/boss/`,
  `~/.claude/skills/boss/` and `~/.agents/skills/boss/` for Codex;
- the runtime from `runtime/bin/` and `runtime/lib/` into `~/.local/bin`:
  `boss`, `boss-lib.sh`, `boss-apply.sh`, `boss-status.sh`, `boss-review.sh`,
  `boss-run.sh`, `boss-doctor.sh`, `boss-model.sh`, `boss-test.sh`,
  `boss-request.sh`, `boss-supervisor.sh`, `boss-chat.sh`, `boss_model.py`,
  `boss_state.py`, `boss_quota.py` and `boss_process.py`;
- the generated OpenCode/Claude command wrappers from `commands/`;
- the OpenCode `boss-*` agent profiles;
- the Herdr integrations for `opencode`, `claude` and `codex`.

A previously installed owned `vision` skill directory is removed; a foreign
directory is reported and left in place. `./install.sh --uninstall` removes the
installed skill, runtime and wrappers; project files and legacy state are kept.
`./install.sh --force-boss-skill` replaces a foreign boss skill directory.

## Project configuration

Each project has one operator-owned, gitignored `boss.toml` at its root. The
runtime resolves the project from `--project <path>`, the current checkout or
the Git root. There is no global `boss.toml`: no global `boss.toml` is created or read,
there is no `[projects]` registry and no fallback to another project's
runners. A missing project config is rejected with a project-config error.

Create the template explicitly, or write your own:

```bash
boss init --project /path/to/project
```

`boss init` never overwrites an existing `boss.toml`. It adds `.boss/` and
`boss.toml` to `.gitignore`, detects the harnesses available on `PATH`
(Codex, Claude Code, OpenCode) and writes a slim configuration that resolves
those roles. Generated runners are unpinned: `boss init` warns and leaves
commented `model`/`effort` fields, because an unpinned runner is reported as
`unverifiable` with `confirmed` null until the operator pins a model. The
project file is never modified during normal runs; `boss doctor` warns when
`boss.toml` is tracked by Git.

The slim schema is:

- `[roles]` — `plan`, `apply` and optional `review` mapping to runner names;
- `[runners.<name>]` — native runner definitions;
- `[models."<id>"]` — minimal model/provider/vendor/billing metadata;
- `[tests]` — `command` and optional `timeout_s` (and `suite_lock`);
- optional `[quota]` — subscription quota thresholds, poll interval and
  optional `[quota.claude]` / `[quota.codex]` overrides;
- optional `[limits]` — resumable round budgets (`max_apply_fix_rounds`,
  default `3`; `max_review_rounds`, default `10`; `escalate_after_rounds`,
  `rounds_per_step`, `context_handover_percent`);
- optional `[levels.simple]` / `[levels.hard]` — a ladder of apply steps
  (`runner` or `runner@effort`) and optional `plan` and `review` runners;
- optional `[questions]` — what happens with unanswered questions and who
  decides technical matters (`unanswered`, `deadline_min`,
  `technical_decisions`);
- optional `[chat]` — heartbeat interval and event notifier (`heartbeat_s`,
  `notify_command`).

`roles.boss` and the `[agent]` table belonged to the removed boss agent. They
are ignored, and `boss doctor` names them with a warning; the chat session that
runs `boss start` is the boss.

Old global-only tables (`[projects]`, `[profiles]`, `[agents]`, `[missions]`,
top-level `default`, `[model_providers]`, and ACP fields such as `start =
"acp"`, `command`, `mode`, `policy`, `isolate`) are rejected.

A runner entry looks like this:

```toml
[roles]
plan = "codex"
apply = "opencode-deepseek"
review = "claude-review" # optional; omit to disable independent review

[runners.opencode-deepseek]
kind = "opencode"
model = "deepseek/deepseek-flash"
effort = "max"
apply = "/openspec-apply-change {change}"

[runners.codex]
kind = "codex"
model = "gpt-6.2-sol"
effort = "high"
profile = "work"
args = [] # explicit sandbox/approval flags win over the default bypass flag
apply = "$openspec-apply-change {change}"

[runners.claude-review]
kind = "claude"
model = "claude-opus-5-5"
effort = "high"
args = ["--permission-mode", "bypassPermissions"]
apply = "/openspec-apply-change {change}"

[models."deepseek/deepseek-flash"]
provider = "deepseek"
vendor = "deepseek"
billing = "metered"

[models."gpt-6.2-sol"]
provider = "openai"
vendor = "openai"
billing = "quota"

[tests]
command = "./tests/run.sh"
timeout_s = 300

[quota]
enabled = true
five_hour_stop_percent = 90
week_stop_percent = 97
poll_s = 60

[quota.claude]
week_stop_percent = 97

[quota.codex]
five_hour_stop_percent = 90

[limits]
max_apply_fix_rounds = 3
max_review_rounds = 10

# Optional, these are the defaults:
# [questions]
# unanswered = "park"             # or "deadline": follow the recommendation
# deadline_min = 60
# technical_decisions = "boss"    # or "operator": ask me about everything
#
# [chat]
# heartbeat_s = 600
# notify_command = "notify-send boss"
```

Runner fields:

| Field | Meaning |
| --- | --- |
| `kind` | Native Herdr harness kind: `codex`, `claude` or `opencode` |
| `model` | Declared model pinned into the harness start arguments |
| `effort` | Declared effort; Codex maps it to `--config model_reasoning_effort=<value>` |
| `profile` | Optional Codex CLI profile, passed as `--profile <value>` |
| `args` | Extra native start arguments |
| `env` | Extra tab environment entries (`K=V` list or table) |
| `apply` | OpenSpec apply command template with `{change}` |
| `agent` | Optional native agent profile name (`--agent`) |
| `variant` | Optional OpenCode model variant suffix |
| `permission_mode`, `settings` | Optional Claude native start fields |
| `commit` | `explorer` (default) or `agent` |

For Codex, `model` maps to `--model <value>`, `effort` to `--config
model_reasoning_effort=<value>` and `profile` to `--profile <value>`. Native
Codex starts default to `--config notice.hide_rate_limit_model_nudge=true` so
Codex's low-credit model-switch nudge cannot intercept a Herdr prompt; an
explicit `notice.hide_rate_limit_model_nudge` setting in runner `args` takes
precedence and is not duplicated, and `~/.codex/config.toml` is never edited.
Codex starts also default to `--dangerously-bypass-approvals-and-sandbox`
unless an explicit sandbox, approval or bypass flag is already present.

OpenSpec command spellings are engine-specific:

| Engine | Explore | Propose | Apply template |
| --- | --- | --- | --- |
| Claude Code | `/openspec-explore` | `/openspec-propose` | `/openspec-apply-change {change}` |
| Codex | `$openspec-explore` | `$openspec-propose` | `$openspec-apply-change {change}` |
| OpenCode | `/openspec-explore` | `/openspec-propose` | `/openspec-apply-change {change}` |

Claude Code and OpenCode use their installed `/openspec-*` skill names; a
legacy `/opsx:` apply template on Claude Code or a legacy `/opsx-`/`/opsx:`
apply template (or an OpenCode template that does not mention
`openspec-apply-change`) is reported by `boss doctor` as a read-only warning.

### Subscription quota monitoring

Claude Code (`kind = "claude"`) and Codex (`kind = "codex"`) runners observe
subscription quota read-only before work starts and after every worker turn.
Codex quota is read from bounded session rollout `rate_limits` records
(`primary` five-hour and `secondary` weekly windows); Claude quota is read from
the existing statusline state file (`~/.claude/state/rate-limits.json`, for
example `five_hour` and `seven_day` windows). Provider files are never written
or modified by the runtime, and OpenCode/DeepSeek runners are not
quota-monitored.

The optional project `[quota]` table accepts:

| Key | Default | Meaning |
| --- | --- | --- |
| `enabled` | `true` | Enable quota gating (`false` lets work proceed) |
| `five_hour_stop_percent` | `90` | Stop threshold for the 5-hour window |
| `week_stop_percent` | `97` | Stop threshold for the weekly window |
| `poll_s` | `60` | Wait-loop re-probe interval in seconds |
| `[quota.claude]` | inherits defaults | Optional `five_hour_stop_percent` / `week_stop_percent` overrides |
| `[quota.codex]` | inherits defaults | Optional `five_hour_stop_percent` / `week_stop_percent` overrides |

Thresholds are integer percentages in `1..100`; `poll_s` is a positive
integer. A provider is blocked when an observable window is at or above its
threshold before its reset time, or when the provider reports a reached limit.
The wait target is the latest reset of all blocking windows. Missing or
malformed quota data, and windows without a reset time whose observation is
stale, are reported as `unknown`: the start is allowed with a visible warning
in `boss status`, the journal and `boss doctor` rather than deadlocking the
project. A stale observation with a future reset time keeps the conservative
observed usage as a lower bound and emits a stale warning while work may
continue. A missing window is `unknown`, never zero, and emits a window-level
unknown warning.

### Round limits and resumable budget windows

Supervised queue runs can use a project-owned allowance for extra budget
windows. Each key defaults to zero. An allowed continuation opens a fresh
window at the base limit for that kind of work. The allowance applies
independently to each change and persists across retries.

```toml
[unattended]
extra_test_fix_windows = 0
extra_review_windows = 0
```

The optional project `[limits]` table sets positive integer round budgets:

| Key | Default | Meaning |
| --- | --- | --- |
| `max_apply_fix_rounds` | `3` | Consecutive failed test-fix attempts per window |
| `max_review_rounds` | `10` | Distinct reviewed commits per review window |
| `escalate_after_rounds` | `3` | Normal review rounds before progress is judged |
| `rounds_per_step` | `2` | Rounds a step runs before the next raise or handover |
| `context_handover_percent` | `85` | Context use (1 to 100) at which a new session takes over, where the harness reports it |

`BOSS_MAX_APPLY_FIX_ROUNDS` and `BOSS_MAX_REVIEW_ROUNDS` override the project
values for one process only. Unknown keys or non-positive values are rejected
with `invalid_limits_config`. `boss config-json`, `boss doctor`, `boss status`
and `boss run --json` expose the configured base limits, effective limits and
current window counters.

The test-fix counter resets after a green gate, a commit, a new change or an
explicit resume from a budget pause. Review rounds count distinct reviewed
commits in the current window, so repeating a review of the same commit does
not consume another round. A budget pause keeps the failure or findings in
state and records an operator request; `boss resume` consumes the decision and
sends the stored fix directly to the apply worker without re-running the gate
or re-reviewing the same commit. A fresh window that reaches its limit again
pauses with a new request id.

### Levels, grading and escalation

An optional `[levels]` table gives each grade a ladder of apply steps. A step is
a runner name, optionally with the effort to start it with:

```toml
[levels.simple]
apply  = ["deepseek@high", "deepseek@max", "claude@high"]
review = "claude"

[levels.hard]
apply  = ["claude@medium", "claude@high", "claude@xhigh"]
review = "claude"
```

Unknown runners, efforts the harness does not support (Claude: `low`, `medium`,
`high`, `xhigh`, `max`) and empty lists fail with `invalid_levels_config`.
Without `[levels]` nothing changes: the runners of `[roles]` are used and a stuck
change is only reported to the chat session. `boss doctor` warns when a step and
the reviewer would be the same model; the warning never stops a run.

After planning, the chat session grades the change: `boss grade <change>
simple|hard --reason <why>`. A queue entry can name the level itself
(`[level=hard]`, `boss queue add <change> --level hard`); the session does not
change that. The loop waits at most `BOSS_GRADE_WAIT_S` (default 90) seconds for
a grade while a chat session is bound, and an ungraded change runs as `hard`.
The grade and the ladder are fixed when apply starts; later edits of `boss.toml`
or of the queue entry do not change a running change. A runner named by the
queue entry or `--runner` keeps the ladder to the steps that use it.

Review rounds 1 to `escalate_after_rounds` (3) run in the same session with the
same effort. Every finding has an id, a kind (`behaviour`, `test`, `spec`,
`cosmetic`; an unknown or missing kind counts as `behaviour`) and, from round 2,
the reviewer says for each earlier finding whether it is fixed or still open.
From round 3 on a round is judged `progressing` or `stuck`: stuck when a finding
returns, stays open after a fix, or the number of non-cosmetic findings did not
fall. `boss escalation overrule --reason <why>` lets the chat session declare
the next stuck judgement progress. A stuck change gets, in this order and with at
least `rounds_per_step` rounds between steps:

1. more effort in the same session (the context is kept). Claude Code and Codex
   are restarted at a turn boundary with the same session id
   (`claude --resume <id> --effort <level>`, `codex resume <id> --config
   model_reasoning_effort=<level>`); the effort is a start argument of that one
   process, `/effort` and `/model` are never used because they can save a new
   default. The runtime reads the command line of the process and sends no
   prompt unless it names the new effort. OpenCode sets the variant of the
   session through its API and confirms it from the session record. A session
   that cannot be continued is replaced by a fresh worker.
2. a new session or another runner with a handover file
   `.boss/handover/<change>-<n>.md` (state, open findings, what was tried). The
   old session is asked to add its own account; the runtime builds the file from
   the recorded facts either way. The same happens when a Codex session reports
   more than `context_handover_percent` of its context window; Claude Code and
   OpenCode do not report the size of their window, so no handover happens for
   that reason there.
3. at the end of the ladder, or at `max_review_rounds` on a project with levels,
   a product question to the operator with the open findings, what was tried
   and a recommendation (continue, accept, stop). `[questions] unanswered` applies:
   `park` parks the change, `deadline` follows the recommendation.

After round 3, a review with only `cosmetic` findings counts as clean; they are
listed in the change summary. The test-fix budget takes the next ladder step
before it pauses. Raises, handovers, the grade and accepted findings appear in
`boss status`, the events (`change-graded`, `escalation-raise`,
`escalation-handover`, `escalation-ask`, `cosmetic-accepted`) and the summary.
A raise applies to one change only: the next change starts on its first step,
and `boss.toml` and the default effort of a harness are never changed.

### Worker turns

Every worker turn ends with exactly one outcome, decided by one classifier
(`runtime/lib/boss_turn.py`) from the harness record (Claude transcript, Codex
rollout, OpenCode session API), Herdr's state, the project files and the
worker's processes: `finished`, `question`, `limit_reached`, `dialog_open`,
`standstill` or `crashed`. Herdr's `idle` is not enough: when the record shows
the turn still running it keeps waiting, and when no record is readable the
outcome is derived from Herdr and project evidence and marked `derived`. The
checks run in this order: crashed, dialog, limit, still running, question,
finished. A usage limit is checked before `finished` because Claude ends the
turn normally when it hits one.

- `finished` starts the next phase. After a finished apply the test gate
  starts directly. After a test-fix turn that changed no code the gate runs
  once more, because the cause may lie outside the change; it also runs after
  every answered question. If the next turn changes nothing either, the red
  result stays valid and the chat session gets a `no_effect` message. Every
  attempt counts against the budget. A stored green result never replaces a
  gate run.
- `question`: a turn that ended without its expected result (plan: the change
  artifacts, apply: all tasks ticked) and without `boss ask` hands its last
  answer to the chat session as a worker question when it contains one.
- `limit_reached`: the change waits like a quota pause until the reset time of
  the limit message (or checks at the quota interval when it names none, shown
  as unknown in status), then the same worker session continues. No gate runs.
- `dialog_open`: a dialog that needs input stops the run within seconds with
  the dialog text and a remedy; the runtime never answers it.
- `crashed`: the pane or agent is gone, or the harness ended the turn with an
  error; the last output is part of the message.
- `standstill`: there is no fixed maximum for a turn. Progress is new session
  activity, file changes in the project, growing test log or CPU time of the
  worker's own child processes (a silent test run counts). After
  `standstill_min` minutes without any of these the chat session gets a
  `standstill` request with the evidence and the answers `wait`, `prompt`
  (prompt the same session again) and `inspect` (stop the turn, stay paused).
  The worker keeps running; progress before a decision closes the request.
  A turn that still progresses after `long_turn_notice_min` minutes causes
  one `long_turn` message; it is not stopped.

Reads of worker, session and Herdr state are retried with growing intervals; a
source that keeps failing for `read_failure_min` stops the run and is named
(`worker_settle_unavailable`). Processes a worker leaves behind after its turn
do not keep the turn open; when they block the next step longer than
`leftover_job_grace_min`, those that descend from the worker's pane (or were
recorded as its children during the turn) and run in the project are ended
(TERM, then KILL) and recorded; others are only reported. While waiting, the
journal records changes of phase, outcome or decision, not every poll; the
current activity is in `boss status` (`turn_progress`).

A Claude Code turn stays open while a background command or subagent it started
still runs, because Claude goes on by itself when it ends. The boss ends no
process here; one that hangs without progress leads to the standstill request.

```toml
[workers]            # minutes, defaults shown
standstill_min = 20
long_turn_notice_min = 120
leftover_job_grace_min = 10
read_failure_min = 5
plan_ahead = true    # plan the next queued change while one is built (boolean)
```

```toml
[parallel]           # optional; all keys optional
max_changes = 2      # can only lower the machine limit changes_per_project
setup = "npm ci"     # prepares a new worktree
worktree_dir = "..." # replaces the default location of the worktrees
```

Unknown keys or invalid values fail with `invalid_parallel_config`.

`BOSS_AGENT_SETTLE_TIMEOUT_MS` is no longer read; `boss doctor` warns when it is
set.

### Operator requests

Every operator-actionable pause creates exactly one durable request in
`.boss/state.json` (`pending_request`) with a stable monotonic id, stop kind,
active change, phase, reason, stop-specific context and tailored choices. The
request is shown in `.boss/journal.md`, `boss status` (text and JSON),
`boss request [--project <path>] [--json]`, `boss run` output JSON and a
readable stderr notice. Covered stop kinds are `tests_failed`,
`review_findings`, `prompt_failed`, `worker_settle_unavailable`,
`worker_settle_timeout`, `standstill`, `dialog_open`, `crashed`, `model_mismatch`, `dirty_workspace`, `snapshot_error`,
`archive_failed`, `artifacts_missing`, `review_unverifiable`, `commit_failed`
(a rejected commit, for example by a hook, with its output),
`plan_failed` (a planning turn without a clear result, with stray files, without
its skill or with an invalid result) and `worker_question`. Quota waits,
operator stops, `no_next_change` and normal phase transitions create no
request.

Budget requests (`tests_failed`, `review_findings`) offer:

- `continue` — reset the window to the configured base limits and dispatch the
  stored fix;
- `continue-extra --extra-rounds <n>` — keep the window counter and add exactly
  `n` extra rounds for this occurrence/window;
- `inspect` — clear the request and remain paused for inspection.

Other actionable requests offer `retry` and `inspect`. Record a decision with
`boss answer <id> <choice> [--extra-rounds <n>]`, with
`--source operator` (the default) or `--source chat-boss --reason <text>` for a
decision of the chat session; it validates and stores the answer atomically without starting a run or changing `boss.toml`, and repeating
the same answer is idempotent. Named errors are `request_not_found`,
`no_pending_request`, `invalid_request_choice`, `invalid_extra_rounds`,
`reason_required`, `operator_decision_required` and `request_already_answered`; rejected and conflicting answers leave state
unchanged.

An explicit `boss resume` consumes the recorded answer (or records the stop's
default: `continue` for a budget pause, `retry` otherwise, source `resume`).
`continue`/`continue-extra` dispatch the stored failure or findings without
re-running the gate or review; `retry` resumes the paused phase; `inspect`
leaves the loop paused with outcome `operator_inspect`. Plain `boss run` with
an open request (answered or unanswered) does no work and returns paused with
outcome `pending_operator_request`, without re-running a gate or review or
changing counters or pending state. A restart keeps the same request id,
choices and answer; a stale id cannot match a newer request.

Per-occurrence extra rounds live only in state (`budget_overrides`) with
`extra_rounds`, `base_limit`, `effective_limit`, `request_id` and `source`; they
never change `[limits]` in `boss.toml` or environment variables and apply
only for the current window. Overrides expire with the window: green test gate,
commit, clean review, archive, new change, fresh `continue`, `inspect` or a
cancelled stop; later windows and changes start from the configured base
limits. Status, journal and `boss run --json` report base, extra and effective
limits with the request id. `boss stop` cancels an open request (moving it to
`last_request` with resolution `stop_cancelled`) while leaving the active
change, branch and stored pending fix inspectable, and suppress request
creation when stop wins a boundary race.

OpenCode workers resolve and persist their OpenCode session id on start, reuse
and after prompt acceptance. Before prompting, the boss waits until the
session is idle and owns no running background job. After prompting, it reads
the session message history with `limit=200`, follows `cursor.next` across
bounded pages (default cap 20, `BOSS_OPENCODE_MESSAGES_MAX_PAGES`), deduplicates
message ids and stops early once the prompt-start/nonce window is covered. A
failed page keeps the evidence unreadable instead of silently truncating it.
The turn settles through delivery evidence only when the prompt was delivered,
an idle marker occurred after delivery, the session is not active and no
session-owned background job is still running. Herdr `idle` and raw busy/idle
timestamps alone are not settlement signals for a real OpenCode runtime. If a
background job outlives the execution, the turn stays open until the job clears
and a later idle marker arrives (if it still blocks after
`[workers] leftover_job_grace_min`, the processes that provably belong to the
worker are ended, see "Worker turns"). When readable history cannot prove delivery,
the terminal-session fallback may settle after two confirmations only when the
session detail reports `outcome: succeeded`, `time.idle` at or after the prompt
start with `idle >= busy`, the session is inactive and running jobs are zero.
The fallback records `delivered_by: "terminal-session"` and `fallback: true` in
`settle_diagnostic` and the journal; busy sessions, running jobs, failed
outcomes, pre-prompt idle markers and unreadable session, active, job or
message evidence stay on the existing fail-closed paths (unreadable pauses with
`worker_settle_unavailable` once the read has failed for `read_failure_min`;
a turn without any progress ends as `standstill`). While
waiting, a bounded live `settle_diagnostic` is persisted and exposed in status
(text and JSON) and the queue status tab, without a journal line per update, with delivered flag,
message count/pages (including `history_capped`), active state, running jobs,
session idle/outcome and elapsed wait; the delivery path clears it on
settlement and the fallback marks it settled. Stub environments without an
OpenCode session API keep the Herdr fallback.

Codex workers require bounded quiet/complete settlement evidence after Herdr
reports `idle`, `done` or `blocked`. The runtime reads the bound Codex session
rollout (last record timestamp/type and turn-completion markers) and project
activity scoped to the active change artifacts and worker changes since the
prompt start. A clear turn-completion record settles immediately; otherwise
the state must stay terminal and quiet for `BOSS_CODEX_SETTLE_QUIET_MS`
(default 15000 ms, polled with `BOSS_CODEX_SETTLE_POLL_MS`). If no session or
project evidence is readable, the runtime keeps the existing Herdr fallback
only while Herdr is terminal, without inventing evidence; a worker still
reported as working keeps waiting; continued activity alone never ends
the turn, and a worker that shows no progress for `standstill_min` is reported
as `standstill`. The observed source, session readability, last
activity, quiet duration and turn-complete flag are recorded in
`settle_diagnostic` and the journal.

After an explore plan worker settles, a bounded artifact guard polls while
worker/session or artifact activity continues, advances to apply as soon as
`artifacts_ready` becomes true, and pauses with `artifacts_missing` only after
the worker is quiet and artifacts remain incomplete. The guard honors project
and session activity for every worker kind; Codex workers wait through the
full bounded stabilization window before pausing because Codex tool calls can
have quiet gaps longer than the quiet window. Non-Codex workers pause once
genuinely quiet for `BOSS_CODEX_SETTLE_QUIET_MS`. Its initial deadline is
`BOSS_ARTIFACT_GUARD_TIMEOUT_MS` (default 180000 ms, polled with
`BOSS_ARTIFACT_GUARD_POLL_MS`); while activity or artifact writes continue the
deadline slides forward by that window with every new session or file activity
and has no cap. A worker that shows no new activity for that window ends the
guard with the `standstill` outcome. The turn
start comes from the
newer of the settle diagnostic and the worker's recorded `started_ms`, so old
diagnostics or unrelated old dirty files do not count as current activity.
Artifact mtimes, worker activity evidence and the guard outcome are recorded
in state (`artifact_guard`), the journal, status output and the
`artifacts_missing` operator request context; complete prewritten changes
still skip planning.

### Planning

The plan worker plans a change in two turns of one session. The explore
turn starts with `/openspec-explore <change>` (`$openspec-explore` for Codex),
tells the worker that nobody replies in the session and that it writes no code
and no artifacts, and ends with questions raised through `boss ask` or with the
sentence "Nothing is open.". A turn without either is asked once more and then
reported to the chat session with the worker's last answer. Files outside
`openspec/changes/<change>/` that the explore turn changed stop the run with
`plan_failed`. The propose turn (`/openspec-propose`, `$openspec-propose`) starts
only after every question has an answer and receives all answers with their
sources. The state (`plan` in `.boss/state.json`) keeps the step, so a restart
between the turns goes on where it stopped.

The runtime reads the harness record to check that each skill really ran. It
records `verified`, `unverifiable` (no readable record; planning continues when
the artifacts are valid, and the journal says so) or `not_run` (the turn is
repeated once with a reminder, then the chat session is told). A mention of the
skill in reasoning or in the prompt is no proof; the invocation must be in the
record: for Claude Code the typed command or a `Skill` tool call, for Codex a
tool call that reads the skill's `SKILL.md`, for OpenCode a `skill` tool call.
Before a planned change becomes ready, `openspec validate` must accept it;
errors go back to the plan session, and after two corrections the chat session
receives them.

While a change is built, tested or reviewed, the next queued change is planned
in a second plan worker (`[workers] plan_ahead = true`, the default; `false`
plans the next change only after the current one is archived). It writes only
inside its own change directory, its questions reach the operator while the
current change continues, and after an archive that touched the capability or a
file the plan names, its plan session checks the plan before it becomes ready.
A failed plan made ahead never stops the run; the change is planned the normal
way when its turn comes.

The operator can write and edit other changes under `openspec/changes/` while
a change runs. Paths under `openspec/changes/<name>/` belong to the change
`<name>`: the commits of the running change take only its own paths and the
archive entry. A complete and valid change in the queue starts with apply;
an incomplete change of the operator is held back, the chat session is asked
once whether the boss should plan it (`boss queue plan <change>`).

### Goal and derived changes

The runtime no longer builds a change name from the goal. With a goal and fewer
than two waiting changes it sends the chat session one `derive_changes` message
per state of goal, specs and queue. The session reads goal, specs, archive and
parked changes, queues small changes without an approval step
(`boss queue add <change> --origin derived --scope "<text>"`), and records
`boss goal reached --reason "<text>"` when nothing useful is left; the runtime
asks again only after the goal, the specs or the queue change. The operator's
own queue entries always run before derived ones.

### The chat session as boss

The chat session in which the operator runs `boss start` is the boss. It needs
no second agent and stays free for conversation while workers run.

- `boss start` binds the calling Herdr pane to the project and starts
  `boss supervise` in its own Herdr tab, or connects to the running one.
- `boss attach` binds a new session, for example after the old one was closed,
  and prints all unhandled messages and open questions.
- Outside Herdr, or in a pane without an agent, both commands work without a
  push target: messages stay readable with `boss inbox`.
- In a worker's pane `boss start`, `boss attach` and `boss inbox` fail with
  `worker_session`, so a worker never takes the place of the boss session.

If the bound session is closed, the current worker step finishes, no further
phase or change starts, and one Herdr notification names the project. The loop
continues after `boss attach`. A project without a bound session, for example
with a plain `boss supervise`, is not held back.

**Inbox.** The runtime writes durable messages to `.boss/inbox.jsonl`:
`worker_question`, `decision_needed`, `standstill`, `change_finished`,
`run_failed`, `queue_empty`, `derive_changes` (a goal and fewer than two waiting
changes) and `plan_incomplete` (an incomplete change of the operator is held
back). `boss inbox` prints the unhandled ones, `boss inbox --all` all,
`boss inbox --wait` returns as soon as one exists, and
`boss inbox --ack <message-id>` marks one as handled. How a message wakes the
session depends on the harness:

| Harness | Delivery |
| --- | --- |
| Claude Code, OpenCode | The session runs `boss inbox --wait` in the background; the finished command wakes it |
| Codex | The runtime queues one combined prompt with `codex queue` when the session is idle |
| Other, or delivery fails | The message stays in the inbox and Herdr shows a notification |

Boss never types into the bound pane, so text the operator is typing stays
untouched.

**Worker questions.** Workers raise questions with `boss ask`, a category,
options and a recommendation, and then end their turn. The answer goes back
into the same worker session; no second worker starts.

| Category | Meaning | `--source chat-boss` allowed |
| --- | --- | --- |
| `technical` | How something is built | Yes, unless `technical_decisions = "operator"` |
| `product` | What users see, scope, priorities | Yes, when goal or specs answer it; same exception |
| `irreversible` | Data loss, publishing, money, secrets | Never |

`boss answer <question-id> <option number or text>` records the answer with
its source. `chat-boss` needs `--reason`. The source is a guard against
mistakes, not a proof of who answered.

`[questions]` sets the project rule:

| Key | Default | Meaning |
| --- | --- | --- |
| `unanswered` | `"park"` | `"park"` lets other work go on; `"deadline"` follows the recommendation after `deadline_min` |
| `deadline_min` | `60` | Minutes until the deadline applies |
| `technical_decisions` | `"boss"` | `"operator"` leaves every decision to the operator |

With `park`, a change that waits for the operator is committed on its
`boss/<change>` branch when other work is ready, and that work starts. After
the answer the parked change continues before other queued work, and the
parking commit is undone so that it does not appear in the final history. The
commit runs all hooks; if a hook rejects it, the change is not parked and the
loop waits for the answer. The session has a short time to answer from goal or
specs before parking (`BOSS_PARK_GRACE_S`, default 120 s).

With `deadline`, an overdue product question is answered with its
recommendation, source `deadline`. Irreversible questions and questions without
a recommendation are never answered this way; their change is parked.

`[chat]` holds `heartbeat_s` (default `600`) and the optional `notify_command`,
see “Events and heartbeats”. Unknown keys or invalid values fail with
`invalid_questions_config` or `invalid_chat_config`.

**Causes and summaries.** A stop names its real cause, for example an open
permission dialog of the harness, with the harness error, the last worker
output and a remedy where one is known. For each finished change the runtime
stores what was implemented, commits, tests, review rounds, open notes and all
decisions with their source. `boss summary <change>` prints it.

### Events and heartbeats

Meaningful loop transitions append one durable JSON object per transition to
`.boss/events.jsonl` with `id`, `at`, `type`, `source`, `change`, `phase`,
`outcome`, `request_id`, `summary` and `data`. Event types include
`change-started`, `exploration-skipped`, `exploration-complete`,
`apply-settled`, `test-gate-passed`, `test-gate-failed`, `review-clean`,
`review-findings`, `change-archived`, `request-created`, `request-answered`,
`question-answered`, `turn-heartbeat`, `model-mismatch`, `quota-wait`,
`quota-resume`, `supervisor-stopped`, `supervisor-failed` and `queue-drained`.
Repeated polling and restarts deduplicate events by transition identity.

`boss status` text and JSON, the Herdr status tab and
`boss events [--tail <n>] [--project <path>] [--json] [--ack]` show the latest
event, a bounded recent feed and the unread count against the
`.boss/events.seen` cursor. `boss events --ack` advances the cursor to the
latest event; status views are read-only. If `[chat] notify_command` is set,
the runtime runs it once per new event with the event JSON on stdin and
`BOSS_EVENT_ID`, `BOSS_EVENT_TYPE`, `BOSS_PROJECT`, `BOSS_EVENT_CHANGE`,
`BOSS_EVENT_PHASE`, `BOSS_EVENT_OUTCOME` and `BOSS_EVENT_REQUEST_ID` in the
environment under a bounded timeout (`BOSS_NOTIFY_TIMEOUT_S`, default 10 s).
The notifier runs inline and can delay that transition by at most the timeout;
a missing, failing or hanging notifier logs one journal warning and is not
retried on polling.

While an active change/worker turn is running, the supervisor/run loop emits at
most one deduplicated `turn-heartbeat` per `[chat] heartbeat_s` slot with
phase, elapsed time, state/journal activity, test-log size and tail, suite-lock
holder and worker/session evidence. Heartbeats stay quiet while idle, paused,
waiting for an operator request or waiting for quota; slots are keyed by
change, phase and slot so a restart does not duplicate them. Heartbeats go to
the feed and the notifier; they create no inbox message and start no agent.

### Supervised queue runs

`boss queue run --project <path>` starts a project supervisor or reports the
existing owner. It returns after startup and continues after the invoking
chat closes. Boss opens a status tab in the project's Herdr workspace without
taking focus. The tab shows the current phase, waiting reason, live test
output and the completed count at `queue_drained`. Run the same command to
reopen a closed status tab. `boss status` and `boss status --json` also show
the current activity and test log while the suite runs.

### Foreground supervisor

`boss supervise --project <path>` is the long-lived foreground entry point
started once in a persistent Herdr tab. It owns a dedicated
`.boss/supervisor.lock` and persistent `.boss/supervisor.json` state, launches
child `boss run`/`boss resume` processes, and stays alive until `boss stop` or
an operator `inspect`. It waits while a pending operator request is unanswered;
when `boss answer` records the decision the supervisor consumes it and
continues automatically without a manual `boss resume`. It also keeps watching
the queue/goal while idle so newly queued work starts without a new trigger,
retries child crashes/nonzero exits with bounded exponential backoff and marks
the supervisor failed after the retry cap. A held project lock is reported as
`waiting_run_lock` with its owner's PID when available. The supervisor checks
the lock without starting children or spending retry attempts. `boss stop`
returns `stopping` when shutdown is in progress. Inspect `boss status` for the
final supervisor state. A completed stop leaves the project paused and its
active change inspectable. Status text/JSON expose the supervisor, PID, child,
waiting request ID, retry count and last error. While a child runs, the
supervisor also emits active-turn heartbeats, delivers inbox messages to the
bound chat session and applies the question deadline. The journal and `.boss/supervisor.log` record supervisor
transitions.

`boss dispatch` is a one-shot manual apply start (`manual: true`,
`supervised: false`); it does not run tests, review, archive or supervise
later phases. Use `boss supervise` (or a foreground one-shot `boss run`) for
autonomous operation. Worker tabs are restarted when the current runner
configuration fingerprint changes, and transient worker-tab start/readiness
timeouts retry with cleanup and backoff before surfacing `prompt_failed`.
The installer installs `boss-supervisor.sh` with the rest of the runtime.

When blocked, `boss run` persists `waiting_quota` in `.boss/state.json`,
creates no branch, tab or worker on a blocked start, keeps an active change's
phase/branch/partial work intact, sleeps in `poll_s` chunks until the reset,
and resumes the same active change/phase or next queued change automatically
without a manual `boss resume`. `boss stop` during the wait ends it at the next
check and leaves the waiting state inspectable; a restarted `boss run` resumes
the persisted wait. `boss status`, `boss run --json`, the journal and
`boss doctor` expose provider, window, used percent, threshold, observed time,
source, `waiting_quota` and `resume_at`.

## Loop inputs and state

Durable operator inputs inside the project:

- `openspec/goal.md` — optional short, stable goal (not a master plan).
- `openspec/queue.md` — visible ordered changes with status, for example
  `- [ ] change-a — pending`. Operator queue items take priority; an entry shows
  its origin and scope in a trailing block, for example
  `- [ ] change-b — pending {derived: what it does; serves the goal's part}`.

Queue entries may carry a trailing runner override block for `plan`, `apply`
and `review`:

```markdown
- [ ] example-change — pending [apply=claude-core]
- [ ] second-change — pending [plan=claude apply=claude-core review=claude]
- [ ] third-change — pending [apply=opencode]
```

Only a trailing bracket block whose tokens are supported `role=runner` pairs is
metadata; ordinary bracketed prose in a description stays untouched. Both list
and table rows are parsed, and `boss queue --json` exposes the overrides as a
`runners` object.

```bash
boss queue add example-change --apply claude-core
boss queue set example-change --status active --review claude
boss queue set example-change --apply none
```

`boss queue set` preserves omitted overrides and unrelated text when updating
status or roles, clears a role with `none`, and renders overrides in canonical
`plan,apply,review` order. Role resolution uses precedence explicit CLI
`--runner` > active change snapshot > queue entry override > `boss.toml`
`[roles]` default. At change start the
runtime validates every override against `[runners]` before creating a branch,
tab or worker and snapshots the validated overrides into
`.boss/state.json` (`change_runners`). Later phases and resumes keep using that
snapshot even if the queue entry is edited or removed; the snapshot is cleared
on archive or when a new change starts. An unknown override fails with
`unknown_runner` naming the runner.

Runtime state, ignored through `.gitignore`:

- `.boss/state.json` — active change, phase, branch, worker, model
  verification, last test result, last review result, quota state/wait
  (`waiting_quota`), last result, operator request state (`pending_request`,
  `last_request`, `request_seq`), per-occurrence budget overrides
  (`budget_overrides`), worker questions and their answers (`questions`),
  parked changes (`parked`) and pending fix/resume dispatch. Crash-recoverable: a
  restart reads it and resumes the same active change at its recorded phase
  instead of starting a duplicate, including a persisted quota wait and an
  open operator request.
- `.boss/journal.md` — human-readable history of starts, tests, reviews,
  archives, stops and resumes.
- `.boss/events.jsonl` — durable deduplicated transition and heartbeat event
  feed; `.boss/events.seen` — unread read-cursor advanced by
  `boss events --ack`.
- `.boss/chat.json` — the bound chat session; `.boss/inbox.jsonl` — its messages
  with delivery and acknowledgement state.
- `.boss/summaries/<change>.json` — facts of each finished change.
- `.boss/run.lock` — project-scoped run lock; a second boss process driving the
  same project fails with `run_locked`.

## Commands

```text
boss init [--project <path>]
boss config-json [--project <path>]
boss start [--project <path>] [--json]
boss attach [--project <path>] [--json]
boss inbox [--all|--wait] [--project <path>] [--json]
boss inbox --ack <message-id>... [--project <path>] [--json]
boss ask "<question>" --category technical|product|irreversible [--option <text>]... [--recommend <option number or text>] [--change <change>] [--project <path>] [--json]
boss summary <change> [--project <path>] [--json]
boss run [--project <path>] [--runner <name>] [--once] [--max-changes <n>] [--json]
boss stop [--project <path>] [--json]
boss resume [--project <path>] [--runner <name>] [--json]
boss status [--project <path>] [--json]
boss events [--tail <n>] [--project <path>] [--json] [--ack]
boss supervise [--project <path>]
boss request [--project <path>] [--json]
boss answer <id> <choice> [--extra-rounds <n>] [--source operator|chat-boss] [--reason <text>] [--project <path>] [--json]
boss queue [list|next|add <change>|set <change>|remove <change>|plan <change>|run] [--project <path>] [--json]
boss queue add <change> [--status pending|done|active] [--plan <runner>] [--apply <runner>] [--review <runner>] [--origin operator|derived] [--scope <text>]
boss queue set <change> [--status pending|done|active] [--plan <runner|none>] [--apply <runner|none>] [--review <runner|none>] [--origin operator|derived] [--scope <text>]
boss goal [show|set <text>|reached --reason <text>] [--project <path>] [--json]
boss journal [--project <path>] [--json] [--tail <n>] [<text>]
boss dispatch <change> [--project <path>] [--runner <name>] [--note <text>] [--no-wait]
boss plan start <scope> [--project <path>] [--runner <name>] [--prompt <text>] [--json]
boss review [start] <change> [--project <path>] [--runner <name>] [--json]
boss test [<change>] [--project <path>] [--json]
boss run-locked [--project <path>] [--json] -- <command...>
boss areas <change> [--path <p>]... [--spec <s>]... [--depends-on <c>]... [--with <other> --reason <text>] [--json] [--project <path>]
boss machine [--json]
boss machine set <workers|changes_per_project|test_runs> <n> [...] [--json]
boss doctor [--project <path>] [--json] [--fix]
boss model list [--project <path>] [--json]
boss model check <runner> [--project <path>] [--json]
boss skills dir [--project <path>] [--json]
boss --version
boss --help
```

`boss run` starts or resumes the autonomous loop for one foreground process.
`boss supervise` wraps it in a long-lived foreground supervisor that keeps
running across pauses, operator answers, idle queue periods and transient
failures. `boss stop` cancels a wait or settles a running test before finishing
the stop, and lets an in-progress commit, archive or merge reach its safe
boundary. The branch, queue and state stay inspectable. `boss resume` (or a new
`boss run`) clears the pause and resumes the same active change.

`boss status --json` exposes `active_change`, `phase`, `branch`, `worker`,
`last_test`, `last_review`, `quota`, `waiting_quota`, `resume_at`,
`effective_runners`, `next_queue_runners`, `next_change`, `queue`, `goal`,
`journal_tail`, `paused`, `pending_request`, `last_request`, `limits`,
`effective_limits`, `budget_overrides`, `last_event`, `last_event_id`,
`recent_events`, `unread_event_count`, `chat`, `open_questions` and `parked`.
`chat` shows the bound session, whether it is reachable and the number of
unhandled messages.
`effective_runners` maps `plan`,
`apply` and `review` to `{runner, source}` with source `cli`, `queue-snapshot`,
`queue` or `default`; `next_queue_runners` shows the next queued change's
overrides. `boss status` text prints the effective runners and their sources,
and the journal records the selected runner and source at each phase start
(including an explicit note when exploration is skipped). The `quota` object
reports provider snapshots, windows, thresholds, observed time, source,
blocked/unknown state, blocking windows, `waiting_quota` and `resume_at`.
`boss run --json` includes the same quota, request and `effective_runners`
fields, including when stopped during a wait (`status: paused`, `outcome:
stopped` with the waiting state preserved) or paused with
`pending_operator_request`.
`boss request` shows the pending request with exact `boss answer`/`boss resume`
commands, and `boss answer` records the operator's choice. `boss events` reads
the transition feed and `boss events --ack` advances the unread cursor.
`boss queue` and `boss journal` provide the queue and journal views.
`boss status` also prints readable text lines such as
`quota codex: ok (5h 41%, week 30%)` and
`quota wait: claude week 100% (threshold 97%) until ...`.

Removed commands from the old multi-transport surface (`mission`, `job`,
`finish`, `park`, `retarget`, `retrigger`, `interrupt`, `reconcile`, `wait`,
`recover`, `claim`, `acp-event`) and from the removed boss agent (`agent`,
`process`, `session`) fail cleanly with `command_removed`.
`boss answer` now records an operator request decision.

## The serial change lifecycle

1. Plan: the plan worker explores the change (turn 1), the open questions are
   answered, and it then proposes the change's proposal, specs, design and tasks
   (turn 2) before apply starts. When the active change already has complete
   and valid proposal, specs, design and tasks artifacts, the runtime skips
   planning and the plan quota check and advances directly to apply;
   incomplete artifacts still require planning. No master plan or milestone
   document is required.
2. Apply: the apply worker runs in the project checkout on `boss/<change>`.
   No worktree is created. Only one change is active; a second dispatch is
   refused with `active_change_exists`.
3. Tests: the runtime owns the acceptance suite and runs the configured
   `[tests] command` once per tested commit in the project checkout under the
   shared suite lock. This runtime gate is the single full acceptance-suite run
   per tested commit. Apply, test-fix and review-fix prompts do not require
   the worker to run the full configured suite; workers may run focused
   diagnostics for the changed area. Project instructions such as `AGENTS.md`
   or task lists that demand the full suite from workers or reviewers do not
   override this runtime gate boundary. The gate is hard: it passes only with
   exit zero, a positive executed test count and no failures. A failed,
   timed-out or zero-test/count-less result goes back to the applying worker
   with the log or failure summary instead of archiving.
4. Commit and optional review: the tested work is committed, and the passing
   gate result is stamped with the new commit SHA as `tested_sha` and
   `tested_at` in `last_test` (and the `active.last_test` mirror) so review
   can verify it belongs to the reviewed commit. If `boss.toml` configures a
   review runner (`roles.review` or `[review] runner`), the committed change
   is reviewed: the review prompt includes the verified gate evidence (result,
   executed test count, configured command, log path and reviewed SHA) and
   scopes the reviewer to the committed diff, specs, tests, gate log, targeted
   diagnostics, mutations and typecheck/lint/build, including assessing
   evidence plausibility, instead of rerunning the full configured suite,
   even if project `AGENTS.md` or task lists demand it.
   When no verified passing evidence matches the reviewed SHA, the prompt
   instructs the reviewer to report that as a finding rather than run the full
   suite. Findings go back to the same applying worker, tests and commit
   repeat, until the review is clean. When no review runner is configured,
   green tests suffice and review is skipped.
5. Archive and continue: the change is archived with `openspec archive`,
   committed, fast-forwarded/merged into the base branch, the `boss/<change>`
   branch is deleted, queue and journal are updated, and the next queued change
   starts without an approval gate (changes derived from the goal are queued by
   the chat session). With no next change
   the loop reports idle and waits.

Review reports live under `reviews/<sha>-independent.json` and
`reviews/<sha>-independent.md`. A review verdict is
`{"verdict":"clean"|"findings","findings":[...],"reviewed_sha":"<sha>"}`.

## Native workers and model verification

Codex CLI, Claude Code and OpenCode all run as native Herdr tabs started with
`--kind codex`, `--kind claude` or `--kind opencode` and the project runner
arguments. Every apply, review and plan start uses the same
native tab path. There is no ACP transport or supervisor.

Model verification happens after the first answer: the runtime reads the
harness session record (Claude transcripts, Codex session JSONL rollout files
and the read-only Codex thread-state database) or the OpenCode session API and
reports `confirmed`, `mismatch` or `unverifiable` with its source. It never
fabricates `confirmed` without a readable session record; a missing or
unparsable record is `unverifiable`. A mismatch is reported and stops the
current turn for operator inspection instead of silently switching models. A
stalled or timed-out Codex prompt also compares the bound session's latest
model setting with the declared runner model: if the model drifted, the loop
pauses with `model_mismatch`, records declared/actual model, the Herdr delivery
error and a bounded pane tail in the operator request and journal, and never
resends the prompt automatically; a matching or unverifiable record keeps the
normal `prompt_failed` path. A quota Codex apply with no readable record
continues and reports its model status as `unverifiable`.

For OpenCode, the runtime verifies the live session model and effort variant
before every prompt (initial apply, test-fix, review-fix, review and plan).
The v2-aware adapter unwraps `{"data": ...}` responses as well as legacy
`.result` and flat shapes, canonicalizes model refs as `providerID/id`, reads
effort from nested `model.variant` with the latest assistant-message fallback
(including explicit `default`), and reports model and effort status
independently; missing records stay `unverifiable`. When a reused session has
drifted — for example after an OpenCode restart resets a `max` session to
`default` — Boss restores the declared ModelRef with
`POST /api/session/<id>/model`, re-reads to confirm, and delivers through the
OpenCode prompt API using top-level `text` with the delivery tag/nonce and a
`msg_`-prefixed request id so the TUI submit cannot revert the model. Pin checks, drift, restores, failures and
`model-switched` message evidence are recorded in `.boss/state.json`,
`.boss/journal.md`, status and operator requests. If a pinned runner cannot
be verified or restored, no prompt is delivered and the loop pauses with
`model_mismatch` naming declared and actual model/effort; unpinned runners
skip pinning and remain `unverifiable`. After every OpenCode turn, model and
effort verification runs before tests, commit or review advance and pauses
with `model_mismatch` on drift.

`boss model list` shows each runner's kind, model, effort, pinning and billing
metadata; `boss model check <runner>` checks one runner without sending a
prompt.

## Doctor and tests

`boss doctor --project <path> --json` checks the project config, warns when
`boss.toml` is tracked by Git, checks the configured test command and options,
checks the harness binaries and Herdr integrations read-only, validates queue
runner override names against `[runners]` read-only (reporting unknown names
before a change starts), checks configured Claude/Codex quota sources for
availability, shape, freshness and unknown/stale/blocked status, reports the
legacy Claude `usage-guard.sh` hook as informational status, and reports the
shared suite lock state. It never writes provider files, `~/.codex/config.toml`,
`openspec/queue.md` or `boss.toml`.

`boss test` runs the configured project test command in the project checkout
under the shared suite lock and reports `result` (`pass`, `fail`, `timeout` or
`zero_tests`), `count`, `failed`, `exit_code` and the log path. A passing
command without a positive executed test count is `zero_tests`, not a pass.
`boss run-locked -- <command>` serialises other heavy commands under the same
lock. The runtime owns acceptance testing; apply and fix prompts leave the
full configured suite to the test gate and allow focused diagnostics only.
The suite lock is on by default and remains operator-owned: `[tests]
suite_lock = false` or `BOSS_SUITE_LOCK=off` disables it, and the runtime
never rewrites that setting.

## Parallel changes (worktrees)

With `changes_per_project` above 1 (see Machine limits) and `[parallel]
max_changes` not lower, the supervisor of the checkout builds several changes at
the same time. Each change runs in its own Git worktree on `boss/<change>`,
outside the checkout (`~/.local/state/openspec-boss/worktrees/<project>-<hash>/<change>`
or `[parallel] worktree_dir`); the checkout stays free for you. With a limit of
1 and no lane nothing of this runs.

Claude Code asks once whether you trust a new project folder. Answer it yourself
in the checkout before the first run (start `claude` there once); the worktrees
of a trusted checkout are trusted too. Without it a Claude worker cannot start
and the boss reports `prompt_failed`.

- **Lane.** A worktree is a *lane*: the unchanged loop with the worktree as its
  project. Its `.boss` is a link to `<checkout>/.boss/changes/<change>/` (state,
  locks, stop file, requests) and its `boss.toml` a link to the file of the
  checkout; both are excluded through `.git/info/exclude`, so they are neither
  committed nor dirty. Queue, goal, journal, events, chat binding, inbox and
  summaries stay in the checkout. A lane works on exactly its change, ends when it is
  archived and never picks other work, derives from the goal, plans ahead or
  talks to the chat session. Request ids contain the change
  (`req-<change>-...`, `q-<change>-...`), so `boss answer <id>` finds the lane.
- **Setup.** `[parallel] setup` runs once in a new worktree (output kept in
  `.boss/changes/<change>/setup.log`). A failure starts no worker and opens a
  `setup_failed` request with the output; after `retry` the setup runs again.
  `openspec/changes/<change>` (and `openspec/specs` when Git ignores them) is
  copied into the worktree when Git does not carry it, and the archived result
  comes back into the checkout after the archive.
- **Merge.** One change per project is merged at a time (the merge slot, also for a
  change built in the checkout). Under the slot, before `openspec archive`:
  1. The base tip is part of the commit that was really tested (not a matter of time):
     archive and commit on the change branch as before, no second gate.
  2. Otherwise the base is merged into the change branch (in the worktree; the base
     itself is never touched). A clean merge is gated on the merged state while the
     slot is still held; green records the tested commit, archives and fast-forwards
     the base. Red releases the slot and the failure goes through the test-fix loop to
     the worker of the change; since code changes, the review runs again. A conflict
     releases the slot and stays open in the worktree, recorded in the state (files,
     base commit); the apply worker of the change resolves it without dropping either
     side and without committing. The runtime then checks that no unmerged entry and
     no conflict marker is left, creates the merge commit and goes to test, review and
     back here. If the worker cannot (it asks, fails or leaves conflicts) a
     `merge_conflict` request names the files, the change waits and other changes go
     on; `retry` gives the worker another turn.
  3. If `openspec archive` fails after the base was merged because the main specs
     changed, that is a conflict in the specs: the worker gets the error and corrects
     the delta spec of the change, then gate and review run again.
  4. If the base moves again meanwhile, step 2 simply repeats. `openspec/queue.md` is
     never part of a lane's branch.

  The change branch is archived and committed first and the base is then only
  fast-forwarded: `git merge --ff-only` in the checkout when the base is checked out
  there (Git refuses when that would overwrite files you edited; the request says so),
  else the ref moves with its expected old value. A kill at any point (during the merge,
  with a conflict open, during the gate, after the archive, after its commit, after the
  fast-forward) leaves no half-finished state on the base and the lane continues on
  restart: an open merge without a recorded conflict is aborted and redone, an already
  archived change is recognised, and the work of the worker is kept. Ignored main specs
  (`openspec/specs`) are refreshed from the checkout under the slot before the archive
  and copied back, so a second lane never reverts the spec changes of the first. If the
  slot cannot be taken the lane does not merge and says why. `BOSS_TEST_CRASH_AT=<point>`
  is a test-only hook (off by default). An old pending `base_moved` request stays readable.
- **Removal.** After the merge the worktree and branch go. A worktree with
  uncommitted files or commits the base lacks is never removed; it stays, the chat
  session is told, and `boss doctor` lists leftover worktrees. The copy of an ignored
  `openspec/changes/<change>` in the checkout is deleted after the merge only if you did
  not edit it since the worktree was created; otherwise it stays and the chat session is told.
- **Choosing and areas.** A lane is created up to the limit and *plans* in its worktree
  (this writes only planning files); incomplete plans of the operator are held back, and
  a change whose known areas overlap a running change waits before its lane exists. The
  propose prompt of a lane asks for a small file `.boss/areas.json`:
  `{"paths":["dir/or/file"],"specs":["name"],"depends_on":["change"]}`. The runtime
  validates it and stores it as `.boss/areas/<change>.json`, always adding the specs found
  under `openspec/changes/<change>/specs/`. Paths are normalised (a glob counts by its fixed
  directory part), compared by directory prefix (`src/a` does not overlap `src/ab`), and
  `..` and absolute paths are refused. Missing, invalid or empty paths mean unknown, and
  unknown counts as overlapping. A change whose plan the operator finished has no areas
  unless you set them with `boss areas <change> --path <p> --spec <s> --depends-on <c>`.
  Before `apply` starts the change is checked against all running changes in apply or later
  (also one built in the checkout) and claims its place in the same step under a lock of the
  project, so two lanes never start past each other. The queue order holds: an earlier waiting
  change blocks later ones that overlap with it. A change that may not start has the state
  `waiting_area` with its reason, holds no worker slot, shows in `boss status`, is no
  standstill, ends on `boss stop` and goes on by itself when the other is archived; a lane
  that waits no longer counts against the limit, but at most `limit` such planned lanes exist.
  After a wait the base is merged into the lane before apply starts. `depends_on` waits until
  that change is archived; an unknown or cyclic dependency opens an `area_dependency` request.
  `boss areas <change> --with <other> --reason <text>` records your decision to run two
  overlapping changes together (with time and reason, in the journal); it lifts only the
  overlap with that change. `boss areas <change> [--json]` shows what is known.
- **Operating.** `boss status` lists the active changes (`active_changes`, `lanes`
  in JSON); `boss stop` stops all, `boss stop --change <c>` one (held until
  `boss run`, `boss resume` or a new `boss start`); `boss request`, `boss resume`
  accept `--change <c>`. Only your own `boss run`, `boss resume` or a new
  `boss start` releases held lanes, not the runs that the supervisor starts itself. Herdr
  tabs carry the change name and open in the worktree.
- **Closed chat session.** The current step of every lane finishes and nothing new
  starts until `boss attach`; lanes read this from the supervisor of the checkout (a
  dead supervisor does not count as a closed session).
- **Failures.** A lane supervisor that ended `failed` or `stopped` (not held) is not
  started again by the running supervisor; the chat session is told once. A new
  supervisor (`boss start` after it ended) tries it again. A worktree that cannot be
  created is retried with a growing delay (2 s up to 5 min). A lane that waits for any
  answer longer than the parking time no longer counts against the number of changes.
  Lanes are not used in a queue run (`boss queue run`).

## Machine limits and slots

All projects on one machine share three limits, so that a small machine stays
usable while a large one is used better:

| Limit | Meaning | Default | MacBook (suggested) |
| --- | --- | --- | --- |
| `workers` | worker turns running at the same time, all projects together | 2 | 4 |
| `changes_per_project` | active changes of one project | 1 | 2 |
| `test_runs` | full test runs at the same time | 1 | 1 |

The defaults apply without any file. They are estimates for a 4 core machine;
the suggested MacBook values need a trial in practice and are not applied
automatically. The limits live in the operator-owned file
`~/.config/openspec-boss/machine.toml` (`XDG_CONFIG_HOME` is honoured):

```toml
workers = 4
changes_per_project = 2
test_runs = 1
```

Every key is optional and a positive integer. The file may hold nothing else:
runners, roles and models belong in the project `boss.toml` and make the machine
file invalid. An invalid file (zero, text, an unknown key, a TOML error) never
stops a run: the default limits apply, and `boss doctor` and `boss status` name
the error. `boss machine` shows the limits, where they come from and the usage;
`boss machine set workers 3` (also `workers=3`) is the only command that writes
the file, keeps the operator's other lines and refuses to touch an invalid file.
A new limit applies at once to the next start. Lowering it never stops running
work: with `workers = 1` while three workers run, all three finish their turn
and no new one starts until fewer than one is running. In the chat, the boss
session runs `boss machine set` when the operator asks for more or fewer
parallel changes. `changes_per_project` is read by the loop that runs several
changes per project; with the default of one, nothing else changes.

A worker holds a worker slot during one turn only, never while it waits for an
answer to a question. A wait for a slot ends when the operator stops the run;
no prompt is sent and a resume repeats the step. `boss plan start` and
`boss dispatch --no-wait` leave the worker running after the command ends, so
they take no slot and their turns are not counted against `workers`. Planning ahead needs a slot of its own and never waits
for one: it also leaves one slot free for the running change, so without a free
slot planning happens later, when the change is its turn. A test run needs a test
slot; the runtime never holds a worker slot while it waits for a test slot.
Waits are served in order across projects, show in `boss status` (activity
`waiting_slot`, or the existing `waiting_suite_lock` for test runs, with the
project it waits for) and are not a standstill. The operating system frees a slot
when its owner dies. Slots live under `~/.local/state/openspec-boss/slots/`; the
first test slot is the old `locks/suite.lock` file, so a runtime that still
uses that lock excludes new test runs while the limit is one. Update all
runtimes on a machine together before raising `test_runs`.

## Evidence and reporting

The boss skill carries the evidence and reporting rules inline: a real test
count is required before accepting an apply, a zero-test or count-less success
is not a pass, a changed surface needs every test that opens it, a claim of no
change needs a control that can detect a change, and undocumented destructive
options need a scope check or disposable trial. Reports separate measured
proof from inference, correct earlier wrong statements with their
consequences, name the configured review model and its findings when review
runs, and never ask the operator to touch a resource while an operation is
reading or writing it.

## Migration notes

### Claude `usage-guard.sh`

The old global Claude hook `~/.claude/hooks/usage-guard.sh` is not read or
rewritten by the boss runtime, and `boss doctor` reports it only as
informational legacy status. Once the boss `[quota]` guard is active for a
project, the operator retires or narrows the legacy hook so the two guards do
not duplicate or conflict. Do not rewrite it from the runtime; the runtime
never changes it automatically.

## Maintenance

- `./scripts/gen-commands.sh --check` checks the generated wrappers.
- `./scripts/runtime-manifest.sh --verify` checks `runtime/MANIFEST.sha256`;
  regenerate it with `./scripts/runtime-manifest.sh --write` after intentional
  runtime changes.
- `./tests/run.sh` runs the regression suite in temporary projects with stub
  `herdr`, `openspec` and harness commands. Cases run in parallel with two
  workers by default on multi-CPU hosts; `--jobs N` or `BOSS_TEST_JOBS=N`
  overrides the worker count (`--jobs` wins). `--list` prints the available
  case names, and `--only <case>...` runs focused cases, for example
  `./tests/run.sh --only config-status --jobs 1`. Use `--jobs 1` as the
  deterministic fallback when reproducing timing-sensitive failures.
