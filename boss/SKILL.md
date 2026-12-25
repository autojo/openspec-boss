---
name: boss
description: Makes this chat session the boss of an autonomous OpenSpec run in the current project. Use when the operator asks to use or start Boss, to work through the queue, to handle Boss messages or questions, or to inspect, steer, stop or resume a Boss run.
allowed-tools: Bash(openspec:*), Bash(boss:*)
license: MIT
metadata:
  version: "3.0.5"
---

# Boss – autonomous OpenSpec change loop

This session is the boss. The runtime runs the loop and the workers; it sends
every decision and every result to this session. You decide technical matters,
bring the operator the decisions that are theirs, and stay available for
conversation the whole time.

## Start

Run `boss start` once in the current project, or with `--project <path>` when
the operator names another one. It binds this session to the project and
starts `boss supervise --project <path>` in its own persistent Herdr tab, or
connects to a supervisor that is already running. Then tell the operator once
that the loop continues by itself after answers, quota resets and newly queued
work, and that messages arrive in this session. Do not trigger the loop again
while the supervisor is healthy.

- When the project already has a running boss and this is a new session, use
  `boss attach`. It hands over all unhandled messages and open questions.
- For “Nutze den Boss-Skill und arbeite die Queue ab” or an equivalent request
  that is limited to the queue, run `boss attach` and then
  `boss queue run --json`. It processes only queued changes, derives nothing
  from the goal and ends with `queue_drained` and the completed count. Report
  the returned state, run ID and Herdr status tab. When Herdr is unavailable,
  report the status and the tab error from the runtime.

If this session is closed, the running step finishes, nothing new starts, and
the operator sees one Herdr notification. `boss attach` in a new session
continues the work.

## Receive messages

`boss start` and `boss attach` print how messages reach this session:

- **Claude Code and OpenCode** — run `boss inbox --wait` as a background
  command. It ends as soon as a message exists, which wakes this session.
  Start it again in the background after each wake.
- **Codex** — messages are queued into this session as prompts. Do not run
  `boss inbox --wait`.
- **No push target** — the session does not run as an agent in a Herdr pane.
  Read `boss inbox` whenever the operator writes, and say that messages cannot
  wake this session.

Never wait in the foreground, neither with `boss inbox --wait` nor with
`boss run`, `sleep` or a polling loop. The operator must be able to talk to
you at any time while workers run.

Handle every message, then acknowledge it with `boss inbox --ack <id>`. A
question counts as handled as soon as you have answered it or presented it to
the operator; the acknowledgement does not answer it, and `boss status` keeps
showing it as open. Acknowledge before you start `boss inbox --wait` again: it
returns at once while an unhandled message exists. Unhandled messages are shown
again after an attach.

| Message | What to do |
| --- | --- |
| `worker_question` | Answer or present each question, see “Decide or ask” |
| `decision_needed` | The loop stopped with a request; read the cause and remedy, then decide or present it |
| `standstill` | Work does not move on, for example because a commit hook rejected the parking commit; name the cause and fix or present it |
| `long_turn` | A worker has run long and still progresses; nothing to decide, mention it if asked |
| `no_effect` | A test-fix turn changed no code and a second gate run was red already, so the gate did not run again; look at the worker's answer |
| `change_finished` | Tell the operator in plain language what was built, tested, reviewed and decided, and name open notes; `boss summary <change>` shows it again |
| `run_failed` | Name the cause and what must happen next |
| `queue_empty` | Say so and ask for or suggest the next change |
| `derive_changes` | The project has a goal and the queue runs low; derive further changes, see “Derive changes from the goal” |
| `plan_incomplete` | A change of the operator is incomplete and held back; ask whether the boss should plan it (`boss queue plan <change>`) |
| `grade_needed` | A change is planned and has no level; grade it before apply starts, see “Grade and escalate” |
| `escalation` | A stuck change got more effort in the same session, a handover, or has no ladder; tell the operator briefly |

## Decide or ask

