## 3.0.8

- `BOSS_VERSION` is `3.0.8`.
- A fresh worker that Herdr reports as `done` instead of `idle` counts as
  ready. Codex workers could fail to start with "not ready before prompting"
  although their input was waiting.

## 3.0.7

- `BOSS_VERSION` is `3.0.7`.
- `boss status` works with a long journal. It passed the whole journal to `jq`
  as one argument and failed with "Argument list too long" once the journal
  was larger than the system allows (128 KB to 1 MB).

## 3.0.6

- `BOSS_VERSION` is `3.0.6`.
- The supervisor no longer prints `jq: invalid JSON text passed to --argjson`.
  Its heartbeat read the file of the test lock while the lock was held but its
  holder not yet written; the heartbeat was skipped until the next look.
- A pause because of a dialog or a crashed worker names the dialog text or the
  cause again. Both were lost on the way, so the message ended after
  "needs input:".
- An omitted detail of a turn is valid JSON on bash 3.2 (macOS) too.

## 3.0.5

- `BOSS_VERSION` is `3.0.5`.
- The test gate always runs before a commit. When a question from a test-fix
  turn was answered after a green `boss test`, the stored green result was used
  for every later test phase of the change, so review fixes were committed
  untested.
- A red gate whose cause lies outside the change no longer loops: after a fix
  turn without a code change the gate runs once more, and after every answered
  question. Before, the old red result went back to the worker until the budget
  was used up and the effort was raised.
- `boss escalation overrule` works. It always failed with `state_write_failed`.

## 3.0.4

- `BOSS_VERSION` is `3.0.4`.
- Background jobs that an OpenCode worker leaves running are ended after
  `leftover_job_grace_min`. They run below the shared OpenCode service, so the
  boss did not find them below the worker's tab: the change stood still without
  naming the cause. OpenCode's job list now decides which jobs belong to the
  worker's session; a job that cannot be ended is reported in the chat.
- CPU time of commands that an OpenCode worker runs counts as progress, so a
  long silent test is no standstill.
- `boss/SKILL.md`: deriving changes from the goal also looks at open changes and
  queues an existing one under its own name.

## 3.0.3

- `BOSS_VERSION` is `3.0.3`.
- Times in milliseconds are right on systems with uutils `date`, such as Ubuntu
  26.04. About one time in ten was up to a second in the future there; a new
  OpenCode session then looked older than its worker and the change stopped with
  `model_mismatch`.

## 3.0.2

- `BOSS_VERSION` is `3.0.2`.
- The boss looks again for the session of a new OpenCode worker right before the
  prompt (up to 120 s). On a loaded machine the session can be listed long after
  the worker looks ready; the change then stopped with `model_mismatch`.
- Only an OpenCode session that was created after the worker started counts as
  its session. Before, another session that was active in the same directory,
  such as an OpenCode boss chat, could be taken for the worker.

## 3.0.1

- `BOSS_VERSION` is `3.0.1`.
- Two projects may work on changes with the same name at the same time: Herdr
  agent names count for the whole machine, so the second worker gets a name of
  its own instead of failing with `agent_name_taken`.
- A new OpenCode session may take 15 s (was 3 s) to be listed before its worker
  counts as unverifiable; a loaded small machine needs more than 3 s.
- A worker can no longer become the boss session: `boss start`, `boss attach` and
  `boss inbox` fail with `worker_session` in a worker's pane. A memory plugin
  could start a turn before the task arrived; the worker then attached itself,
  waited for messages in the background and its turn never ended.
- A Claude Code turn is no longer finished while one of its own background
  commands or subagents still runs. Claude goes on by itself when the command
  ends; the boss had already started the next step.

## 3.0.0

- `BOSS_VERSION` is `3.0.0`: the chat session is the boss, so `roles.boss` and
  `[agent]` no longer have an effect.
- A test command that a shell runs from a file (`bash check.sh`) is no longer
  refused with `test_command_missing`.
- `boss.toml` accepts an optional `[parallel]` table (`max_changes`, `setup`,
  `worktree_dir`); invalid values fail with `invalid_parallel_config`.
- Parallel changes in worktrees ("lanes"): a change built beside others runs in
  its own Git worktree with the unchanged loop; state, locks and requests of a
  lane live in `.boss/changes/<change>/`, queue, journal, events, chat and
  summaries stay in the checkout (now written under a lock). New module
  `runtime/bin/boss-lanes.sh`: worktree create, setup, removal that never loses
  work, archive on the change branch with a fast-forward of the base under the
  merge slot, scheduling by the supervisor, `boss stop --change`,
  `--change` for `resume` and `request`, lanes in `boss status` and leftover
  worktrees in `boss doctor`. Lanes hold when the chat session is closed, never merge
  without the merge slot, refresh ignored main specs before archiving, keep an
  edited `openspec/changes/<change>` in the checkout, back off when a worktree
  cannot be created, and a lane supervisor that failed is tried again only by a
  new supervisor.
