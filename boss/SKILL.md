---
name: boss
description: Starts or reconnects to an autonomous OpenSpec queue run for the current project. Use when the operator asks to use Boss and work through the queue, or to inspect, stop or resume a Boss run.
allowed-tools: Bash(openspec:*), Bash(boss:*)
license: MIT
metadata:
  version: "2.14.0"
---

# Boss – autonomous OpenSpec change loop

## Work through the queue

For “Nutze den Boss-Skill und arbeite die Queue ab” or an equivalent queue
request, run `boss queue run --json` in the current project. Use `--project`
when the operator names another project. Report the returned state, run ID and
Herdr status tab. Use `boss status --json` for the active change, phase, live
test or wait reason, and pending operator request. When Herdr is unavailable,
report the status and the tab error from the runtime.

The command starts supervision or reconnects to the existing owner. The run
continues after the initiating chat closes, processes changes serially and
reports `queue_drained` with the completed count. Routine transitions proceed
without asking for approval. Report a real blocker with its specific reason
and next action. Use `boss stop` if asked to stop and distinguish `stopping`
from a completed stop.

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
`[roles]` default; `boss` stays project-global. Overrides are validated against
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
`[quota]` table, an optional `[limits]` table and an optional `[agent]`
table. Do not edit `boss.toml` during a change; `boss doctor` warns when it is
tracked by Git.

The optional `[limits]` table sets `max_apply_fix_rounds` (default 3
consecutive failed test-fix attempts per window) and `max_review_rounds`
(default 5 distinct reviewed commits per window). Environment overrides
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
- Queue-only runs finish when the visible queue is empty. When the operator
  requests goal-driven work, queued items still have priority and the runtime
  can derive the next concrete change from the goal.
- Maintain `.boss/state.json` and `.boss/journal.md` through the runtime; keep
  `boss status`, the queue and the journal truthful after every change.

## Per-change loop

For the active change the runtime runs:

1. **Explore** — a plan worker inspects the project context and writes or
   updates the change's `proposal.md`, `design.md`, `specs/` and `tasks.md`
   before apply starts. When the active change already has complete proposal,
   specs, design and tasks artifacts, the runtime skips exploration and the
   plan quota check and advances directly to apply; incomplete artifacts still
   require exploration. Do not require a master plan, milestone phases or a
   separate planning document.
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

For an explicit request to keep watching future queue or goal work, use
`boss supervise --project <path>` in a persistent Herdr tab. `boss run` is a
foreground loop, and `boss dispatch` is a one-shot manual apply start.
Supervisors retry transient failures within the runtime's retry budget and
automatically continue after quota reset or a recorded operator answer.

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
with `worker_settle_unavailable` and timeout with `worker_settle_timeout`.
While waiting, a bounded live `settle_diagnostic` in state, status (text and
JSON), the queue status tab and the journal shows delivered, message
count/pages, `history_capped`, active, jobs, idle/outcome and elapsed wait; the
delivery path clears it and the fallback marks it settled. Stub environments
without an OpenCode session API keep the Herdr fallback.

For Codex workers Herdr `idle`/`done`/`blocked` is verified with bounded
session-rollout and project-activity evidence: a clear turn-completion record
settles immediately, otherwise the terminal state must stay quiet for
`BOSS_CODEX_SETTLE_QUIET_MS` (default 15000 ms). No readable evidence keeps
the Herdr fallback only while Herdr is terminal; a worker still working waits
or times out, and continuing activity times out with `worker_settle_timeout`.
The evidence fields are recorded in `settle_diagnostic` and the journal. After
an explore plan worker settles, a bounded artifact guard keeps waiting while
worker or artifact writes continue for all worker kinds and advances as soon
as proposal, specs, design and tasks are ready; Codex workers wait through the
bounded stabilization window before pausing with `artifacts_missing` once
quiet and incomplete, while non-Codex workers pause once genuinely quiet. The
guard records artifact mtimes and worker activity in state (`artifact_guard`),
journal and request context. Its initial deadline is
`BOSS_ARTIFACT_GUARD_TIMEOUT_MS` and slides forward while activity continues up
to `BOSS_ARTIFACT_GUARD_MAX_TIMEOUT_MS` (default four times the initial timeout);
a worker still active at the cap ends with `worker_settle_timeout`. Complete
prewritten changes still skip exploration.