Answer a worker question by its id with
`boss answer <question-id> <option number or text>`. The worker that asked
continues in the same session.

- **Technical** (how something is built, no visible effect for users): decide
  it yourself, record it with `--source chat-boss --reason <why>` and tell the
  operator briefly what you decided.
- **Product** (what users see, scope, wording, priorities): answer it yourself
  only when `openspec/goal.md` or the change's specs already answer it, and
  cite that place in `--reason`. Otherwise ask the operator.
- **Irreversible** (deleting or migrating data, publishing, deploying, spending
  money, secrets, contacting others): always ask the operator. The runtime
  rejects `chat-boss` here.

## Planning questions

The plan worker raises its questions in the explore turn, before any proposal
exists. They reach you like every worker question. Go through them together:
answer each one that `openspec/goal.md`, the specs or an earlier decision
already settles (`--source chat-boss --reason <the place that settles it>`, and
for a question the goal settles name the sentence) and pass the remaining
product questions to the operator in one round, with background, every choice,
its consequence and your recommendation. Do not ask several times; collect what
is still open first. The propose turn starts only after every question has an
answer and receives all answers with their sources. A question from a plan made
ahead reaches you while another change runs; handle it the same way, the running
change continues meanwhile.

Check the category before you answer. A question marked technical that is
really product or irreversible belongs to the operator. With
`[questions] technical_decisions = "operator"` every decision belongs to the
operator.

Ask the operator in plain language: the question, its background, every choice
with its consequence, and the recommendation. Ask in a normal reply, not with a
question dialog tool: an open dialog blocks this chat and holds back further
messages. Record the reply with
`--source operator`. Never use `--source operator` for something the operator
did not say.

An unanswered question does not stop the queue. With the default
`unanswered = "park"` the change is saved as a commit on its branch, other work
goes on, and the change continues with priority after the answer. With
`unanswered = "deadline"` the runtime follows the worker's recommendation for a
product question after `deadline_min` minutes and records source `deadline`;
irreversible questions and questions without a recommendation keep waiting.

## Steer a run

- Status questions: `boss status --json` shows the active change, phase, live
  test or wait reason, pending operator request, open questions and parked
  changes. Answer from it; the worker continues undisturbed.
- The operator's own changes: put them into the queue with
  `boss queue add <change>`. Queued changes always run before changes derived
  from the goal. The operator may write and edit other changes under
  `openspec/changes/` while a change runs; the run goes on and does not commit
  them. An incomplete change of the operator is held back (message
  `plan_incomplete`) until the operator asks the boss to plan it with
  `boss queue plan <change>`; a complete and valid change starts with apply.
- Stop: `boss stop` ends both the running child and the supervisor at the next
  safe boundary. Distinguish `stopping` from a completed stop.

Routine transitions proceed without asking for approval. Report a real blocker
with its specific reason and next action.

## Project and queue model

The boss owns one project at a time. Its inputs are the project's gitignored
`boss.toml`, the optional short `openspec/goal.md` and the visible ordered
`openspec/queue.md`. Work happens directly in the project checkout on a
`boss/<change>` branch, one active change at a time.

Queue entries can name per-change `plan`, `apply` and `review` runners with a
trailing block such as `- [ ] example-change — pending [apply=claude-core]` or
`[plan=claude apply=claude-core review=claude]`. Manage them with
`boss queue add <change> --plan/--apply/--review <runner>` and
`boss queue set <change> [--status ...] [--plan/--apply/--review <runner|none>]`.
`boss queue set` preserves omitted overrides and unrelated text and renders the
canonical `plan,apply,review` order. Effective resolution is explicit CLI
`--runner` > active change snapshot > queue entry override > `boss.toml`
`[roles]` default. Overrides are validated against
`[runners]` before any branch, tab or worker starts (unknown names fail with
`unknown_runner`) and snapshotted into `.boss/state.json` at change start so
later queue edits do not switch a running change; status and run JSON expose
`effective_runners` with sources, and the journal records the chosen runner at
each phase start.

## Configuration