- Areas decide which parallel changes run together (`runtime/bin/boss-areas.sh`,
  `runtime/lib/boss_areas.py`): the propose prompt of a lane asks for
  `.boss/areas.json`, the runtime validates it and checks it against all running
  changes before apply, claiming in the same step under a lock; a change that may not
  start waits as `waiting_area` without a worker slot. New `boss areas`
  (show, set, `--with <other> --reason <text>` records the operator's decision),
  `depends_on`, the `area_dependency` request.
- Merging a moved base: under the merge slot the base is merged into the change
  branch and the full gate runs on the merged state (no second gate when the base is
  part of the tested commit); a red state goes to the test-fix loop, conflicts in
  code and in the specs go to the apply worker of the change, then gate and review
  again, a `merge_conflict` request when the worker cannot. A kill at any step leaves
  the base untouched. The `base_moved` stop is gone (an old request is still read).
  Test-only hook `BOSS_TEST_CRASH_AT`.
- Effort first: an optional `[levels.simple]` / `[levels.hard]` ladder of apply
  steps (`runner@effort`), `boss grade`, structured review findings (id, kind,
  fixed or open), a progress judgement from round 3, a raise of the effort in
  the same session (Claude Code and Codex restart with the same session id,
  OpenCode sets the variant), a handover file for a new session, cosmetic
  findings after round 3 counted as clean, and a question to the operator at
  the end of the ladder. New `[limits]` keys `escalate_after_rounds`,
  `rounds_per_step`, `context_handover_percent`; queue entries accept
  `level=simple|hard`.
- **Breaking:** the default of `max_review_rounds` rises from 5 to 10.
- Planning has two turns in one worker session: an explore turn that ends with
  questions (`boss ask`) or the sentence "Nothing is open.", and, after the
  answers, a propose turn. The runtime checks in the harness record that each
  skill really ran (`verified`, `unverifiable`, `not_run`) and runs
  `openspec validate` before a change becomes ready. A new stop `plan_failed`
  covers a turn without a clear result, stray files, a skipped skill and a plan
  that stays invalid.
- **Breaking:** the runtime no longer derives a change name from the first
  sentence of the goal. With a goal and fewer than two waiting changes it sends
  the chat session a `derive_changes` message; the session queues changes with
  `boss queue add <change> --origin derived --scope <text>` and records
  `boss goal reached --reason <text>` when nothing is left. Queue entries show
  `{origin: scope}`; the operator's own entries run first.
- The operator can write and edit other changes while a change runs: commits
  take only the paths of their own change, complete and valid changes skip
  planning, incomplete ones of the operator are held back
  (`plan_incomplete`, `boss queue plan <change>`).
- The next queued change is planned while the current one is built, tested or
  reviewed (`[workers] plan_ahead`, default true).
- Worker turns end with one named outcome (`finished`, `question`,
  `limit_reached`, `dialog_open`, `standstill`, `crashed`), decided by one
  classifier from the harness record, Herdr and project evidence. There is no
  fixed turn limit any more: a turn runs while it progresses and is reported
  after `[workers] standstill_min` (default 20) minutes without progress.
  `BOSS_AGENT_SETTLE_TIMEOUT_MS` is ignored and `boss doctor` warns about it.
  The stop `worker_settle_timeout` of a running turn is now `standstill`.
- The artifact guard has no cap any more; it ends with `standstill` only after
  a window without new activity. Files a worker writes late are adopted as its
  own when its session record names them. A usage limit of Claude Code is read
  from the structured fields of its record.
- Leftover worker processes are ended when they block the next step, single
  failed reads are retried, the journal records no line per poll, a fix turn
  without a code change does not run the gate again, and the test controller
  survives macOS answering EPERM for a process group that just ended.

- The chat session is the boss. `boss start` binds the calling Herdr session
  and starts the supervisor, `boss attach` binds a new session. If the bound
  session is closed, the current step finishes and nothing new starts until
  `boss attach`.
- Added a durable inbox (`boss inbox [--wait|--ack]`) for worker questions,
  decisions, finished changes, failed runs and an empty queue. Claude Code and
  OpenCode are woken by a background `boss inbox --wait`, Codex by
  `codex queue`. Boss never types into the bound pane.
- Workers raise questions with `boss ask`; `boss answer` takes `--source` and
  `--reason` and continues the same worker session. Irreversible questions are
  reserved for the operator.
- Added `[questions]`: an unanswered change is parked on its branch while other
  work goes on, or the recommendation is followed after a deadline.
- Stops name their real cause and remedy. A rejected commit pauses with
  `commit_failed` and the hook output. `boss summary <change>` shows what was
  built, tested and decided.
- Breaking: removed the runtime boss agent with `boss agent handle`,
  `boss process` and `boss session`. `roles.boss` and `[agent]` are ignored
  with a `boss doctor` warning; move `heartbeat_s` and `notify_command` to
  `[chat]`.

## 2.14.0

- Added the optional operator-owned `[agent]` configuration table with
  `enabled` (default true only with `roles.boss`, explicit false disables),
  `max_auto_retries` (2), `max_auto_extra_rounds` (2), `heartbeat_s` (600) and
  optional `notify_command`; unknown keys, bad types and invalid limits fail
  with `invalid_agent_config`. Autonomous decision counters live under
  `.boss/state.json` (`agent_policy`) per change/error kind and budget window,
  reset on new change, archive, window end and fresh budget windows, and
  status/run JSON report the remaining caps.
- Added the durable deduplicated `.boss/events.jsonl` transition feed
  (`change-started`, exploration/apply/test/review/archive boundaries,
  requests, answers, agent decisions, heartbeats, quota waits/resumes,
  supervisor stop/failure and queue drained). `boss status` text/JSON and the
  Herdr status tab show the latest event, a recent feed and the unread count;
  `boss events [--tail <n>] [--json] [--ack]` reads the feed and advances the
  `.boss/events.seen` cursor.
- `[agent] notify_command` runs once per newly appended event with the event
  JSON on stdin and `BOSS_EVENT_*`/`BOSS_PROJECT` environment variables under a
  bounded timeout; missing, failing or hanging notifiers log one journal
  warning, delay the transition by at most the timeout and are not duplicated
  on polling.
- Added the periodic active-turn `turn-heartbeat` with phase, elapsed time,
  state/journal/test-log activity, suite-lock holder and worker/session
  evidence at `heartbeat_s` slots, deduplicated across polls/restarts and quiet
  while idle, waiting for a request or waiting for quota. Heartbeats and
  decision-worthy events route through the serialized `boss agent handle`
  (also `boss process`) handler, which reuses the configured `roles.boss`
  worker/tab machinery and validates a written decision contract before
  recording anything.
- Added bounded, audited autonomous decisions (`source = "boss-agent"` with
  reason, evidence and remaining cap in state, journal and
  `agent-decision`/`request-answered` events): late/complete-artifact or
  active-worker evidence for `artifacts_missing` retry, one quiet/readable
  transient retry per occurrence within `max_auto_retries`, `continue`
  against the base window limits without consuming the extra-round allowance,
  and `continue-extra` within `max_auto_extra_rounds` per budget window.
  Model mismatches, dirty workspaces, archive failures, unclear evidence and
  exhausted caps escalate to the pending operator request; unavailable, failed,
  busy or invalid agent turns fall back once without retry loops. `boss.toml`,
  limits, model pins and test/review/model gates remain untouched, and the
  operator-facing boss skill continues to wait for the operator.
- Documented `[agent]`, the event feed, heartbeats, notifier, `boss events` and
  the runtime boss-agent policy in `README.md` and `boss/SKILL.md`, added the
  `boss-agent.sh` runtime module, generated the `events` wrappers, added the
  `agent-events` regression case and kept the existing operator-request
  behavior and idempotency unchanged.
- `BOSS_VERSION` is `2.14.0`.

## 2.13.0

- The runtime test gate binds each passing result to the committed change:
  after `git_commit_all` succeeds, the commit phase stamps `last_test` and the
  `active.last_test` mirror with `tested_sha` set to the new commit SHA and
  `tested_at`.
- Added `review_gate_evidence_for` in `runtime/bin/boss-lib.sh`: it emits
  compact verified evidence (result, count, command, log, failed, tested_sha,
  tested_at and change) only when `last_test.result == "pass"`, `tested_sha`
  matches the reviewed SHA and the recorded change matches; non-pass, stale
  and mismatched results emit nothing.
- The review prompt receives the verified gate evidence (result, executed test
  count, configured command, log path and reviewed SHA) and forbids rerunning
  the full configured acceptance suite even if project `AGENTS.md` or task
  lists demand it. Reviewers read the committed diff, specs, tests and gate log,
  assess the plausibility of the supplied gate evidence, and use only targeted
  diagnostics, mutations, typecheck, lint and build.
  Without matching verified evidence for the reviewed SHA, the prompt tells the
  reviewer to report a finding instead of running the full suite.
- `boss/SKILL.md` and `README.md` document the runtime gate as the single full
  acceptance-suite run per tested commit and the reviewer evidence contract.
- `BOSS_VERSION` is `2.13.0`.

## 2.12.0

- OpenCode worker prompts are model/effort-pinned before every prompt
  (initial apply, test-fix, review-fix, review and plan): the runtime reads
  the live session through the v2-aware adapter, restores the declared
  `providerID/id` plus variant pin through `POST /api/session/<id>/model`
  when a reused session has drifted, re-reads to confirm, and delivers
  through the OpenCode prompt API using top-level `text` with the delivery
  tag/nonce and a `msg_`-prefixed idempotent request id so the TUI submit
  cannot switch back to its default model. Pin
  checks, drift, restores, failures and `model-switched` evidence are
  recorded in state, journal, operator request and status; failure fails
  closed before prompting.
- OpenCode model verification now unwraps v2 `{"data": ...}` responses while
  keeping legacy `.result`/flat compatibility, canonicalizes model refs as
  `providerID/id`, reads effort from nested `model.variant` with latest
  assistant-message fallback, treats explicit `default` as a real effort
  value and reports model/effort mismatches independently. Missing records
  stay `unverifiable`. Post-turn model or effort drift pauses with
  `model_mismatch` before tests, commit or review advance.
- Extended the OpenCode test stub with v2 session/message responses and
  `api post` support for model pin and prompt, plus regressions for v2
  fixtures, `model-switched` evidence, restart/reuse re-pinning on test-fix
  and review-fix, review and plan prompt paths, pin failure and unpinned
  runners.
- `BOSS_VERSION` is `2.12.0`.

## 2.11.0

- OpenCode message history is now read with `limit=200` and bounded
  `cursor.next` pagination (default cap 20 pages,
  `BOSS_OPENCODE_MESSAGES_MAX_PAGES`), deduplicated by message id and stopped
  early once the prompt-start/nonce window is covered. Delivery evidence older
  than one page is found again, a failed page stays unreadable evidence, and
  `message_count`, `pages_read` and `history_capped` are recorded in settle
  diagnostics.
- OpenCode settlement accepts a terminal-session fallback only when readable
  history cannot prove delivery and session detail reports `outcome: succeeded`
  with `time.idle` at/after prompt start, `idle >= busy`, an inactive session
  and zero running jobs, confirmed by the same two polls. Fallback evidence is
  recorded as `delivered_by: terminal-session` and `fallback: true` in
  `settle_diagnostic` and the journal; busy sessions, running background jobs,
  failed outcomes, pre-prompt idle markers and unreadable session, active, job
  or message evidence remain fail-closed.
- A bounded live `settle_diagnostic` is persisted while an OpenCode worker
  waits and exposed in status (text and JSON), the queue status tab and the
  journal with delivered flag, message count/pages, `history_capped`, active
  state, running jobs, session idle/outcome and elapsed wait; the delivery path
  clears it on settlement and the fallback marks it settled.
- Added regression coverage for 78- and 250-message paginated sessions, page
  failure, history caps, terminal-session fallback success and rejection paths
  (active session, running job, pre-prompt idle, failed outcome, unreadable
  active/job evidence) and live wait diagnostics before timeout.
- `BOSS_VERSION` is `2.11.0`.

## 2.10.0

- Codex worker settlement now requires bounded quiet/complete evidence after
  Herdr reports terminal: the runtime reads the bound Codex session rollout
  (last record timestamp/type and turn-completion markers) and project file
  activity scoped to the active change and turn prompt start, settling
  immediately on a clear turn-completion record or after
  `BOSS_CODEX_SETTLE_QUIET_MS` (default 15000 ms, polled with
  `BOSS_CODEX_SETTLE_POLL_MS`). Unreadable evidence keeps the existing Herdr
  fallback only while Herdr is terminal without inventing evidence; a worker
  still reported as working waits or times out, and continuing activity times
  out with `worker_settle_timeout`. Evidence fields are recorded in
  `settle_diagnostic`, status and the journal.
- The explore phase runs a bounded artifact guard after plan-worker settle:
  while worker activity or late artifact writes continue it keeps polling,
  advances to apply as soon as all required artifacts are ready, and pauses
  with `artifacts_missing` only once the worker is quiet and artifacts remain
  incomplete. The guard honors project/session activity for all worker kinds;
  Codex workers wait through the full bounded stabilization window before
  pausing because rollout activity can have gaps longer than the quiet window,
  while non-Codex workers pause once genuinely quiet. The turn start uses the
  newer of the settle diagnostic and worker `started_ms`, so old diagnostics
  and unrelated old dirty files are ignored. The guard's initial deadline is
  `BOSS_ARTIFACT_GUARD_TIMEOUT_MS` (default 180000 ms, polled with
  `BOSS_ARTIFACT_GUARD_POLL_MS`); while activity or artifact writes continue it
  slides forward by that window up to `BOSS_ARTIFACT_GUARD_MAX_TIMEOUT_MS`
  (default four times the initial timeout, 720000 ms), covering multi-minute
  late-artifact spans while staying bounded. A worker still active at the cap
  ends with `worker_settle_timeout`, preserving the active change. Artifact
  mtimes,
  worker activity and the guard outcome are recorded in state
  (`artifact_guard`), journal, status and operator request context. Complete
  prewritten changes still skip exploration.
- Added regression tests for early Codex idle with late writes/artifacts,
  quiet turns, quiet gaps longer than the quiet window, non-Codex worker
  activity, unreadable-evidence working state, stuck workers, late artifact
  writes, genuinely missing artifacts, active-worker bounds and the guard
  timeout path.
- Fixed an OpenCode settlement timestamp race in scope with this change: the
  running-job floor is now captured at the start of the poll before reading
  evidence, so an idle marker written while the job clears is not rejected by
  a later floor timestamp; a deterministic fake-clock regression covers it.
- `BOSS_VERSION` is `2.10.0`.

## 2.9.0

- Queue entries support trailing per-change runner overrides
  `[plan=... apply=... review=...]` on list and table rows; `boss queue --json`
  exposes them as `runners`, and ordinary bracketed prose is left untouched.
- `boss queue add` accepts `--plan`, `--apply` and `--review`; `boss queue set`
  updates or clears roles with `none`, preserves omitted overrides and
  unrelated text on status rewrites, and renders the canonical suffix in
  `plan,apply,review` order.
- Role resolution now uses precedence explicit CLI `--runner` > active change
  snapshot > queue entry override > `boss.toml` `[roles]`; `boss` stays
  project-global. Overrides are validated against `[runners]` before any
  branch, tab or worker starts, failing with `unknown_runner` when unknown.
- Validated overrides are snapshotted into `.boss/state.json` as
  `change_runners` at change start (and on first resume of an older active
  change), used for later phases and resumes even after queue edits, and
  cleared on archive or a new change.
- `boss status`, `boss status --json`, `boss run --json` and phase-start
  journal lines report effective runners and their sources; complete-artifact
  changes with an apply override skip exploration and start apply with the
  overridden runner. `boss doctor` validates queue override names read-only.
- `boss queue run` preflights the active or next change's queue override
  runner names before launching a supervisor or status tab; `boss queue set`
  rejects unknown `--status` values, preserves overrides on one-column table
  rows, and parses the canonical status ahead of preserved description text;
  explicit `boss review --runner` journals source `cli`.
- `BOSS_VERSION` is `2.9.0`.

## 2.8.0

- Claude Code workers, prompts and the `boss init` template now use the
  installed OpenSpec skill spellings `/openspec-explore`, `/openspec-propose`
  and `/openspec-apply-change {change}` instead of `/opsx:*`. Codex and
  OpenCode spellings are unchanged.
- The plan-prompt gate rejects legacy `/opsx:` and `/opsx-` spellings for
  Claude with `plan_prompt_engine`, pointing at `/openspec-*`.
- `boss doctor` reports a read-only `claude_apply_spelling:<runner>` warning
  when a Claude runner's `apply` template uses a legacy `/opsx:` spelling or
  does not mention `openspec-apply-change`; custom templates are advisory and
  `boss.toml` is never modified.
- Quota-pause journal entries are written before the `waiting_quota` state
  becomes observable, keeping state, journal and diagnostics consistent.
- `BOSS_VERSION` is `2.8.0`.

## 2.7.0

- The explore phase now checks for complete prewritten change artifacts
  (`proposal.md`, `specs`, `design.md`, `tasks.md`) before the plan-runner
  quota preflight and plan worker start. Complete artifacts skip exploration,
  log `exploration skipped`, advance directly to apply and also work when an
  `artifacts_missing` request is retried after the operator supplies the
  files; incomplete artifacts still run the planner and keep the
  `artifacts_missing` pause behavior.
- `BOSS_VERSION` is `2.7.0`.

## 2.6.0

- `boss queue run` starts or reconnects to a project supervisor and drains
  the ordered queue. The Boss skill uses this entry point and is installed for
  OpenCode, Claude Code and Codex.
- The Herdr status tab and CLI show suite-lock waits, live test output, elapsed
  time, quota and operator waits, and the final archived count.
- Stop and restart track test process settlement and both locks. Waiting for
  the project lock no longer launches competing children.
- A verified review can continue from its saved verdict after a quota reset.
  Projects can pre-authorize separate per-change allowances for fresh test-fix
  and review windows.

## 2.5.0

### Added

- Native Codex starts (apply, session, plan and review tabs) pass
  `--config notice.hide_rate_limit_model_nudge=true` by default so Codex's
  low-credit model-switch nudge cannot intercept a Herdr prompt. An explicit
  `notice.hide_rate_limit_model_nudge` setting in runner `args` (in `-c` or
  `--config` spelling) takes precedence without duplication;
  `~/.codex/config.toml` is never edited.
- A stalled or timed-out Codex prompt now compares the bound session's latest
  model setting with the declared runner model (reading
  `thread_settings_applied` as well as turn contexts). A drift pauses with
  `model_mismatch` and an operator request carrying declared and actual model,
  the Herdr delivery error and a bounded visible pane tail, with the same
  diagnosis in the journal; the runtime never resends the prompt. Matching or
  unverifiable session records keep the existing `prompt_failed` path.

### Changed

- `BOSS_VERSION` is `2.5.0`; the runtime behavior and documentation reflect
  the Codex nudge suppression and stalled-prompt model-drift diagnosis.

## 2.4.0

### Added

- Long-lived foreground `boss supervise [--project <path>]` command with its
  own `.boss/supervisor.lock` and `.boss/supervisor.json` state, `boss stop`
  integration (`boss stop` stops both child and supervisor), truthful status
  text/JSON reporting (live/stale PID, child state, waiting request id,
  retries, last error and stop reason) and journal/`.boss/supervisor.log`
  transition records.
- Supervisor child orchestration: launches `boss run` for active/queued work
  and `boss resume` when a pending operator request is answered, waits
  without starting children for unanswered requests, automatically continues
  after `boss answer` without a manual `boss resume`, exits cleanly on
  `boss stop`/`operator_inspect`, and watches idle queue/goal work without
  journal spam. Child crashes/nonzero exits retry with bounded exponential
  backoff and a configured retry cap; `run_locked` is treated as a temporary
  lock wait.
- Runner configuration fingerprint on worker records; a changed `kind`,
  `model`, `effort`, `variant`, `agent`, `profile`, `args`, `env` or native
  launch setting closes the stale tab and starts a fresh worker, while an
  unchanged runner or matching fingerprint still reuses it.
- Bounded worker tab start/readiness retry with failed-tab cleanup and
  backoff for `agent_pane_busy`, `agent_not_ready` and readiness timeouts;
  no prompt is sent to an unready tab and the final error keeps the
  `prompt_failed`/operator-request path.
- `boss dispatch` output now marks `manual: true`, `supervised: false` and a
  hint to use `boss supervise`/`boss run`; it remains a one-shot manual
  apply start. Added the `supervise` command wrapper and documented the
  foreground supervisor in the skill and README.

### Changed

- `BOSS_VERSION` is `2.4.0`; the runtime manifest includes
  `runtime/bin/boss-supervisor.sh` and the installer installs it.

## 2.3.0

### Added

- Durable operator requests on every actionable pause (`tests_failed`,
  `review_findings`, `prompt_failed`, `worker_settle_unavailable`,
  `worker_settle_timeout`, `model_mismatch`, `dirty_workspace`,
  `snapshot_error`, `archive_failed`, `artifacts_missing`,
  `review_unverifiable`): one `pending_request` in `.boss/state.json` with a
  monotonic restart-safe id, stop kind, change, phase, reason, stop-specific
  context and tailored choices, visible in the journal, `boss status`,
  `boss request [--project <path>] [--json]`, `boss run --json` and a readable
  stderr notice. `last_request` retains the last consumed or cancelled request;
  quota waits, operator stops, `no_next_change` and normal phase transitions
  create no request.
- `boss answer <id> <choice> [--extra-rounds <n>] [--project <path>] [--json]`
  validates and atomically records the operator's decision without starting a
  run or touching `boss.toml`; identical repeats are idempotent, conflicting or
  stale answers fail with `request_not_found`, `no_pending_request`,
  `invalid_request_choice`, `invalid_extra_rounds` or
  `request_already_answered` and leave state unchanged.
- Per-occurrence budget continuation: budget requests offer `continue` (fresh
  configured window), `continue-extra --extra-rounds <n>` (exactly `n` extra
  rounds for this occurrence/window) and `inspect`; other actionable requests
  offer `retry` and `inspect`. Extra rounds live only in state
  (`budget_overrides`) with base, extra, effective limit, source and request
  id, never change `[limits]` in `boss.toml` or environment variables, apply
  only for the current window and expire with the window (green test, commit,
  clean review, archive, new change, fresh `continue`, `inspect`, cancelled
  stop). Status, journal and run JSON report base/extra/effective limits and
  the request id.

### Changed

- Plain `boss run` with an open request (answered or unanswered) does no work
  and returns paused with outcome `pending_operator_request` and the request;
  it does not re-run a gate or review, reset counters or change pending state.
  Explicit `boss resume` consumes the recorded answer or records the stop's
  default (`continue` for a budget pause, `retry` otherwise, source `resume`):
  `continue`/`continue-extra` dispatch the stored fix without re-gating or
  re-reviewing, `retry` resumes the paused phase, and `inspect` leaves the loop
  paused with outcome `operator_inspect`.
- `boss stop` cancels an open request into `last_request` (resolution
  `stop_cancelled`), expires per-occurrence overrides and preserves the active
  change and stored pending fix; a stop that wins a boundary race suppresses
  request creation.
- The boss skill presents pending requests with stop kind, reason, all tailored
  choices and exact `boss answer`/`boss resume` commands, waits for the
  operator's own decision, never answers or resumes for the operator and never
  modifies `[limits]` in `boss.toml` to unblock an occurrence.
- `BOSS_VERSION` is `2.3.0`; the runtime manifest includes
  `runtime/bin/boss-request.sh` and the installer installs it.

## 2.2.0

### Added

- Optional validated project `[limits]` table: `max_apply_fix_rounds`
  (default 3) and `max_review_rounds` (default 5), with
  `BOSS_MAX_APPLY_FIX_ROUNDS` / `BOSS_MAX_REVIEW_ROUNDS` process overrides,
  resolved output in `boss config-json`, `boss doctor`, `boss status` and
  `boss run --json`, and named `invalid_limits_config` errors.
- Resumable budget windows: test-fix attempts reset after a green gate,
  commit, new change or explicit budget resume; review rounds count distinct
  reviewed commits per window; a budget pause keeps pending findings/failure
  and `boss resume` dispatches the stored fix directly under a fresh window
  instead of re-running the gate or re-reviewing the same commit.
- OpenCode session identity resolver and backfill on start, worker reuse and
  after prompt acceptance, persisted as `session_id` with
  `session_source = "opencode"`. OpenCode settlement now requires an advancing
  session timing record (`busy >= prompt_start`, `idle >= busy`) and pauses
  with `worker_settle_unavailable` instead of advancing while a real worker
  turn may still be running; stub environments without an OpenCode session API
  keep the Herdr fallback.
- OpenCode prompt-delivery grace: `agent_prompt_stalled`/`timeout` responses
  are accepted only after the delivery tag is visible or the session turn
  advances, without resending the prompt.

### Fixed

- Worker model/session updates and `.worker` pointer changes are role-scoped,
  so apply verification no longer overwrites the review worker record.
- Worker-turn ownership snapshots finish only after settlement and on
  prompt/settle failures, keeping late worker edits owned across resumes.
- Worker test-lock prompts require foreground completion and explicitly tell
  the worker to wait and continue its turn if the harness backgrounds a long
  test command.
- `BOSS_VERSION` is `2.2.0`.

## 2.1.1

### Fixed

- Apply, test-fix and review-fix prompts route the configured test command
  through `boss run-locked --project ...` and require the worker to wait for
  it, so worker tests cannot race the boss suite-lock gate.
- Prompt delivery failures no longer leave a stale worker-turn baseline:
  `send_prompt` returns an error instead of exiting, callers finish the
  worker-turn ownership snapshot, and the run loop pauses with
  `prompt_failed` so the next `boss run` can resume cleanly. A stalled waiter
  is watched briefly for a working state or visible delivery tag before being
  treated as failed.
- `BOSS_VERSION` is `2.1.1`.

## 2.1.0

### Added

- Read-only subscription quota monitoring for Claude Code (`kind = "claude"`)
  and Codex (`kind = "codex"`) runners via `boss_quota.py`: bounded Codex
  session rollout `rate_limits` (`primary` 5h, `secondary` week) and the
  Claude statusline state (`five_hour`/`seven_day`), normalized with missing
  or malformed sources reported as `unknown` with warnings; stale observations
  with future resets keep the conservative usage and warn. Provider sources
  are never written by the runtime.
- Optional project `[quota]` configuration (`enabled`,
  `five_hour_stop_percent` default 90, `week_stop_percent` default 97,
  `poll_s` default 60, optional `[quota.claude]`/`[quota.codex]` overrides)
  with validated named errors and resolved defaults in `boss config-json` and
  the `boss init` template.
- Quota preflight before creating a branch and before every
  explore/apply/test-fix/review/review-fix worker start, plus a post-turn
  check after worker-turn ownership bookkeeping. A blocked check records
  `waiting_quota` with provider, blocking windows, thresholds, source,
  observed time and `resume_at`, preserves the active phase/queue position and
  runs no tests, fix rounds, review, commit or archive.
- `boss run` waits inside the same run for the quota reset in `poll_s` chunks,
  honours `boss stop` during the wait, journals pause/resume, and automatically
  resumes the same active change/phase or queued change without a manual
  `boss resume`. Persisted `waiting_quota`, `resume_at` and change/phase
  context survive a crash/reboot while the project run lock stays held during
  the wait.
- `boss status --json`/text and `boss run --json` expose the quota object
  (provider, windows, thresholds, observed time, source, blocked/unknown,
  `waiting_quota`, `resume_at`), including truthful stopped-while-waiting
  output. `boss doctor` checks configured Claude/Codex quota source
  availability, shape, freshness and blocked/unknown state read-only and
  reports the legacy Claude `usage-guard.sh` hook as informational status.
- `boss/SKILL.md`, `README.md` and this changelog document quota-aware waiting,
  thresholds, unknown-data behavior, automatic resume, status/run fields and
  the operator migration note for `usage-guard.sh`. `BOSS_VERSION` is `2.1.0`;
  the runtime manifest includes `runtime/lib/boss_quota.py` and the installer
  installs it.

## 2.0.0

Breaking simplification to one small autonomous loop and one boss skill.

### Changed

- `boss` now runs one serial autonomous loop per project: an optional short
  `openspec/goal.md`, a visible `openspec/queue.md`, `.boss/state.json` and
  `.boss/journal.md`, a project-scoped run lock, `boss stop` at the next safe
  boundary, and crash/restart resume of the active change at its recorded phase.
- Project configuration is the single gitignored `boss.toml` in the project
  root. The global `~/.config/openspec-boss/boss.toml`, `[projects]` registry,
  profiles, named agents and global defaults are removed; a missing project
  config is rejected and a tracked config gets a `boss doctor` warning. The
  slim schema has roles, native runner definitions, minimal model metadata,
  `[tests]` command/timeout and an optional review runner. `boss init` creates
  the project template and gitignore entries without overwriting an existing
  file.
- Codex, Claude Code and OpenCode all start as native Herdr tabs with the same
  project-config runner arguments (`--kind codex|claude|opencode`). The ACP
  transport, supervisor, sockets, permission ledger, pre-prompt model gate and
  ACP-only configuration paths are removed. Model verification happens after
  the first answer from the harness session record or OpenCode API and reports
  `confirmed`/`mismatch`/`unverifiable` without fabricating confirmation.
  Codex engine spellings are `$openspec-explore`, `$openspec-propose` and
  `$openspec-apply-change {change}`; Codex bypass mode and `billing = "quota"`
  subscription usage are documented alongside the read-only doctor diagnostics
  and the unpinned-runner warning from `boss init`.
- One active change runs directly in the project checkout on a
  `boss/<change>` branch. Worktrees, parallel missions, slots and mission/queue
  conflict machinery are removed; no worktree is created by the loop.
- Each change runs exploration (plan worker writes proposal/specs/design/
  tasks), apply, the hard test gate (positive executed test count required),
  optional configured review (findings return to the applying worker until
  clean), commit, OpenSpec archive, fast-forward/merge to the base branch and
  branch cleanup, then updates queue/journal and continues.
- `boss status`, `boss queue`, `boss journal` and `boss goal` expose the active
  change, phase, branch, worker, last test/review result and next queued or
  derived change in JSON and text.
- `vision/SKILL.md` and its project-plan/phase requirements are retired; the
  single `boss/SKILL.md` carries the loop procedure, evidence rules and
  reporting rules inline. The command wrappers are regenerated for the smaller
  command surface; removed commands fail cleanly.
- `BOSS_VERSION` is `2.0.0`; `runtime/MANIFEST.sha256` records the new runtime
  (`boss-acp`, `boss_acp.py`, `boss_process.py`, `boss-mission.sh`,
  `boss-jobs.sh` and `boss-waiter` are gone; `boss_state.py` is added).

# Changelog

## 1.13.0

### Added

- Native Codex parity: `kind = "codex"` is a Herdr-native runner for apply,
  `boss session`, plan and review tabs with `--kind codex` and no ACP.
  Runner fields map to `--model`, `--config model_reasoning_effort=<level>`
  and optional `--profile`; Codex starts with
  `--dangerously-bypass-approvals-and-sandbox` unless explicit sandbox,
  approval or bypass flags in `args` take precedence. Duplicate model, effort,
  reasoning or profile flags are refused by runner validation.
- Codex OpenSpec spellings `$openspec-explore`, `$openspec-propose` and the
  existing `$openspec-apply-change {change}` apply template; the plan prompt
  gate accepts `$openspec-explore` for Codex and rejects `/opsx-` and `/opsx:`
  spellings with `plan_prompt_engine`.
- Native Codex model pinning and quota billing: `billing = "quota"` Codex
  models dispatch without a pre-prompt confirmation, metered native Codex
  stays refused with `model_confirmation_late`, and a bounded read-only Codex
  session/thread-record adapter reports `confirmed`/`mismatch` or
  `unverifiable` without fabricating confirmation (bound to the Herdr session
  id when available; `BOSS_CODEX_SESSIONS_DIR` overrides the session path for
  tests).
- Honest Codex policy and doctor reporting: `policy_check` reports an empty
  deny list as `off` and a non-empty Codex deny list as `unavailable` naming
  bypass mode and the missing command-pattern deny list (never `enforced`);
  `boss doctor` checks the Codex CLI on `PATH`, the Herdr `codex: current`
  integration and the bypass boundary read-only without touching
  `~/.codex/config.toml`. `install.sh` installs `herdr integration install
  codex` and fails with an update hint when `codex: current` is not reported.
- `README.md`, the shared RUN block in `vision/SKILL.md` and `boss/SKILL.md`
  document Codex runner fields, spellings, bypass mode, quota billing and
  verification status.

## 1.12.0

### Added

- Restart recovery: apply states and sidecars record the host `boot_id`;
  `boss recover` detects a changed boot, heals stale workspace ids, restarts
  live native waiters, marks dead ACP supervisors and reports uncommitted
  worktree work with an explicit `boss retrigger --note ...` next step.
  `boss doctor` reports `workspace_ids` and `boot_recovery`; `--fix` heals
  resolvable workspace ids in apply states and review/plan sidecars.
- `boss review start` checks workspace existence and falls back to the apply's
  live `workspace_id` or a workspace hosting the checkout, healing state and
  sidecar. Read-only boss commands safely heal a nameless Explorer pane.
- `boss run-locked [--project <p>] [--change <c>] [--json] -- <command>` runs
  heavy builds/filtered tests under the shared host lock queue; the apply
  prompt directs heavy work there.
- `[tests] max_heavy_runners = N` / `BOSS_MAX_HEAVY_RUNNERS` enables up to N
  concurrent heavy slots (default 1); status/doctor list holders.
- `boss retrigger <change> --fresh-session` starts a new ACP session in the
  same worktree while archiving the old session id under
  `.acp.previous_sessions` and preserving cost accounting.
- Project default profiles in `[projects.<name>]` table form (`path`,
  `profile`), ahead of `[roles]` and behind explicit `--profile`/`BOSS_PROFILE`;
  legacy string project entries still work.

### Fixed

- Suite lock waiters queue FIFO with position on stderr; a request for the
  same project+change+SHA+command adopts the running holder's result instead
  of running twice. `boss test --json` keeps stdout pure JSON. Missing test
  programs or relative scripts report `test_command_missing`, not a red
  timeout/fail.
- OpenCode ACP sessions read authoritative cost/tokens from
  `opencode session export` and enforce `limit_usd`/`limit_tokens`, naming
  cost/limit in wake and status.
- Provider credit errors (including `credit_balance_exhausted`) stop as
  `provider_credit_exhausted`, wake clearly and refuse retrigger until the
  operator passes `--confirm-provider-credit`.
- Apply waits with a `shell/monitor still running` footer are reported as
  `waiting_background` without false wakes; review waiters only wake on a
  fresh verdict file or a settle without background shells. Claude paste
  placeholders are submitted with Enter and verified; review waiters/sidecars
  arm before prompting. Finished review tabs are replaced automatically for a
  new `--runner`; `--replace` replaces a working reviewer.
- `openspec/journal.md` and `openspec/lessons.md` are boss-owned and excluded
  from plan/dispatch/finish dirty gates; `boss plan commit` includes them.

## 1.11.0

### Added

- Per-apply ownership markers (`ownership.token`, exported as
  `BOSS_APPLY_TOKEN` to the ACP supervisor and native Herdr tab), session id
  history (`ownership.sessions`) and a shared process reaper
  (`runtime/lib/boss_process.py`) that finds detached `setsid`/PTY/test
  descendants, signals TERM then KILL with a bounded grace, only signals a
  process group/session whose members are all owned and returns structured
  survivor results.
- Verified worktree/branch removal (`boss_worktree_remove_verified`) used by
  green finish, `--discard`, failed-dispatch rollback and merged
  `boss doctor --fix` cleanup. It captures Herdr/git errors, verifies the
  canonical boss worktree path and project git common dir, removes only
  targeted stale git admin metadata (never a global prune), verifies path,
  registration and branch absence, and reports residual facts.
- `--discard` verifies its `park/<change>-<timestamp>` backup branch exists
  before deleting anything; failed cleanup keeps the state with a `cleanup`
  record and returns `cleanup_failed` (failed-dispatch rollback reports
  `worktree_cleanup_failed`) instead of `removed: true`.
- `boss doctor` adds `apply_leftovers` (orphan worktrees, branches, processes,
  stale registrations, cleanup-incomplete states) and `ghost_sessions` (ghost
  OpenCode sessions). `boss doctor --fix` reaps only provably boss-owned
  leftovers, backs up unmerged/dirty orphan work as
  `park/<change>-reaped-<timestamp>`, never touches live applies, kept
  unmerged worktrees or other projects, and is idempotent.
- `boss status` reports an open apply's lingering owned processes
  (`processes_owned`, `processes_owned_count`) and `cleanup` failure details;
  `boss doctor` does not classify a live apply's processes as orphans.
- OpenCode session cleanup: finish/discard and permanent review/plan sidecar
  removal abort, delete and verify recorded session ids via `opencode session
  list --format json`, `opencode api post /api/session/<id>/abort` and
  `opencode session delete <id>`; failures keep the state/sidecar record.
  Park and interrupt preserve sessions for resume.
- Apply prompts and the shared skill block tell agents to run tests
  synchronously and not leave background test processes; the runtime reaps
  owned test shells on failed/cancelled/timed-out turns and on
  stop/finish/discard/park/rollback. No second suite lock is added;
  `boss-acp-hygiene` remains owner of test fixtures/stale temp files and
  `boss-suite-lock` remains owner of the suite lock and `boss test`.

### Fixed

- `acp_stop_supervisor` and `kill_waiter` wait, escalate TERM -> KILL and
  verify exit instead of returning after one signal.
- ACP children run in their own session; supervisor shutdown stops detached
  PTY/test descendants and records unkillable survivors instead of claiming
  success.
- Failed dispatch stops and reaps the failed apply tree before removing state
  and worktree; an incomplete rollback keeps the state and residuals.

### Rollout

- Install the new runtime (`./install.sh`); `runtime/lib/boss_process.py` is
  added to the installed runtime libraries. Existing legacy states without a
  marker fall back to their recorded pids and worktree path. Run `boss doctor`
  to review leftovers; `boss doctor --fix` performs the safe reaping.

## 1.10.0

### Added

- One host-wide `flock` suite lock (`$BOSS_STATE_DIR/locks/suite.lock`) guards
  every boss-managed test run. It is on by default, writes holder metadata
  (pid, boot id, project, change, command, started) into the lock file, reports
  the holder while waiting, is released by the kernel on crash or reboot, and
  fails with `suite_lock_unavailable` when `flock` is missing. The wait is
  bounded by `BOSS_SUITE_LOCK_TIMEOUT_S` (default 3600) and a timeout returns
  `suite_busy` without merging or marking a test failure.
- `[tests] suite_lock = false` disables the lock; `BOSS_SUITE_LOCK=off|0` and
  `on|1` override the config for one process (the environment wins). `boss
  doctor` and `boss status` report `suite_lock: on|off` and the current holder.
- `boss test [<change>] [--project <name|path>] [--json]` runs the configured
  or detected test command in the apply's live worktree (or the project
  checkout) under the suite lock, streams the output and exits 0/1/124. It
  needs no Herdr claim and reports `test_command_missing` when no command is
  available.