## Operator requests

When the runtime reports a pending operator request, show the ID, stop kind,
reason and all tailored choices with the exact `boss answer <id> <choice>`
command and any required `--extra-rounds <n>` argument. A healthy supervisor
consumes the recorded answer. For an unsupervised run, give the explicit
`boss resume` command as well. Wait for the operator's own decision.

- Never answer a request on the operator's behalf, and never choose or record
  a default without the operator's own decision.
- Never modify `[limits]` in `boss.toml` to unblock one occurrence; keep the
  operator-owned configuration and environment untouched.
- Budget pauses (`tests_failed`, `review_findings`) offer `continue` (fresh
  configured window), `continue-extra --extra-rounds <n>` (exactly n extra
  rounds for this occurrence) and `inspect` (stay paused). Extra rounds from
  `continue-extra` apply only for the current window, never to later changes,
  later windows or other projects.
- Other actionable stops (`prompt_failed`, `worker_settle_unavailable`,
  `worker_settle_timeout`, `model_mismatch`, `dirty_workspace`,
  `snapshot_error`, `archive_failed`, `artifacts_missing`,
  `review_unverifiable`, `test_recovery_required`) offer `retry` and `inspect`.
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

## Runtime boss agent, events and heartbeats

The chat-facing boss skill still waits for the operator and never answers a
pending request on the operator's behalf. The runtime's explicitly configured
boss-agent policy is a separate, runtime-only authority: when `roles.boss` is
configured and the optional `[agent]` table is not disabled (`enabled` defaults
to true only with `roles.boss`, explicit `enabled = false` disables autonomous
answers), the supervisor may wake that runner on decision-worthy events and
heartbeat slots. The boss agent receives event JSON, status, journal context,
the pending request and remaining caps, writes one decision contract JSON, and
only the runtime validates and records it with source `boss-agent`. That
exception is bounded to evidence-backed `retry` (late or complete artifacts,
or a quiet/readable transient failure), `continue` against the base window
limits, bounded `continue-extra` within `max_auto_extra_rounds`, and audited
reasons/evidence/remaining caps in
state and journal; it never edits `boss.toml`, limits or model pins and never
bypasses test, review or model gates. Model mismatches, dirty workspaces,
archive failures, unclear evidence and exhausted caps escalate to the normal
operator request. If `roles.boss` is absent, disabled, busy or its turn fails,
the pending operator request stays unanswered and the fallback is journaled
once without retry loops.

`[agent]` accepts `enabled`, `max_auto_retries` (default 2),
`max_auto_extra_rounds` (default 2), `heartbeat_s` (default 600) and optional
`notify_command`; invalid keys, types or limits fail with
`invalid_agent_config`. Meaningful transitions append deduplicated JSONL
records to `.boss/events.jsonl`. `boss status` text/JSON and the Herdr status
tab show the latest event, a recent feed and the unread count; use
`boss events [--tail <n>] [--json] [--ack]` to read the feed and advance the
`.boss/events.seen` cursor. `notify_command` receives each new event JSON on
stdin with `BOSS_EVENT_*` and `BOSS_PROJECT` variables under a bounded timeout;
a failing or hanging notifier logs one warning and delays the transition by at
most that timeout. While a worker
turn is active, at most one `turn-heartbeat` per `heartbeat_s` slot records
phase, elapsed time, state/journal/test-log activity, suite-lock holder and
worker/session evidence; idle, waiting-request and quota-wait states stay
quiet. `boss agent handle <event-id>` (or `boss process <event-id>`) runs the
serialized handler when manual inspection is needed; the supervisor runs that
turn as a background job so heartbeats and stop handling stay responsive.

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