Each project has its own `boss.toml` at the project root. It is operator-owned
and gitignored; the runtime never rewrites an existing file. There is no
global `boss.toml`: create the project file with `boss init --project <path>`
or write it yourself with `[roles]`, `[runners.<name>]`, minimal `[models]`
metadata, `[tests]` command/timeout, an optional review role, an optional
`[quota]` table, an optional `[limits]` table and optional `[questions]`
and `[chat]` tables. Do not edit `boss.toml` during a change; `boss doctor`
warns when it is tracked by Git.

The optional `[limits]` table sets `max_apply_fix_rounds` (default 3
consecutive failed test-fix attempts per window) and `max_review_rounds`
(default 10 distinct reviewed commits per window). Environment overrides
`BOSS_MAX_APPLY_FIX_ROUNDS` and `BOSS_MAX_REVIEW_ROUNDS` win for one process
only. `boss status`, `boss run --json` and the journal report base and
effective limits and window counters; a budget pause names the reached limit
and counter and records an operator request. Per-occurrence extra rounds never
change `[limits]` in `boss.toml`.

The operator can pre-authorize fresh base-sized budget windows per change
with `[unattended].extra_test_fix_windows` and
`[unattended].extra_review_windows`. Both default to zero. A supervised queue
run applies the configured allowance and shows the remaining budget. Report
the blocker and available action when the allowance runs out.

The optional `[quota]` table configures subscription quota monitoring for
Claude Code and Codex runners: `enabled` (default true), thresholds
`five_hour_stop_percent` (default 90) and `week_stop_percent` (default 97),
`poll_s` (default 60) and optional `[quota.claude]` / `[quota.codex]` threshold
overrides. A provider is blocked at or above a threshold before resets or when
it reports a reached limit. Missing or malformed quota data, and windows
without a reset time whose observation is stale, are `unknown`: work is
allowed with a visible warning in status, journal and doctor, never treated as
zero and never deadlocking the project. A stale observation with a future
reset time keeps the conservative observed usage as a lower bound and warns
while work may continue; a missing window is unknown, never zero.

Every worker is a native Herdr tab started with `--kind codex`, `--kind claude`
or `--kind opencode` from the project runner definition. Runner arguments carry the declared model, effort and optional args:
for Codex, `model` maps to `--model <value>`, `effort` to `--config
model_reasoning_effort=<value>` and `profile` to `--profile <value>`; native
Codex starts default to `--config notice.hide_rate_limit_model_nudge=true` (an
explicit `notice.hide_rate_limit_model_nudge` in runner `args` takes precedence
and is not duplicated) and to
`--dangerously-bypass-approvals-and-sandbox` unless explicit sandbox or
approval flags are present. Never edit `~/.codex/config.toml`. OpenSpec command
spellings are engine-specific:

| Engine | Explore | Propose | Apply template |
| --- | --- | --- | --- |
| Claude Code | `/openspec-explore` | `/openspec-propose` | `/openspec-apply-change {change}` |
| Codex | `$openspec-explore` | `$openspec-propose` | `$openspec-apply-change {change}` |
| OpenCode | `/openspec-explore` | `/openspec-propose` | `/openspec-apply-change {change}` |

Quota models use `billing = "quota"` in `[models]`.