- `boss review` holds the suite lock around its deterministic test run; the
  apply prompt and the shared skill block route test runs through `boss test`.

### Rollout

- After installing, restart running waiters if needed; no `boss.toml` edit is
  required because the lock defaults on.

## 1.9.0

### Added

- `boss review start` arms a one-shot review waiter for each round. The review
  sidecar records the dispatcher identity, `role: "review"`, the reviewed SHA,
  report paths and round; when the reviewer settles, the waiter wakes the
  Explorer once with the verdict and review file and exits. A second settle for
  the same round sends no wake. The start JSON reports `wake: "armed"` when the
  waiter is running, or `wake: "none"` with a warning when no waiter could be
  armed.
- Reuse is idempotent while the reviewer is `working`: a repeated start returns
  `status: "reused"`, sends no prompt and keeps the existing waiter. After the
  reviewer settles, the next start prompts the same session for the new SHA as
  a new round.
- The README and shared run procedure document the native DeepSeek review tab
  (`review-deepseek-tab` with `[roles.review]` and `vendor = "deepseek"`), the
  strict vendor lookup (`unknown_vendor` when missing) and the `same_vendor`
  gap note.

### Fixed

- The review prompt names the verdict/file callback the review waiter handles,
  so the reviewer writes the files the wake reports.