After the first answer the boss reads the harness session record or OpenCode
API and reports the model status as `confirmed`, `mismatch` or `unverifiable`.
Never report `confirmed` without a readable record; a missing record is
`unverifiable`, never fabricated `confirmed`. A mismatch pauses the turn for
operator inspection. For OpenCode, the v2-aware adapter unwraps
`{"data": ...}` (and legacy `.result`/flat) responses, canonicalizes model
refs as `providerID/id`, reads effort from `model.variant` with the latest
assistant-message fallback (including explicit `default`), and reports model
and effort independently. Before every OpenCode prompt (initial apply,
test-fix, review-fix, review and plan) the runtime verifies the live session
pin, restores a drifted session with `POST /api/session/<id>/model`, confirms
it, and delivers through the OpenCode prompt API using top-level `text` with
the delivery tag/nonce and a `msg_`-prefixed request id so the TUI submit
cannot revert the model. Pin
checks, restores and `model-switched` evidence are recorded in state and
journal; if a pinned runner cannot be verified or restored, no prompt is sent
and the loop pauses with `model_mismatch` declaring actual model/effort.
Unpinned runners skip pinning and remain `unverifiable`. When a Codex prompt
returns `agent_prompt_stalled` or
times out, the boss compares the bound session's latest model setting with the
declared runner model: a drift pauses with `model_mismatch`, records declared
and actual model, the Herdr delivery error and a bounded pane tail in the
operator request and journal, and never resends the prompt automatically; a
matching or unverifiable record keeps the normal `prompt_failed` path. One
boundary remains honest: for a Codex runner the `command-pattern deny list` is
not enforced under bypass mode, and `boss doctor` reports that limit without
ever writing `~/.codex/config.toml`.

## Goal and queue

- `openspec/goal.md` is an optional short stable goal. It is not a master plan.
- `openspec/queue.md` is the visible ordered list of changes with status.
  Optional trailing `[plan=... apply=... review=...]` overrides select runners
  per change; they are visible in `boss queue --json` as `runners`, preserved
  by status updates, validated before work starts and snapshotted when the
  change starts. Use `boss queue add/set` for changes and `none` to clear an
  override; `boss doctor` validates override names read-only.
- Entries show who queued them: a trailing `{operator}` (the default, not
  written) or `{derived: <scope>}` for a change that was derived from the goal,
  next to the optional runner block, for example
  `- [ ] add-greeting — pending [apply=claude] {derived: greets the user; serves "friendly start"}`.
  Add them with `boss queue add <change> --origin derived --scope "<text>"`.
  The operator's entries always run before derived ones.
- Queue-only runs finish when the visible queue is empty. The runtime derives
  nothing from the goal: with a goal and fewer than two waiting changes it sends
  you one `derive_changes` message per state of goal, specs and queue.
- Maintain `.boss/state.json` and `.boss/journal.md` through the runtime; keep
  `boss status`, the queue and the journal truthful after every change.

## Derive changes from the goal

On a `derive_changes` message, or when the operator asks for goal-driven work:

1. Read `openspec/goal.md`, the specs under `openspec/specs/`, the archive
   under `openspec/changes/archive/`, the open changes under
   `openspec/changes/`, the parked changes and `boss queue`.
2. Name what the goal needs and the project does not yet have. A part that the
   specs or the archive already cover gets no change. When an open change
   already plans a part, queue that change under its own name instead of a
   second one. Skip a change whose open tasks only the operator can do, for
   example on a device, and tell the operator.
3. Cut the rest into small, independent changes in a sensible order, each with
   a descriptive kebab-case name. Aim for the next two or three, not the whole
   plan.
4. Queue each one without asking for approval:
   `boss queue add <change> --origin derived --scope "<what it does; the part of
   the goal it serves>"`. Keep the scope to one short sentence.
   Tell the operator briefly which changes you queued and why.
5. Invent no aim that the goal does not contain. A useful improvement outside
   the goal is only suggested to the operator, never queued.
6. A part of the goal that is too unclear to cut into a change is a product
   question: ask the operator instead of guessing.
7. When nothing useful is left, record it with
   `boss goal reached --reason "<which parts were implemented by which changes>"`
   and tell the operator once. The runtime asks again only after the goal, the
   specs or the queue change.

## Grade and escalate

Only projects with `[levels]` in `boss.toml` grade. After planning, answer a
`grade_needed` message with `boss grade <change> simple|hard --reason <why>`
before apply starts; the loop waits only a short time for it and runs an
ungraded change as `hard`. A level named in the queue entry (`level=hard`) is
the operator's and stays. Weigh these when you grade:

- size: few files and one clear step is `simple`, many files or many tasks is
  `hard`;
- risk: concurrency, data migration, security, public interfaces or
  irreversible effects make it `hard`;
- unclear parts: open assumptions, new ground in the code base or specs that
  need interpretation make it `hard`;
- affected areas: one area is `simple`, several areas that must agree are
  `hard`.

When in doubt grade `hard`. Record the reason in one sentence.

Review rounds 1 to 3 run in the same session with the same effort. From round 3
the runtime judges each round with findings as progressing or stuck, using the
ids and kinds of the findings. A stuck change first gets more effort in the same
worker session, which keeps its context; only when the highest effort of the
runner is not enough, the context is nearly full or the session cannot continue
does a new session or another runner take over, with a handover file. Never
recommend a new session or another model while a higher effort is available in
the current session. Tell the operator briefly about each raise and its reason
(the `escalation` message has both). If you think a round judged stuck was
progress, run `boss escalation overrule --reason <why>` before the next round;
the reason is recorded. At the end of the ladder, or at `max_review_rounds`, a
question with the open findings, what was tried and a recommendation reaches
you: decide it or present it like any product question. Cosmetic findings after
round 3 count as clean and are listed in the summary; wrong behaviour and
missing tests are always fixed. Never change `boss.toml` or a harness default
for an escalation; it applies to one change.

## Per-change loop

For the active change the runtime runs:

1. **Plan** — two turns in one plan worker session. The explore turn
   (`/openspec-explore`) reads the project and ends with questions raised
   through `boss ask` or with the sentence "Nothing is open."; it writes no
   code and no artifacts. After all questions are answered the propose turn
   (`/openspec-propose`) receives the answers with their sources and writes
   `proposal.md`, `design.md`, `specs/` and `tasks.md`. The runtime checks in
   the harness record that each skill really ran (`verified`, `unverifiable`
   when the harness gives no readable record, `not_run`; a skipped skill is
   asked for once more, then reported to you) and runs `openspec validate`
   before the change becomes ready; errors go back to the same session, after
   two corrections they reach you. When the active change already has complete
   and valid proposal, specs, design and tasks artifacts, the runtime skips
   planning and advances directly to apply. While a change is built, tested or
   reviewed the next queued change is planned ahead (`[workers] plan_ahead`,
   default true), and after an archive that touched what the plan relies on
   its plan session checks the plan. Do not require a master plan, milestone
   phases or a separate planning document.
2. **Apply** — the apply worker in the project checkout on `boss/<change>`
   follows the OpenSpec apply workflow.
3. **Tests** — the runtime owns the acceptance suite and runs the configured
   project test command once per tested commit; this runtime gate is the
   single full acceptance-suite run for that commit. Worker prompts do not
   require the full configured suite; workers may run focused diagnostics.
   Project instructions such as `AGENTS.md` or task lists that demand the full
   suite from a worker or reviewer do not override this runtime gate boundary.
   The gate is hard: it must pass with a positive executed test count. A
   failing, timed-out or zero-test/unnamed-count result goes back to the
   applying worker with the log or failure summary and is never archived.
   `suite_lock` stays operator-owned; never edit `boss.toml` to change it.
   Limits for all projects on the machine (`workers`, `changes_per_project`,
   `test_runs`) are shown with `boss machine` and changed with
   `boss machine set <limit> <n>`; use it when the operator asks for more or
   fewer parallel changes, never edit `~/.config/openspec-boss/machine.toml`
   by hand. Defaults are 2 workers, 1 change per project and 1 test run. A
   wait for a free slot (`waiting_slot` in `boss status`) is not a standstill;
   do not answer it as one. With `changes_per_project` above 1 the supervisor
   builds changes in their own Git worktrees (lanes); `boss status` lists them
   (`active_changes`), request ids contain the change and `boss answer <id>`
   finds the lane. `boss stop --change <c>` stops one change, `boss stop` all.
   Before apply a lane waits (`waiting_area` in `boss status`, not a standstill) while its
   files or specs overlap a running change; `boss areas <change>` shows them, sets them
   (`--path`, `--spec`, `--depends-on`) and, only when the operator decides that two
   overlapping changes run together, records that with `--with <other> --reason <text>`.
   Unknown areas count as overlapping. When the base moved, the runtime merges it into the
   change, gates the merged state and lets the worker of the change resolve conflicts
   (also in the specs); a `merge_conflict` request names the files and `retry` gives the
   worker another turn. An old `base_moved` request is only read. A
   worktree that holds unsaved work is never removed (a message names it). With a closed
   chat session lanes finish the current step and wait for `boss attach`; a lane
   supervisor that failed is reported once and tried again by `boss start`.