## 1.8.1

### Fixed

- The native waiter no longer stays muted after a `model_mismatch` wake: it
  clears `model.mismatch_reported` when the agent enters a new working phase,
  and `boss retrigger` clears the report and `stop_reason`, sets
  `last_state: "retriggered"`, and re-evaluates the model gate (status
  `pending`) when the runner model changed.
- Native model confirmation evaluates `[models.*].expect` globs with `fnmatch`
  and records the matched full id. Claude transcripts are bound to the Herdr
  agent session id when one is exposed; the newest-since-dispatch fallback is
  used only without a session id.
- `boss status` and `boss wait` report a muted waiter (`muted: true`,
  `waiter: "muted"`); `boss wait <change>` acknowledges and clears the flag.
  `boss status` remains read-only.
- Wake-target metadata emits `name: null` for a nameless Explorer and keeps the
  wake event valid; `boss_wakeup_check` falls back to the pane behind the
  registry entry, and `boss doctor` reports a nameless Explorer pane.
- The shared run procedure states that `boss wait` proves the waiter process
  lives, not that a wake will arrive, allows one bounded `herdr agent wait` for
  a named delivery gap, and says a `boss.toml` change does not reach a running
  apply (a new dispatch is required for a different declared model).

### Rollout

- After installing, restart running native waiters or let the operator
  finish/retrigger the affected applies; a running waiter keeps its loaded code
  until it exits.