4. **Commit and optional review** — commit the tested work; the passing gate
   result is bound to the new commit SHA as `tested_sha` (with `tested_at`) in
   `last_test` and its active mirror. If `boss.toml` configures a review
   runner, run it on the committed change: the review prompt supplies verified
   gate evidence (result, executed test count, configured command, log path
   and reviewed SHA) and the reviewer consumes that evidence plus
   targeted checks and mutations (targeted diagnostics, typecheck, lint and
   build) and assesses the plausibility of the supplied gate evidence instead
   of rerunning the full configured suite, even if project `AGENTS.md`
   or task lists demand it. Send findings back to
   the same applying worker and repeat tests, commit and review until clean.
   With no review runner configured, green tests are sufficient. If verified
   passing gate evidence is missing for the reviewed SHA, the reviewer reports
   a finding instead of rerunning the full suite.
5. **Archive and continue** — archive the change, fast-forward/merge it into
   the base branch, delete the change branch, update queue and journal, and
   start the next eligible change without asking for approval. The runtime
   reports queue completion, a stop or a blocker through the status view.

## Supervised foreground operation

`boss start` runs `boss supervise --project <path>` in a persistent Herdr tab.
It stays alive across changes, retries transient failures within the runtime's
retry budget and automatically continues after a quota reset or a recorded
answer. `boss run` is a one-shot foreground loop, and `boss dispatch` is a
one-shot manual apply start without tests, review, archive or supervision.
`boss stop` ends both the child and the supervisor.

## Stop, resume, recovery and quota waiting

Request a stop with `boss stop`; the loop honours it at the next safe boundary
and never in the middle of a commit, archive or merge. The paused state keeps
the active change, phase, branch, queue and journal inspectable. A crash or
restart reads `.boss/state.json`, checks the recorded branch, and resumes the
same active change at its recorded phase instead of creating a duplicate. A
project-scoped run lock prevents two boss processes from driving one project.

For OpenCode workers the runtime records and backfills the OpenCode session
id, waits for an idle session with no running background job before prompting,
and reads message history with `limit=200` and bounded `cursor.next` pages
(deduplicated by message id, default cap 20 via
`BOSS_OPENCODE_MESSAGES_MAX_PAGES`, failing closed on any unreadable page). It
settles a turn through delivery evidence only after the prompt was delivered,
an idle marker occurred after delivery, the session is inactive and no
session-owned background job is running. Herdr's `idle` status and raw
busy/idle timestamps alone are not settlement signals for a real OpenCode
runtime. A background job outliving execution keeps the turn open until the
job clears and a later idle marker arrives. When readable history cannot prove
delivery, a terminal-session fallback may settle only with session detail
`outcome: succeeded`, `time.idle` at or after prompt start, `idle >= busy`,
inactive session and zero running jobs, using the same two-confirmation
polling; it records `delivered_by: "terminal-session"` and `fallback: true` in
`settle_diagnostic` and the journal. Busy sessions, running jobs, failed
outcomes, pre-prompt idle markers and unreadable session, active, job or
message evidence stay on the fail-closed paths: unreadable evidence pauses
with `worker_settle_unavailable` (after `[workers] read_failure_min`) and a
turn without progress ends as `standstill`. While waiting, a bounded live `settle_diagnostic` in state, status (text and
JSON), the queue status tab and the journal shows delivered, message
count/pages, `history_capped`, active, jobs, idle/outcome and elapsed wait; the
delivery path clears it and the fallback marks it settled. Stub environments
without an OpenCode session API keep the Herdr fallback.