## 1.8.0

### Added

- Named role agents `[agents.plan.<name>]`, `[agents.apply.<name>]` and
  `[agents.review.<name>]` reference a runner and may carry a `tag` (default:
  the agent name) and an `agent` tab override. `[profiles.<name>]` maps the
  roles to named agents; select one with `--profile <name>`, `BOSS_PROFILE`,
  or `boss session --profile <name>` (which exports `BOSS_PROFILE` to the tab).
  Resolution order is explicit `--runner`, change/mission `runner:` bullet,
  profile agent, `[roles]`, then `default`; `[roles]` is never modified.
- Unknown roles, agents, runners, profiles, unusable tags and duplicate tags
  fail with a clear config error before any claim, journal/state write or tab.
  Retrigger and resume keep the recorded apply runner and refuse a profile that
  resolves apply elsewhere with `profile_runner_conflict`.
- The optional `agent` override is passed to native OpenCode and Claude plan,
  apply and review tabs; an OpenCode review must use the `boss-review` profile
  (`review_agent_invalid`), while a Claude review may name another configured
  profile. ACP runners ignore the tab agent field.
- `boss status --json` reports the active `profile`, the resolved `agents`
  (name, runner, tag, agent) and `roles` for the session; the aggregate JSON
  is a top-level object with an `applies` array, so an empty state still
  reports profile and agents.
- Tagged plan and review identities: a named agent's tag keys the plan tab,
  agent and sidecar as `plan-<tag>--<scope>` and the review tab, agent and
  sidecar as `review-<tag>--<change>`, with review reports written to
  `reviews/<sha>-independent-<tag>.json`/`.md`. The double-hyphen separator
  keeps tagged identities distinct from untagged ones, and canonical unique
  tags prevent punctuation/case collisions. Several planners on one scope and
  several reviewers on one change keep separate tabs, sidecars, wakes and
  report files; finish/park handle each reviewer sidecar independently, closing
  or dropping dead records and keeping only an unclosed tab. An explicit
  `--runner` uses the runner name as its tag; that tag must be canonical and
  must not collide with a configured agent tag for the role. Text status names
  the resolved agent and tag with its runner.
- `--profile` on `boss dispatch`, `plan start`, `review start`, `mission next`,
  `retrigger`, `resume` and `status`, plus `boss session --profile`.
- README and the shared vision/boss run procedure document named agents,
  profiles, the self-contained DeepSeek-only example (its ACP apply runner
  pins DeepSeek) and multiple reviewers. Mission actions other than `next`
  reject `--profile`.

### Compatibility

- `[roles]`, existing runner names, `--runner` and configs without `[agents]`
  or `[profiles]` keep working. Starts without a tag keep the old untagged
  identities, sidecar paths and `reviews/<sha>-independent.json`/`.md` report
  paths; existing untagged state stays readable.

## 1.7.0

### Added

- `[roles]` selects a runner per `plan`, `apply`, `review` and `boss` role.
  Resolution order is the explicit `--runner`, then the role default from
  `[roles]`, then the global `default`. The apply role additionally reads a
  `runner:` bullet in the change or mission; plan, review and boss ignore it.
  The apply role defaults to the cheap DeepSeek runner in the documented
  config.
- Plan and independent review run as interactive Herdr tabs. `boss plan start`
  creates `plan-<scope>` in the Explorer's workspace with the plan runner,
  waits for readiness and sends the explore-then-propose prompt; it starts no
  `opencode run` session, no `--agent` subagent and no waiter. `boss review
  start <change>` creates or reuses `review-<change>` in the apply or worktree
  workspace, keeps the session for the fix round and records no job state.
- Engine adapters for OpenCode (`opencode mini --model <model>#<variant> --agent
  <agent> --prompt <text>`) and Claude Code (`claude --model --effort
  --permission-mode --settings <text>`), with the per-engine OpenSpec command
  spelling (`/opsx-*` versus `/opsx:*`). An unknown engine fails instead of
  guessing a spelling.
- A same-vendor review is reported as a gap (`gap: "same_vendor"`), never as an
  independent review.

### Changed

- The Explorer stays on the cheap `[roles.boss]` runner and plans and reviews in
  their own tabs. `boss session` uses `[roles.boss]` by default and still
  refuses an ACP runner with `acp_session_unsupported`.
- `boss finish` closes the `review-<change>` tab in addition to the apply tab,
  for a base checkout and a worktree finish.
- A stalled prompt is verified against the pane output and the agent state.
  Every submission carries a one-off tag; only a documented `agent_blocked`
  rejection is retried. A stall or timeout without the tag reports
  `prompt_delivery_unknown`, keeps the tab open and is not resent.
- `boss plan start` drops `--selector` and `--agent`; `--runner` replaces them.
  `[jobs]` and `boss job` remain for compatibility and are no longer used by the
  skill for plan or review. The live `boss.toml` stays operator-owned.

### Fixed

- Engine and transport validation now runs before a plan/review tab or
  workspace is created; an unsupported engine or an explicit ACP transport
  starts nothing.