For Codex workers Herdr `idle`/`done`/`blocked` is verified with bounded
session-rollout and project-activity evidence: a clear turn-completion record
settles immediately, otherwise the terminal state must stay quiet for
`BOSS_CODEX_SETTLE_QUIET_MS` (default 15000 ms). No readable evidence keeps
the Herdr fallback only while Herdr is terminal; a worker still working waits
keeps waiting, and continuing activity alone never ends a turn; no progress for
`standstill_min` is a `standstill`. The evidence fields are recorded in `settle_diagnostic` and the journal. After
an explore plan worker settles, a bounded artifact guard keeps waiting while
worker or artifact writes continue for all worker kinds and advances as soon
as proposal, specs, design and tasks are ready; Codex workers wait through the
bounded stabilization window before pausing with `artifacts_missing` once
quiet and incomplete, while non-Codex workers pause once genuinely quiet. The
guard records artifact mtimes and worker activity in state (`artifact_guard`),
journal and request context. Its initial deadline is
`BOSS_ARTIFACT_GUARD_TIMEOUT_MS` and slides forward with every new session or
file activity, without a cap; a worker that shows no new activity for that
window ends the guard with `standstill`. Complete
prewritten changes still skip planning.

## Operator requests

A stop that needs a decision arrives as a `decision_needed` message and as the
pending operator request in `boss request` and `boss status`. It names the ID,
stop kind, reason, the underlying cause with remedy, and all tailored choices
with the exact `boss answer <id> <choice>` command and any required
`--extra-rounds <n>` argument.

Decide it yourself when it is technical: a retry after a transient failure
whose cause is gone, or another budget window when the findings show progress.
Record it with `--source chat-boss --reason <why>` and tell the operator. Do
not repeat a retry that failed with the same cause; bring it to the operator.
Bring model mismatches, unrelated local files and everything that could lose
work or cost noticeably more to the operator as well.

After `boss answer` a healthy supervisor continues by itself; no `boss resume`
is needed. For an unsupervised run, give the explicit `boss resume` command.

- Never answer a request or question that is reserved for the operator without
  an operator decision. Wait for the operator's own decision and never invent
  one.
- Never modify `[limits]` in `boss.toml` to unblock one occurrence; keep the
  operator-owned configuration and environment untouched.
- Budget pauses (`tests_failed`, `review_findings`) offer `continue` (fresh
  configured window), `continue-extra --extra-rounds <n>` (exactly n extra
  rounds for this occurrence) and `inspect` (stay paused). Extra rounds from
  `continue-extra` apply only for the current window, never to later changes,
  later windows or other projects.
- A worker turn ends with one outcome: `finished`, `question`, `limit_reached`,
  `dialog_open`, `standstill` or `crashed`. `question` arrives as a worker
  question (answer it with `boss answer`). `limit_reached` waits for the reset
  and continues the same session without a gate. `dialog_open` and `crashed`
  stop with the dialog text or last output and offer `retry` and `inspect`.
  A `standstill` request keeps the worker running and offers `wait`, `prompt`
  (prompt the same session again) and `inspect` (stop the turn); progress
  closes it by itself. A `long_turn` message is only a notice. A fix turn that
  changed no code gets one more gate run, because the cause may lie outside the
  change; the next one without a change brings a `no_effect` message and no new
  gate. An answered question always brings a new gate run. `[workers]`
  in `boss.toml` sets `standstill_min`, `long_turn_notice_min`,
  `leftover_job_grace_min`, `read_failure_min` and the boolean `plan_ahead`.
- Other actionable stops (`prompt_failed`, `worker_settle_unavailable`,
  `worker_settle_timeout`, `model_mismatch`, `dirty_workspace`,
  `snapshot_error`, `archive_failed`, `artifacts_missing`,
  `review_unverifiable`, `test_recovery_required`, `commit_failed`,
  `plan_failed`) offer `retry` and `inspect`. `plan_failed` means that a planning
  turn did not end clearly, wrote files outside the change, did not run its
  skill, or left the change invalid; the request names which and shows the last
  answer or the validation errors.