- OpenCode reviews use the `boss-review` profile; the review prompt asks the
  reviewer not to edit code, but the runtime does not enforce a write policy.
- A reused review tab reports the runner and vendor it actually started with
  (sidecar state), refuses a conflicting `--runner`, and never labels an
  unverified reused session independent. A replaced pane/tab or a missing or
  changed session is a visible gap and sends no prompt.
- Review cleanup closes only the tab recorded for the project/change, excludes
  the whole caller tab, and keeps the ownership record when a close fails.
- Prompt delivery is tied to the current submission by a one-off tag; a stall
  or timeout without the tag is ambiguous and is not resent. An unknown
  delivery keeps a native dispatch's tab, worktree, branch and state.
- Review independence uses the apply's confirmed model, the ACP actual model on
  a mismatch, and the reviewer model stored at start; stale or missing model
  identity is an unknown gap.
- A worktree finish excludes the whole verified caller tab and refuses to
  remove a workspace that hosts it; a failed pane listing closes nothing.
- Finish resolves the caller tab once before any close and refuses with
  `caller_tab_unverified`; the recorded-tab fallback never guesses an empty id.
- Manual dispatch reads a `runner:` mission bullet; a fresh generated config
  sets the DeepSeek apply role; the tab fields (`variant`/`model#variant`,
  `agent`, `permission_mode`, `settings`) are documented.
- A custom planning prompt is wrapped in the runtime-owned explore →
  settle → propose envelope; the wrong engine's command is rejected.
- The suite locates the change design in the active or archived directory, and
  the vision charter/main spec now name `[roles]` while the job API keeps
  `[jobs]`.
- The installer is documented as a merged-base step; it is not run from an
  unmerged change worktree.

## 1.6.3

### Fixed

- An ACP apply prompt is back on the OpenSpec CLI workflow
  (`openspec instructions apply --change <change> --json`). An ACP agent does
  not execute the editor-specific `/opsx-apply` recipe, so the slash-command
  prompt from 1.6.1 produced an empty `end_turn` without a single tool call.
  Native and job apply prompts keep the real `/opsx-apply` command.

## 1.6.2

### Fixed

- The skill names the per-tool spelling of the OpenSpec commands: OpenCode
  uses `/opsx-apply`, Claude Code `/opsx:explore` …, and a Herdr-native runner
  takes the command from its `apply` template in `boss.toml`. The previous
  text implied one spelling for every tool.

## 1.6.1

### Changed

- The boss, plan and apply agents run the real OpenSpec commands:
  `/opsx-explore` and `/opsx-propose` in the plan, `/opsx-apply` in the apply,
  and `/opsx-archive`, `/opsx-sync` and `/opsx-update` when the workflow calls
  them. `boss plan start` enforces a prompt that begins with `/opsx-explore`;
  the job and ACP apply prompts begin with `/opsx-apply`. The Explorer keeps
  the direct CLI for status, gates, review and finish.

## 1.6.0

### Added

- A larger change is explored before it is proposed, in the plan subagent:
  `boss plan start` hands over the open questions and the plan agent runs
  `openspec-explore` first, settles them with the operator each with a
  recommendation, and only then writes the change with `openspec-propose`
  (proposal, design, specs and tasks). A larger change touches more than one
  module, adds a surface a user or rider sees, or contains a choice with more
  than one defensible answer; a small, fully specified change goes straight to
  the artifacts and says why nothing is open. The exploration is not committed;
  only what it produced – the change artifacts and the plan commit – lands in
  the repository. The boss skill's Clarify step now covers execution details
  only; design questions go to the plan.

## 1.5.0

### Added

- An additive OpenCode-only job path: `boss job start|status|collect|cancel`
  runs an apply or review as an independent `opencode run` session with a full
  model selector (`provider/model#variant`), a `boss/<change>` worktree, a
  durable job state file, a detached waiter and a wake that continues the boss
  session. No Herdr, ACP supervisor or tab is involved.
- `boss plan start` starts an interactive planning session on the plan selector
  without a worktree and prints its session id.
- `[jobs]` role configuration for `plan`, `boss`, `apply` and multiple review
  roles (`review`, `review-gpt`); each review role keeps its own state, so
  Claude Opus 5 at xhigh and GPT-6.2 Sol at xhigh can review the same commit.
  The review role reports a same-vendor review as a gap.
- The standard DeepSeek runner (`opencode-deepseek`) pins `effort = "max"`, and
  the job apply role uses `deepseek/deepseek-flash#max`.
- Installer support for the `boss-apply`, `boss-review` and `boss-plan` OpenCode
  agent profiles. The review profile denies code edits and allows only
  `reviews/**`.

## 1.4.3

### Added

- The shared RUN procedure runs one independent review on a model of another
  vendor after the Explorer's review and the commit, before `boss finish` and
  any deploy. It is a subagent on the `[model_roles] second_review` model, reads
  the committed diff, artifacts, tests and `AGENTS.md`, writes
  `reviews/<sha>-independent.md` (`# Independent review by <model> - not a
  verdict`) and never edits or commits. A finding goes into `tasks.md` and back
  to the applying agent through `boss retrigger`; the same reviewer session is
  asked again until it reports nothing left. The Explorer commits the review
  file on the apply branch before finish so cleanup does not discard it, names
  the other model in the reply, and reports a same-vendor review as a gap.
- The P5 `## Runner Policy` guidance names the `second_review` role on another
  vendor or records the gap.

## 1.4.2

### Added

- `boss finish --discard` secures the apply branch as
  `park/<change>-<timestamp>`, then removes the worktree, the `boss/<change>`
  branch and the state. A later dispatch of the change starts clean instead of
  continuing on the unmerged branch. It cannot be combined with
  `--keep-worktree` or `--no-merge`.

### Fixed

- `boss doctor --fix` removes an apply state whose worktree directory and
  recorded branch are both gone, and reports it under
  `removed stale apply states`. Previously only `worktree_state` warned and the
  change stayed undispatchable until the state file was removed by hand.
- `boss doctor` never runs `openspec init`. It reports the command instead,
  because init writes project files (`AGENTS.md`, tool config) and must not be
  a side effect of a check.

## 1.4.1

### Fixed

- A fresh worktree dispatch no longer closes the root tab of the workspace it
  just created. Closing the last tab removed the workspace, so the following
  `herdr tab create` failed with `workspace_not_found`; a retried dispatch then
  allocated a new workspace number on every attempt. Stale tabs are cleaned
  only when an apply state already exists, and the workspace is re-resolved
  after a cleanup that may have removed it.
- A trial record stays valid when `<command> --version` prefixes the version
  (`opencode v2.4.1`) while the ACP handshake reported the bare `2.4.1`. The
  comparison now uses the version token instead of the presentation.

## 1.4.0

### Added

- ACP protocol lines are bounded by `BOSS_ACP_LINE_LIMIT` (default
  `67108864`, 64 MiB) at the supervisor and in the doctor probe. A longer line
  is skipped, reported once with its size and reading continues; a skipped
  response ends the turn as `transport_lost` instead of waiting for the timeout.
- A reader that stops now fails the open request, runs its close handler once
  and ends the turn as `transport_lost` with `acp.transport_lost_reason`, even
  while the child keeps running. The wake says whether the child and the reader
  are alive and names `boss retrigger` as the recovery.
- `boss retrigger` after a lost end stops a child that still runs, resumes the
  recorded session when the agent offers `session/load`, otherwise opens a new
  session in the same worktree. Uncommitted files are kept and the command is
  never refused with `turn_active`.
- `boss status` and the stall wake report `acp.child_alive`,
  `acp.reader_alive`, the last activity and its age. `stalled` alone no longer
  reads as a failed apply.
- Doctor: an OpenCode memory plugin in the effective configuration is a warning
  that names the plugin and the per-runner way to leave it out.
- `boss review` prints the executed test count when the output carries one and
  flags `0 tests executed` as an empty gate. The count is `quality.tests.executed`
  with `quality.tests.zero` in JSON.
- The shared run block of the boss and vision skills carries evidence,
  coordination and reporting rules: a gate without an executed count is not run,
  a "nothing changed" claim needs a control that can fail, every test that opens
  a changed screen runs, an undocumented destructive option needs a disposable
  trial, nobody is sent into a resource a running operation uses, and reports
  separate measurement from inference.

### Changed

- `boss finish` cancels the open prompt first, then closes the session and the
  child within `BOSS_ACP_SHUTDOWN_BUDGET_S` (default `15` seconds). It works
  with an unanswered prompt, tolerates an already removed state file and leaves
  no supervisor, socket or heartbeat file behind.

## 1.3.0

### Added

- Model selection: a runner declares `model` (native and ACP) and optional
  `effort`, and every dispatch pins one model. `[models]` records provider,
  billing class (`free`, `metered`, `quota`), per-apply limits, expected ids and
  allowed helper models; `[model_policy]`, `[model_roles]` and
  `[model_providers]` add the unpinned policy, role-to-runner mapping and the
  project's allowed providers.
- Confirmation: the ACP supervisor sets the model, then the effort (category
  `thought_level`), reads both back from the returned configuration and sends no
  prompt until they match. It repeats the check before every prompt and after
  `session/load`. A later `config_option_update` that deviates is a mismatch.
- Native confirmation: after the first answer the waiter reads the model from
  the `claude` transcript (ignoring synthetic entries) or the OpenCode session
  API and records `confirmed`, `mismatch` or `unverifiable`.
- Apply state, dispatch result, `boss status` (text and JSON, single and
  aggregate), wake text and `boss review` carry a `model` object with declared
  and confirmed values, source, provider, billing, cost and tokens. An old
  state reads as `unknown`.
- Cost limits: reported use is summed across prompts; at 80 percent a warning is
  recorded, at the limit the turn is cancelled with `cost_limit` and the boss is
  woken once. Unknown cost stays `unknown`, never zero.
- `boss model list`, `boss model check` (handshake only, no prompt) and
  `boss model trial` (one fixed prompt in an empty temporary directory, only
  with `--confirm-spend` or a charter amount) with regenerated wrappers.
- Doctor: unpinned runners and the mission changes that use them, catalog,
  limit, provider, trial and helper-model checks, and a probe that uses the same
  profile kind a dispatch uses. A non-isolated probe closes and deletes its
  session or reports the one that remains.
- New error codes: `model_unpinned`, `model_uncataloged`, `model_not_offered`,
  `effort_not_offered`, `model_mismatch`, `model_confirmation_late`,
  `model_fallback_configured`, `model_limit_missing`, `model_untried`,
  `provider_not_allowed`, plus the extended `invalid_runner_model`; stop reason
  `cost_limit`.
- Skills: task roles resolve to `runner:` bullets, a second review uses another
  vendor, the charter has a Runner Policy table and the shared RUN block reacts
  to every model error. The boss and vision run blocks stay byte-identical.

### Changed

- A metered model is only dispatched through a transport that confirms before
  the first prompt (ACP); a native metered runner is refused with
  `model_confirmation_late`. A model without a catalog entry, a metered model
  without a limit and a provider not allowed for the project are refused before
  a tab, worktree or state exists. Under `unpinned = "warn"` they start with a
  visible warning instead; `strict` refuses them.
- A runner that declares `model` and also passes `--model`/`--effort` in `args`
  is refused with `invalid_runner_model`; `--fallback-model` is refused with
  `model_fallback_configured`.
- `boss doctor` probes an ACP runner in the user's own profile when
  `isolate = false` (instead of a temporary profile), so a model a dispatch can
  select is not reported as missing.

### Migration

Follow the design's Migration Plan in this order:

1. Answer the open design questions and adjust the specs when an answer differs
   from the recommendation.
2. Install this runtime with `[model_policy] unpinned = "warn"`; nothing that
   runs today stops.
3. Add `[models]`, `[model_roles]` and `[model_providers]`, and move a native
   `--model` from `args` to the runner's `model` field (and `--effort` to
   `effort`).
4. Run `boss doctor` until no unpinned runner is in use, run the authorized
   trials, then switch to `unpinned = "strict"`.

Rollback: set `warn` or remove the new tables; old states and missions stay
readable.

## 1.2.0

### Added

- The ACP runner transport (`start = "acp"`): `boss dispatch` starts the
  detached `boss-acp` supervisor, which owns a `<command> acp` child and drives
  the session (`initialize`, `session/new`, `session/prompt`, `session/cancel`,
  `session/load`, `session/close`). It applies the configured model and mode,
  enforces the deny/ask permission policy, records a pending permission and a
  `blocked` state, streams `session/update` into a JSONL transcript, treats the
  prompt response as the turn boundary, and wakes the boss through the same
  inbox/event path as the native waiter.
- `boss answer` selects an offered ACP permission option, `boss interrupt`
  sends `session/cancel` (with a bounded `cancel_unconfirmed` result), and
  `boss resume` reloads a crashed session when the agent advertises
  `session/load`.
- `boss doctor` validates a configured ACP runner with a real handshake and
  names the offered models and modes.
- The ACP apply prompt is CLI-based (`openspec instructions apply --change
  <change> --json`) and never assumes a slash command.
- A fake ACP agent in the regression suite covers dispatch, permissions,
  cancel, resume, slots, locks, doctor and the end-to-end workflow without a
  model or network.

### Changed

- Apply state gains a `transport` field (`herdr` for old and native applies)
  and an `acp` object; old state files stay readable.
- The runner start path is shared by dispatch, retrigger and session.

## 1.1.1

### Fixed

- The integration test (`[tests]` in the config, `merge_test` in the review)
  was skipped on macOS, where `timeout(1)` does not exist (coreutils installs it
  as `gtimeout`). The runtime now runs it through `run_with_deadline`, which
  uses `timeout`/`gtimeout` when present and a watchdog subshell otherwise, so
  the result is no longer a silent `not_run` on macOS.
- The regression suite failed on macOS: it called `timeout` directly and made a
  dummy waiter with `exec -a` (bash 4). It now uses the runtime's
  `run_with_deadline` through a `deadline` stub and a real script named
  `boss-waiter`, so the checks run on bash 3.2 as well.
- A project reached through a symlink was treated as a different project: the
  caller identity check compared the path a pane reports (as opened) with the
  physical path the process sees, and refused with `caller_pane_mismatch`. On
  macOS every TMPDIR is such a case, because `/var` and `/tmp` are symlinks.
  `boss_cwd_related` resolves both sides now, and the suite creates its TMP
  physically so its state-file arithmetic matches the runtime.

## 1.1.0

Correctness and hardening pass over the runtime, driven by a review of the
three checkouts (`openspec-herdr`, `boss-mode`, this one).

### Fixed

- A usage error produced invalid JSON when the offending argument contained a
  quote (`usage_error` now builds its output with jq, with an escaped fallback).
- `ensure_config` reported "generated config" even when the write failed; it now
  fails with `config_write` and removes the half-written file.
- The state file was updated read-modify-write without serialization; the
  waiter, `retrigger`, `finish` and `park` could drop each other's fields. All
  state writes now take a per-apply lock.
- Two bosses could pass the "already running" check and start the same change
  twice; dispatch is now serialized per change (`dispatch_busy`).
- `waiter_alive` matched any process whose arguments contained `boss-waiter`;
  it now matches the executable name.
- `now_ms` had one-second resolution even where the platform offers
  milliseconds.
- The OpenCode unknown-version warning test asserted on stderr, which the
  runtime no longer writes to.

### Added

- `boss --version` prints the runtime version and the commit it came from
  (`-dirty` for a checkout with uncommitted runtime changes).
- Deny policy: `BOSS_POLICY_DENY_DEFAULT` and `[runners.<name>] deny = [...]`.
  Claude runners get `--disallowedTools`; OpenCode runners are verified against
  their effective permission rules. Every dispatch result carries a `policy`
  object, `boss doctor` reports a `policy` check, and the run procedure says how
  to react. The boss session itself is exempt - its charter may grant a
  force-push of its own branch.
- `scripts/gen-commands.sh` generates the 34 command wrappers from
  `commands/commands.tsv`; `--check` fails on drift.
- `scripts/runtime-manifest.sh` records and verifies the vendored runtime hashes
  (`runtime/MANIFEST.sha256`).
- `scripts/check-generated.sh` fails when the OpenSpec instruction files are not
  what `openspec update` would write.
- CI: syntax, shellcheck, manifest, generator drift, and the regression suite on
  Linux and macOS (bash 3.2).

### Changed

- `bin/boss` is split into command modules (`boss-apply.sh`, `boss-status.sh`,
  `boss-review.sh`, `boss-run.sh`, `boss-doctor.sh`, `boss-mission.sh`); the
  worktree checks of `doctor` moved into their own function.
- The installer writes `.boss-runtime-commit` and `.boss-runtime-origin`, warns
  when it replaces a runtime it did not install, and installs the new modules.
- The regression suite writes runtime logs to a file instead of the test output,
  and works without GNU `sha1sum` (macOS). It also covers the installer's
  runtime file list, the `.boss-runtime-commit`/`.boss-runtime-origin` stamps,
  the "replacing the boss runtime" warning and the `--version` output of an
  installed copy.
- README: trust model, repository layout, language policy. `runtime/VENDOR.md`
  lists the local changes and how to update the snapshot.
- The skills' `metadata.version` is 1.1.0; the stale `embeddedFrom` date is
  replaced by a pointer to the shared run block.