- `boss answer` validates and records the decision atomically without starting
  work or changing `boss.toml`. An explicit `boss resume` consumes the recorded
  answer: `continue` and `continue-extra` dispatch the stored failure or
  findings without re-running the gate or re-reviewing the same commit, `retry`
  resumes the paused phase, and `inspect` leaves the loop paused with outcome
  `operator_inspect`. Without a recorded answer, explicit `boss resume` records
  the stop's default (`continue` for a budget pause, `retry` otherwise, source
  `resume`).
- Plain `boss run` with an open request (answered or unanswered) does no work
  and returns paused with outcome `pending_operator_request`; it does not
  re-run a gate or review, reset counters or change pending state.
- `boss stop` cancels an open request and leaves the active change and stored
  pending fix inspectable. Per-occurrence overrides expire with their window
  (green test, commit, clean review, archive, new change, fresh continue,
  inspect or stop). Status, journal and run JSON report base, extra and
  effective limits with the request id.

A budget `continue` starts a fresh configured window and sends the stored
failure or findings to the apply worker without re-running the gate or
re-reviewing the same commit; reaching the limit again pauses with a new
request id. Ordinary crash recovery does not grant a fresh window.

## Events, heartbeats and quota waits

Meaningful transitions append deduplicated JSONL records to
`.boss/events.jsonl`. `boss status` text/JSON and the Herdr status tab show the
latest event, a recent feed and the unread count; use
`boss events [--tail <n>] [--json] [--ack]` to read the feed and advance the
`.boss/events.seen` cursor. Events are a log for looking things up; only inbox
messages need handling.

`[chat]` accepts `heartbeat_s` (default 600) and an optional `notify_command`;
invalid values fail with `invalid_chat_config`. `notify_command` receives each
new event JSON on stdin with `BOSS_EVENT_*` and `BOSS_PROJECT` variables under a
bounded timeout; a failing or hanging notifier logs one warning and delays the
transition by at most that timeout. While a worker turn is active, at most one
`turn-heartbeat` per `heartbeat_s` slot records phase, elapsed time,
state/journal/test-log activity, suite-lock holder and worker/session evidence.
Heartbeats create no inbox message.

Quota gating runs before every worker start (including before a change branch
is created) and after every worker turn settles, using the phase's runner kind
for Claude Code and Codex. A blocked check records `waiting_quota` with the
provider, blocking window, threshold and `resume_at`, creates no duplicate
branch/tab/worker, preserves the active phase or pending queue position, and
runs no tests, fix rounds, review or commit while blocked. `boss run` waits
inside the same run for the reset and automatically resumes the same active
change/phase or next queued change; no manual `boss resume` is required after a
quota reset. `boss stop` during a wait ends it at the next check interval and
leaves the waiting state inspectable for the next run. Unknown quota data warns
and allows work rather than blocking; provider files and the legacy Claude
`usage-guard.sh` hook are never modified by the runtime.

## Evidence rules for acceptance

- A test command that exits zero with zero executed tests or without a test
  count is not a pass; treat the gate as not run.
- A claim that nothing changed requires a control that can detect a change.
- When a change touches a screen or surface that other tests also open, require
  every test that opens it, not only the new tests.
- When a destructive or overwrite option's scope is undocumented, check the
  scope or try it on a disposable target before real data.
- Failing-test evidence and the real executed test count belong in the report.

## Reporting rules

- Separate measured proof from inference; say what was read or run and what
  was inferred.
- When later evidence contradicts an earlier statement, correct it in the next
  report and update the files or tasks that carried the old explanation.
- When a configured review runs, name the reviewer model and report its
  findings to the operator.
- Never ask the operator to touch a resource while an operation is reading or
  writing it; name what must stay untouched and until when.
