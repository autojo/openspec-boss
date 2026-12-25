# boss-autonomous-loop Specification

## Purpose

Defines the single autonomous boss loop: a durable goal and visible queue,
one active OpenSpec change at a time, native harness worker tabs, test and optional
review gates, archiving, and crash-recoverable stop/resume behavior.

## Requirements

### Requirement: Goal and visible queue

The boss SHALL keep an optional short goal and a visible change queue for the
project. Operator-supplied items SHALL take priority over changes derived from
the goal, and each entry SHALL show its origin and MAY carry a short scope.
When the queue runs low and a goal exists, the boss SHALL derive further small
changes, record them visibly, and continue without an approval gate until the
operator stops it.

#### Scenario: Backlog has priority

- **WHEN** the operator puts an item in the queue and a goal also exists
- **THEN** the boss picks the queued item before deriving any new change

#### Scenario: Goal derives the next change

- **WHEN** the queue is empty or running low and a goal is present
- **THEN** the boss records small derived changes with name, scope and origin visibly in the queue and starts the next one

#### Scenario: No approval gate

- **WHEN** the boss has a valid next change
- **THEN** it starts the change without waiting for operator confirmation

### Requirement: One active change at a time

The boss SHALL work on at most the allowed number of active changes per
project, each on its own `boss/<change>` branch. The default SHALL be one
active change, built in the project checkout, with only the planning of the
next change running ahead. With a higher limit, changes SHALL be built in
separate worktrees as defined in `boss-parallel-work`.

#### Scenario: Serial lifecycle

- **WHEN** the limit is one and one change is active
- **THEN** no second change is applied until the active change is archived, parked or stopped, while the next one may already be planned

#### Scenario: Project checkout on a change branch

- **WHEN** an apply starts while the limit is one
- **THEN** it runs in the project checkout on a `boss/<change>` branch, without creating a worktree

#### Scenario: Several active changes

- **WHEN** the limit is two and two unrelated changes are ready
- **THEN** both are applied at the same time in their own worktrees

### Requirement: Per-change exploration

Before applying a change, the boss SHALL explore it in the current project
context, settle its open questions and then create or update its proposal,
specs, design and tasks in a separate propose turn. A change that is already
complete and valid SHALL be used as it is. The boss SHALL NOT require or create
a global `vision.md`, milestone plan or mission document.

#### Scenario: Fresh exploration per change

- **WHEN** the boss starts a change from the queue or goal whose artifacts are not complete
- **THEN** it runs an exploration for that change, settles the questions and writes its OpenSpec artifacts before apply starts

#### Scenario: No vision master plan

- **WHEN** a change runs
- **THEN** it does not read or require `openspec/vision.md` or milestone phases

### Requirement: Native Herdr worker tabs

Codex, Claude Code and OpenCode SHALL each run as a native Herdr tab. The
runtime SHALL NOT use ACP or an ACP supervisor. Model verification for a runner
SHALL happen after the first answer from the harness session record or API,
and SHALL NOT be reported as confirmed without a readable record.

#### Scenario: Native worker start

- **WHEN** the boss starts an apply or review worker for a supported harness
- **THEN** the worker runs in a native Herdr tab for that harness with no ACP supervisor

#### Scenario: Missing record

- **WHEN** the worker session record cannot be read after the first answer
- **THEN** the model status is `unverifiable`, not `confirmed`

### Requirement: Test gate before archive

The boss SHALL run the project's configured tests for every change and SHALL
NOT archive a change unless the test gate passes with at least one executed
test. A failing or zero-test gate SHALL return to the applying worker with the
log or failure summary instead of archiving.

#### Scenario: Green test gate

- **WHEN** the configured tests pass with a positive test count
- **THEN** the change may proceed to review or archive

#### Scenario: Red test gate

- **WHEN** the configured tests fail
- **THEN** the boss keeps the change active, gives the failure to the applying worker, and does not archive it

#### Scenario: No tests executed

- **WHEN** the test command exits zero without executing tests or without a count
- **THEN** the boss treats the gate as not passed

### Requirement: Optional independent review

When the project configuration defines a review runner, the boss SHALL run an
independent review of the committed change after green tests and before
archive. Review findings SHALL go back to the applying worker and the review
SHALL repeat until it is clean, only cosmetic findings remain after the normal
rounds, or the configured review limit is reached. When no review runner is
configured, green tests SHALL be sufficient to archive.

#### Scenario: Configured review finds an issue

- **WHEN** a configured review runner reports a finding
- **THEN** the finding is sent to the applying worker and the change is reviewed again after the fix

#### Scenario: Review omitted

- **WHEN** the project has no configured review runner and tests are green
- **THEN** the boss proceeds to archive without an independent review

#### Scenario: Only cosmetic findings remain

- **WHEN** a review after the normal rounds reports only cosmetic findings
- **THEN** the boss notes them in the summary and proceeds to archive

### Requirement: Archive and continuity

After the gates pass, the boss SHALL commit the work, archive the change,
update the visible queue and journal, and report a short status before starting
the next change. The loop SHALL continue until the operator stops it or no
concrete next change can be derived.

#### Scenario: Continue after archive

- **WHEN** a change is archived successfully
- **THEN** the boss updates queue and journal and proceeds to the next change without waiting for approval

#### Scenario: Nothing left to derive

- **WHEN** the queue is empty and no concrete next change can be derived from the goal
- **THEN** the boss reports that state and waits for operator input or stop

### Requirement: Stop and crash recovery

The boss SHALL persist phase, branch, worktree, worker and last result of every
active change in a small project-local state directory so a restart resumes the
active changes instead of creating duplicates. The operator SHALL be able to
stop the loop or a single change at any time, and a stopped or restarted boss
SHALL remain inspectable through queue, status and journal.

#### Scenario: Resume after crash

- **WHEN** the boss process dies while a change is active and starts again
- **THEN** it reads the persisted state and resumes that change at its recorded phase

#### Scenario: Operator stop

- **WHEN** the operator sends the stop instruction
- **THEN** the boss stops starting new work and records the paused state and active change

#### Scenario: Restart with several changes

- **WHEN** the boss restarts while two changes are active
- **THEN** both resume at their recorded phase in their own worktree

#### Scenario: Stop a single change

- **WHEN** the operator stops one of two active changes
- **THEN** that change is held with its work kept and the other continues

### Requirement: Quota-aware waiting and automatic resume

When quota gating blocks a worker start or a post-turn check, `boss run` SHALL
wait inside the same run until the blocking quota resets, checking for an
operator stop while waiting, and SHALL then continue the same active change and
phase or the next queued change. It SHALL NOT require a manual `boss resume`
for a quota reset and SHALL NOT create a duplicate change.

#### Scenario: Active change interrupted by quota resumes

- **WHEN** an active change is paused in `waiting_quota` during explore, apply or review
- **THEN** after the blocking quota resets `boss run` continues the same branch, change and phase automatically

#### Scenario: Queued change blocked by quota starts later

- **WHEN** the next queued change could not start because quota was blocked
- **THEN** after reset `boss run` starts that same queued change without losing its queue position

#### Scenario: Stop during a quota wait

- **WHEN** the operator requests `boss stop` while `boss run` is waiting for quota
- **THEN** the run stops at the next check interval and leaves the waiting state inspectable

#### Scenario: Restart during a quota wait

- **WHEN** the boss process dies or the machine restarts while waiting for quota
- **THEN** the next `boss run` reads the persisted waiting state and resumes waiting or continues after the recorded reset time

#### Scenario: No duplicate work while waiting

- **WHEN** quota is blocked before a change or phase starts
- **THEN** the loop does not create a second branch, worker tab or duplicate active change

### Requirement: OpenCode worker settlement and prompt delivery

The runtime SHALL record an OpenCode worker's OpenCode session id, backfill it
when a reused worker lacks one, and wait on that session's timing record before
advancing past a worker turn. Herdr's `idle` status alone SHALL NOT count as
settled for an OpenCode worker, and an `agent_prompt_stalled` response SHALL be
retried or verified by delivery tag or session activity before it is reported
as `prompt_failed`.

#### Scenario: Session id is backfilled

- **WHEN** a reused OpenCode worker has no recorded session id but the OpenCode
  session list shows its session for the project directory
- **THEN** the runtime stores the session id and uses the session timing API
  for the turn instead of the Herdr fallback

#### Scenario: Turn settles before the test gate

- **WHEN** an OpenCode apply worker is still editing or running tests
- **THEN** the boss waits for that session turn to finish before it starts the
  test gate or sends the next prompt

#### Scenario: Stalled prompt response is verified

- **WHEN** Herdr returns `agent_prompt_stalled` for an OpenCode prompt
- **THEN** the runtime accepts the prompt only after the delivery tag is
  visible or the session turn advances within the grace period, and otherwise
  pauses with `prompt_failed` after finishing the ownership snapshot

#### Scenario: Session cannot be resolved

- **WHEN** a real OpenCode worker turn cannot be bound to a readable session
  and no safe settle signal exists
- **THEN** the boss pauses with a named result instead of advancing to the
  next phase while the worker may still be running

### Requirement: Worker ownership follows the settled turn

The ownership snapshot for a worker turn SHALL be finished only after the
worker has actually settled, so edits made during that turn are recorded in
the active change's owned paths and fingerprints. A failed prompt or settle
SHALL finish the snapshot before pausing.

#### Scenario: Late worker edits stay owned

- **WHEN** an apply worker edits files after a prompt was accepted and before
  it settles
- **THEN** `state_finish_worker_turn` records those paths as owned and a later
  resume does not pause with `dirty_workspace` for them

#### Scenario: Prompt failure preserves ownership

- **WHEN** prompt delivery fails after the turn baseline was recorded
- **THEN** the runtime finishes the worker turn before pausing with
  `prompt_failed`

### Requirement: Worker model and session state are role-scoped

Model verification and session updates SHALL update the record of the worker
role that ran the turn. They SHALL NOT overwrite another role's worker record
or point `.worker` at one role while storing another role's model or session.

#### Scenario: Apply verification leaves review intact

- **WHEN** an apply prompt finishes and model verification runs
- **THEN** the apply worker's model/session is updated and the recorded review
  worker model, session and role remain unchanged

### Requirement: Resumable test-fix budget

The test-fix budget SHALL count consecutive failed test-fix attempts within the
current budget window. It SHALL reset after a green test gate, a commit, a new
change or an escalation step. When the limit is reached and the ladder has a
further step, the boss SHALL take that step. Otherwise it SHALL pause with
`tests_failed` before sending another fix prompt, preserving the failure and
the workspace.

#### Scenario: Green gate resets the counter

- **WHEN** a change previously failed the gate, then a fix attempt makes the
  gate green
- **THEN** the test-fix counter is reset so a later failure starts a fresh budget

#### Scenario: Limit pauses before another fix

- **WHEN** consecutive failed test-fix attempts reach the effective limit and no further escalation step is available
- **THEN** the boss pauses with `tests_failed` without sending another fix prompt

#### Scenario: Limit leads to an escalation step

- **WHEN** consecutive failed test-fix attempts reach the effective limit and the ladder has a further step
- **THEN** the boss raises the effort or hands over as defined for a stuck change and starts a fresh window

#### Scenario: Resume continues a test-fix pause

- **WHEN** the operator resumes a loop paused with `tests_failed`
- **THEN** the boss starts a fresh budget window and sends the stored test
  failure to the apply worker instead of re-running the gate and pausing again
  with an exhausted counter

### Requirement: Resumable review rounds

Review rounds SHALL be counted per reviewed commit and budget window, not per
review invocation on the same commit. When a review reports findings at the
limit, the boss SHALL retain those findings and pause with `review_findings`
without losing the pending fix work. An explicit resume SHALL deliver the
stored findings to the apply worker under a fresh budget window rather than
re-reviewing the same commit and pausing again immediately.

#### Scenario: Same commit is not counted twice

- **WHEN** a review of a commit is repeated without a new commit
- **THEN** it does not consume another review round or trigger an immediate
  limit pause on resume

#### Scenario: Findings at the limit are preserved

- **WHEN** the review limit is reached with findings
- **THEN** the boss records the findings and pauses with `review_findings`

#### Scenario: Resume delivers pending findings

- **WHEN** the operator resumes a loop paused with `review_findings`
- **THEN** the apply worker receives the stored findings under a fresh budget
  window and the loop continues to test, commit and review

#### Scenario: Review limit still stops repeated findings

- **WHEN** finding rounds in the current window reach the effective review
  limit again after a resume
- **THEN** the boss pauses again with `review_findings`

### Requirement: Budget stops report limits and window counters

Journal, status and `boss run --json` output SHALL report the effective
test-fix and review limits and the current window counters so an operator can
tell an intended hard stop from a runtime failure.

#### Scenario: Budget stop is visible

- **WHEN** the boss pauses with `tests_failed` or `review_findings`
- **THEN** the journal and status name the effective limit that was reached
  and the counter value

### Requirement: Operator request on actionable pauses

When the loop pauses on an operator-actionable stop, the runtime SHALL persist one pending request per change in project state and show it in the journal, `boss status`, `boss request` and `boss run` output. The request SHALL carry id, stop kind, active change, phase, reason, stop-specific context and choices. Quota waits, operator stops, `no_next_change` and normal autonomous work SHALL NOT create a request.

#### Scenario: Budget pause creates a request

- **WHEN** the test-fix or review budget window is exhausted and the loop pauses
- **THEN** state records a pending operator request naming the stop kind, active change, phase, reached window counter and effective limit, and the journal and run output show the request id and choices

#### Scenario: Non-budget actionable stop creates a request

- **WHEN** the loop pauses with `dirty_workspace`, `model_mismatch`, `prompt_failed`, `worker_settle_unavailable`, `standstill`, `dialog_open`, `crashed`, `archive_failed`, `artifacts_missing`, `review_unverifiable` or `snapshot_error`
- **THEN** state records a pending operator request with the stop context and tailored choices

#### Scenario: Non-actionable states create no request

- **WHEN** the loop waits for quota, honours `boss stop`, reports `no_next_change`, or advances normal explore/apply/test/review/archive work
- **THEN** no operator request is created

#### Scenario: Repeated status does not duplicate the request

- **WHEN** an actionable stop is already pending and status or request views are read
- **THEN** the same request id and choices remain and no second request is created

#### Scenario: Requests of two changes

- **WHEN** two active changes each pause on an actionable stop
- **THEN** each has its own request with its own id, and answering one does not affect the other

### Requirement: Tailored operator request choices

A budget-pause request SHALL offer `continue` (fresh window at configured limits), `continue-extra` with a positive `--extra-rounds` value (extra rounds for this occurrence) and `inspect` (stay paused). Other actionable requests SHALL offer `retry` and `inspect`. Each choice SHALL include a stop-specific description, and the request SHALL name the `boss answer` command and that `boss resume` consumes it.

#### Scenario: Test-fix budget choices

- **WHEN** the operator views a `tests_failed` request
- **THEN** the choices are `continue`, `continue-extra` with `--extra-rounds <n>` and `inspect`, and the request names the configured and reached limits

#### Scenario: Review budget choices

- **WHEN** the operator views a `review_findings` request
- **THEN** the choices are `continue`, `continue-extra` with `--extra-rounds <n>` and `inspect`, and the request names the configured and reached review limits

#### Scenario: Dirty workspace choices

- **WHEN** the operator views a `dirty_workspace` request
- **THEN** the choices are `retry` after cleaning or committing the listed unrelated paths and `inspect`, and the request includes the dirty paths

#### Scenario: Model mismatch and prompt failure choices

- **WHEN** the operator views a `model_mismatch`, `prompt_failed` or worker-settle request
- **THEN** the choices are `retry` after fixing the cause and `inspect`, and the request includes the stop reason and phase

### Requirement: Per-occurrence budget continuation

A budget answer SHALL affect only that occurrence and SHALL NOT modify `boss.toml`, environment variables, another project or a later change. `continue` SHALL clear any override and reset the window to configured limits; `continue-extra --extra-rounds <n>` SHALL keep the counter and grant exactly `n` more rounds in this window. Overrides SHALL expire with the window and status, journal and run JSON SHALL report base, extra and effective limits.

#### Scenario: Continue starts a fresh configured window

- **WHEN** the operator answers a `tests_failed` or `review_findings` request with `continue`
- **THEN** the relevant window counter resets, any per-occurrence extra is cleared, the effective limit equals the configured limit, and the stored test failure or findings are dispatched without re-running the gate or review

#### Scenario: Continue-extra adds rounds for this window

- **WHEN** the operator answers a budget request with `continue-extra --extra-rounds 2` while the configured limit is 3 and the window reached 3
- **THEN** the window continues with effective limit 5 without resetting its counter or editing `boss.toml`, the stored pending fix is dispatched, and status and journal report base 3, extra 2, effective 5 and the request id

#### Scenario: Extra budget expires with the window

- **WHEN** a window with a per-occurrence extra ends or reaches its effective limit again
- **THEN** the extra is cleared, no later window or change inherits it, and a new budget pause creates a request based on the configured limits

#### Scenario: Config stays operator-owned

- **WHEN** any operator request is answered with any choice
- **THEN** the project `boss.toml` is unchanged and environment overrides only apply to the process that sets them

### Requirement: Pending request resume, stop and restart semantics

A pending request SHALL persist across restart. Plain `boss run` SHALL do no work for a change with an unresolved request and, when no other change can continue, return paused with outcome `pending_operator_request` and the open requests. Explicit `boss resume` SHALL consume the decision or record the stop's default (`continue` for budget, `retry` otherwise). `boss stop` SHALL cancel a pending request without starting work. Request ids SHALL be idempotent across restart.

#### Scenario: Plain run surfaces the pending request

- **WHEN** `boss run` starts while an unanswered or answered-but-unconsumed request is pending and no other change can continue
- **THEN** it changes no work state, runs no gate or worker and returns paused with outcome `pending_operator_request` and the pending request

#### Scenario: Resume consumes an answered budget decision

- **WHEN** the operator runs `boss resume` after answering `continue` or `continue-extra`
- **THEN** the pending request is cleared with its decision recorded, the stored pending fix is dispatched under the resolved window, and the loop continues or asks again if the window is exhausted again

#### Scenario: Resume consumes an answered retry or inspect

- **WHEN** the operator runs `boss resume` after answering `retry` on a non-budget stop
- **THEN** the pending request is cleared and the paused phase retries; when the answer is `inspect`, the loop stays paused with outcome `operator_inspect`

#### Scenario: Explicit resume preserves old default behaviour

- **WHEN** the operator runs `boss resume` on a pending unanswered budget request
- **THEN** the runtime records source `resume` with choice `continue`, starts a fresh configured window and dispatches the stored fix as before, without requiring a separate `boss answer`

#### Scenario: Stop cancels the request

- **WHEN** the operator runs `boss stop` while a request is pending
- **THEN** the request is cleared or marked cancelled with the stop recorded, the active change and paused state remain inspectable, and no work starts

#### Scenario: Restart keeps one request

- **WHEN** the boss process exits or restarts after a request was created or answered
- **THEN** the same request id, choices and answer remain available, no duplicate request is created, and a stale answer id does not apply to a newer request

### Requirement: Worker reuse follows current runner configuration

When reusing an existing worker tab, the runtime SHALL compare the stored
worker runner configuration with the runner currently in effect for the change.
It SHALL reuse the tab only when kind, model, effort, variant, agent, profile,
args, env and role-relevant native settings are unchanged. When only the effort
differs, it SHALL continue the same session with the new effort. Otherwise it
SHALL close the stale tab and start a fresh worker tab for the current runner.

#### Scenario: Changed runner configuration restarts the tab

- **WHEN** `boss.toml` changes the model, args, env or another native runner setting except the effort for a live worker's role
- **THEN** the next worker turn closes the stale tab and starts a new tab with the current runner configuration before prompting

#### Scenario: Changed effort keeps the session

- **WHEN** only the effort in effect differs from that of the live worker
- **THEN** the same session continues with the new effort, even if the harness process has to be restarted for it

#### Scenario: Unchanged runner reuses the tab

- **WHEN** the stored worker runner configuration matches the current project runner definition
- **THEN** the existing live tab is reused without creating a duplicate worker

### Requirement: Transient worker startup retries before pausing

Worker tab start and readiness failures such as `agent_pane_busy`, a Herdr
`agent_not_ready` result or a readiness-status timeout SHALL be cleaned up and
retried a bounded number of times with backoff before the turn surfaces
`prompt_failed` and any operator request. No prompt SHALL be sent to a tab
whose start did not become ready.

#### Scenario: Readiness timeout succeeds on retry

- **WHEN** the first worker tab readiness wait times out but a later attempt becomes ready
- **THEN** the failed tab is closed, the retry starts a fresh tab, the prompt is sent once to the ready worker, and the loop continues without a prompt failure

#### Scenario: All startup attempts fail

- **WHEN** every bounded worker startup attempt fails
- **THEN** the runtime reports the final `agent_not_ready` cause, sends no prompt, and follows the existing `prompt_failed`/operator-request pause path

### Requirement: Manual dispatch is distinct from supervised operation

`boss dispatch` SHALL remain a one-shot manual apply start that does not by
itself run tests, commit, review, archive, or supervise later phases. Its
output and documentation SHALL make the manual state explicit and name
`boss supervise` or `boss run` as the autonomous entry points.

#### Scenario: Dispatch output marks manual start

- **WHEN** the operator runs `boss dispatch <change>`
- **THEN** the result reports that the apply start is manual/unsupervised and does not claim a persistent boss loop is running

#### Scenario: Documentation directs persistent operation

- **WHEN** the boss skill or README describes autonomous long-running operation
- **THEN** it directs the operator to `boss supervise` (or a foreground `boss run` when a one-shot loop is desired) rather than implying `boss dispatch` stays alive

### Requirement: Stalled Codex prompt model-drift diagnosis

When a Codex prompt submission returns `agent_prompt_stalled` or a timeout, the
runtime SHALL compare the bound Codex session's actual model with the declared
runner model before reporting a prompt failure. If the model drifted, the loop
SHALL pause with `model_mismatch` and an operator request naming the declared
and actual model, SHALL NOT resend the prompt, and SHALL record the pane
evidence in journal and supervisor diagnostics.

#### Scenario: Stalled prompt after a model switch

- **WHEN** Herdr reports `agent_prompt_stalled` for a Codex prompt and the
  bound session now records a different model than the declared runner model
- **THEN** the loop pauses with `model_mismatch`, creates an operator request
  containing the declared and actual model, records the delivery error and pane
  evidence, and sends no second prompt

#### Scenario: Stalled prompt with the declared model

- **WHEN** Herdr reports `agent_prompt_stalled` for a Codex prompt and the
  session model still matches the declared runner model
- **THEN** the loop pauses with `prompt_failed` as before and sends no second
  prompt

#### Scenario: Unverifiable session model stays a prompt failure

- **WHEN** a stalled Codex prompt has no readable session model record
- **THEN** the runtime does not invent a model mismatch and follows the
  existing `prompt_failed` operator-request path

### Requirement: Claude Code OpenSpec command spellings

For `kind = "claude"`, runtime apply templates, explore prompts and plan prompts SHALL use `/openspec-apply-change`, `/openspec-explore` and `/openspec-propose`. Claude prompts SHALL reject `/opsx:` spellings, and Codex spellings SHALL remain unchanged.

#### Scenario: Claude default apply template

- **WHEN** the runtime resolves a default apply template for a Claude runner without a configured `apply` value
- **THEN** the template is `/openspec-apply-change {change}`

#### Scenario: Claude explore and propose prompt

- **WHEN** the runtime composes the planning prompts for a Claude runner
- **THEN** the explore prompt begins with `/openspec-explore` and the propose prompt begins with `/openspec-propose`

#### Scenario: Wrong Claude spelling rejected

- **WHEN** a Claude plan prompt begins with `/opsx:explore` or `/opsx:propose`
- **THEN** plan start fails with `plan_prompt_engine` and starts no worker

#### Scenario: Other engine spellings unchanged

- **WHEN** the runtime resolves Codex apply, explore or propose spellings
- **THEN** it keeps `$openspec-*` for Codex as before

### Requirement: Queue entry runner overrides

Queue entries SHALL support optional per-change `plan`, `apply` and `review` runner overrides carried visibly on the queue line, for example `- [ ] change — pending [apply=claude-core]`. `boss queue add` SHALL accept `--plan`, `--apply` and `--review`, and `boss queue set` SHALL preserve existing overrides and allow changing or clearing them without rewriting unrelated text.

#### Scenario: Queue add records overrides visibly

- **WHEN** the operator runs `boss queue add example-change --apply claude-core`
- **THEN** the queue line for `example-change` contains an `apply=claude-core` override and lists `claude-core` in `boss queue --json`

#### Scenario: Status update preserves overrides

- **WHEN** `boss queue set` changes an entry with role overrides from pending to active or done
- **THEN** the entry's role overrides remain intact on the rewritten line

#### Scenario: Manual queue annotation is parsed

- **WHEN** an operator writes `[plan=claude apply=claude-core review=claude]` at the end of a queue entry
- **THEN** the runtime parses those role overrides while keeping the change name and status unchanged

#### Scenario: Clear an override

- **WHEN** the operator clears an override with `boss queue set <change> --apply none` for a pending change
- **THEN** the apply override is removed and the role falls back to the project default
- **AND** an already running change keeps its snapshotted runner until archive or a new change

### Requirement: Runner override precedence and snapshot

Effective role resolution SHALL use precedence explicit CLI `--runner` > active change queue override > level of the change > project `[roles]` default. When a change starts, the runtime SHALL snapshot its overrides and its ladder into project state and use that snapshot for later phases and resumes even if the queue entry or configuration changes. Only a recorded escalation step SHALL change the effective runner or effort of a running change.

#### Scenario: Queue override beats project default

- **WHEN** `boss.toml` sets `roles.apply = "opencode"` and the active queue entry sets `apply=claude-core`
- **THEN** the apply phase uses the `claude-core` runner

#### Scenario: Explicit CLI runner beats queue override

- **WHEN** the operator starts a run with explicit `--runner opencode` while the queue entry sets `apply=claude-core`
- **THEN** apply uses `opencode` for that invocation

#### Scenario: Running change keeps snapshot

- **WHEN** the queue entry is edited or removed after the change has started
- **THEN** subsequent phases and resumes use the runner overrides snapshotted in state at change start

#### Scenario: Fixed runner is not escalated to another runner

- **WHEN** a queue entry or the CLI names a runner explicitly for apply
- **THEN** the ladder of that change contains only the steps that use this runner, and at its end the chat session is asked

### Requirement: Runner override validation and visibility

The runtime SHALL validate every role override runner name against `[runners]` before starting work and SHALL report the effective runner per role in journal, `boss status` and `boss run --json`. An unknown runner SHALL fail with a named configuration error without starting a worker.

#### Scenario: Unknown override runner fails early

- **WHEN** a queue entry names `apply=missing-runner`
- **THEN** the runtime fails with `unknown_runner` naming `missing-runner` and starts no branch, tab or worker for that change

#### Scenario: Status shows effective runners

- **WHEN** a change runs with plan, apply or review overrides
- **THEN** status and run JSON show the effective runner for each role and the journal records the runner chosen at each phase start

### Requirement: Bounded artifact guard before artifacts_missing

After a plan worker settles, if required artifacts are not yet present, the runtime SHALL check worker activity and allow a bounded stabilization window while activity or artifact writes continue. It SHALL pause with `artifacts_missing` only after the worker is genuinely quiet and artifacts remain incomplete or missing, and a worker that stops making progress SHALL end the guard with the outcome `standstill`.

#### Scenario: Late artifacts avoid premature pause

- **WHEN** a Codex plan worker settles early but writes the required artifacts during the bounded guard window, including after a quiet gap longer than the quiet window
- **THEN** the runtime waits for the artifacts, records that exploration completed, and advances to apply without creating `artifacts_missing`

#### Scenario: Genuinely missing artifacts still pause

- **WHEN** the plan worker is quiet after the bounded guard and required artifacts are still incomplete or missing
- **THEN** the runtime pauses with `artifacts_missing` and creates the existing operator request with the artifact evidence

#### Scenario: Active worker extends the guard only within bounds

- **WHEN** the plan worker remains active or keeps writing during the stabilization window
- **THEN** the runtime keeps waiting as long as progress is visible and never creates an artifact-missing request while the worker is still active

#### Scenario: Stuck worker reaches timeout

- **WHEN** the worker neither ends its turn nor makes progress for the configured standstill time
- **THEN** the outcome is `standstill`, and the worker, its evidence and the active change are preserved

### Requirement: OpenCode settlement reads complete message history

The runtime SHALL read enough OpenCode session message history to find the delivered prompt and its post-delivery idle marker, using the API page limit and cursor pagination instead of only the newest 50 messages. Delivery evidence that is older than one page SHALL NOT be reported as missing while the prompt is still present in the session history.

#### Scenario: Prompt older than the first page is found

- **WHEN** a long OpenCode session has more than 50 messages and the delivered user prompt is older than the newest page
- **THEN** settlement still sees the delivered prompt and the later idle marker and settles the turn without waiting for timeout

#### Scenario: History needs more than one full page

- **WHEN** the OpenCode session has more than 200 messages and the prompt or idle marker lies on an earlier cursor page
- **THEN** the runtime follows pagination until the relevant turn evidence is found and settles normally

#### Scenario: Short session behavior is unchanged

- **WHEN** the prompt and idle marker are visible in a short session history
- **THEN** settlement behaves as before without extra waiting

### Requirement: Completed OpenCode session fallback evidence

When the delivered prompt cannot be proven from message history, the runtime SHALL settle the turn only if the bound session reports a terminal succeeded idle after the prompt start, is inactive and owns zero running jobs, and SHALL record fallback evidence in `settle_diagnostic` and journal. Busy, job-owning, pre-prompt-idle or unreadable sessions SHALL NOT use this fallback.

#### Scenario: Succeeded idle session settles despite missing tag

- **WHEN** a bound OpenCode session has `outcome: succeeded`, `active: false`, zero running jobs and an idle timestamp at or after the prompt start, but the delivery tag is unavailable
- **THEN** the runtime settles the turn with recorded fallback evidence instead of waiting until a standstill is reported

#### Scenario: Active or job-owning session does not settle

- **WHEN** the session is active or owns a running background job
- **THEN** the fallback does not settle the turn and the existing wait behavior continues

#### Scenario: Pre-prompt idle is not evidence

- **WHEN** the session reports a succeeded idle timestamp older than the prompt start
- **THEN** the fallback does not settle the current turn

#### Scenario: Unreadable session evidence stays fail-closed

- **WHEN** session detail, active state or job evidence is unreadable
- **THEN** the runtime retries the read and, if it keeps failing for the configured time, stops with the unreadable source named rather than fabricating settlement

### Requirement: Live OpenCode settle diagnostics

While waiting for an OpenCode worker to settle, the runtime SHALL publish a live `settle_diagnostic` in project state and expose it through status with delivered flag, message count/pages, active state, running jobs, session idle/outcome and elapsed wait where available. The diagnostic SHALL be cleared after normal settlement and SHALL explain a long wait before a standstill is reported.

#### Scenario: Long wait shows live evidence

- **WHEN** an OpenCode apply worker has been idle and succeeded but settlement is still waiting
- **THEN** `boss status` and state show a non-empty settle diagnostic with delivered=false, message/history counts, idle/outcome, active and jobs evidence

#### Scenario: Diagnostic is visible before timeout

- **WHEN** the settle wait is still in progress
- **THEN** the diagnostic is updated boundedly and appears in text/JSON status without waiting for a standstill or pause request, and adds no journal line per update

#### Scenario: Successful settlement clears the wait diagnostic

- **WHEN** the turn settles through delivery evidence or the terminal-session fallback
- **THEN** the active wait diagnostic is cleared or marked settled so stale wait evidence does not remain in status

### Requirement: OpenCode prompt model and effort pin

Before sending any prompt to an OpenCode worker, the runtime SHALL verify the session's live model and effort variant against the declared runner (`providerID/id` and `variant`/`effort`). When a reused session has drifted, the runtime SHALL restore the declared pin before delivery and SHALL NOT deliver a prompt at the wrong effort; unpinned runners remain unverifiable.

#### Scenario: Reused session reset to default is re-pinned

- **WHEN** an OpenCode apply session previously running `max` has drifted to variant `default` after a restart and receives a test-fix or review-fix prompt
- **THEN** Boss restores the declared `max` pin before delivering the prompt and records the pin action and evidence

#### Scenario: Pin failure fails closed

- **WHEN** the declared model/effort cannot be restored or verified before a prompt
- **THEN** Boss sends no prompt at the wrong effort and pauses with `model_mismatch` or `prompt_failed` naming declared and actual model/effort

#### Scenario: Unpinned runner stays unverifiable

- **WHEN** an OpenCode runner has no declared effort/model pin
- **THEN** pinning is skipped and model status remains `unverifiable`, never fabricated `confirmed`

### Requirement: OpenCode v2 model verification records

The OpenCode model adapter SHALL accept v2 `{"data": ...}` responses as well as legacy `.result` and flat shapes, canonicalize model names as `providerID/id`, read effort from nested `model.variant` with message-record fallback, and treat explicit `default` as a real effort value. Missing records SHALL remain `unverifiable`.

#### Scenario: v2 confirmed record matches declared model and effort

- **WHEN** session detail returns `data.model` with `providerID=deepseek`, `id=deepseek-flash`, `variant=max`
- **THEN** verification reports `confirmed` with canonical model `deepseek/deepseek-flash` and effort `max`

#### Scenario: v2 default variant is a mismatch

- **WHEN** the declared effort is `max` and the v2 record or latest assistant message reports `variant=default`
- **THEN** verification reports `mismatch` with actual effort `default` and does not report confirmed

#### Scenario: Legacy flat record is accepted

- **WHEN** a legacy flat confirmation fixture with the declared model and effort is supplied
- **THEN** verification accepts the fixture and reports the same confirmed model/effort result

#### Scenario: Missing record stays unverifiable

- **WHEN** no readable OpenCode model record exists for the session
- **THEN** verification reports `unverifiable`, not `confirmed` or `mismatch`

### Requirement: OpenCode effort drift pauses after verification

After every OpenCode worker turn and before advancing, the runtime SHALL run model/effort verification and pause with `model_mismatch` when model or effort differs from the declared runner, recording declared/actual model and effort in state, journal and operator request. A post-turn mismatch SHALL NOT silently continue the next phase.

#### Scenario: Post-turn default effort pauses

- **WHEN** an OpenCode worker completes a turn whose session record reports effort `default` while the runner declares `max`
- **THEN** Boss records `model_mismatch` with `effort_status=mismatch`, creates the operator request and does not advance to tests/commit/review

#### Scenario: Prompt-path re-pin prevents drift

- **WHEN** a review-fix prompt is sent through the shared prompt path after a prior drift
- **THEN** the pin-before-prompt check and post-turn verification both use the v2 adapter and the turn either runs at `max` or is stopped before delivery

### Requirement: Test gate evidence bound to the reviewed commit

The boss SHALL bind a passing acceptance test gate result to the commit created
from the tested work and SHALL supply that evidence to independent review for
the same SHA. The evidence SHALL identify the result, executed test count,
configured command and log path. A gate result without a matching tested commit
SHALL NOT be presented as verified evidence for review.

#### Scenario: Passing gate is bound to the new commit

- **WHEN** the acceptance test gate passes and the boss commits the tested work
- **THEN** the recorded gate evidence carries the new commit SHA as its tested commit

#### Scenario: Review receives verified gate evidence

- **WHEN** review starts for a commit with matching passing gate evidence
- **THEN** the review prompt contains the result, executed test count, configured command and log path for that SHA

#### Scenario: Stale gate result is not verified evidence

- **WHEN** review starts for a SHA whose gate evidence belongs to another commit or is missing
- **THEN** the review prompt does not present that result as verified evidence for the reviewed SHA

### Requirement: Reviewer relies on gate evidence without rerunning the full suite

The boss SHALL instruct an independent reviewer not to rerun the full
configured acceptance suite, regardless of project instructions such as
`AGENTS.md` or task lists. The reviewer SHALL focus on the committed diff,
specs, tests, targeted diagnostics, mutations and the plausibility of the
supplied gate evidence. When verified passing gate evidence for the reviewed
SHA is missing, the reviewer SHALL report a finding instead of rerunning the
full suite.

#### Scenario: Reviewer prompt forbids repeating the full suite

- **WHEN** the boss composes a review prompt after a passing test gate
- **THEN** the prompt forbids rerunning the full configured suite and lists the verified gate evidence

#### Scenario: Reviewer prompt overrides conflicting project instructions

- **WHEN** a project `AGENTS.md` or task list tells the reviewer to run the full suite
- **THEN** the review prompt still scopes the reviewer to gate evidence, diff review and targeted checks

#### Scenario: Missing verified gate evidence becomes a finding

- **WHEN** the reviewed SHA has no matching verified passing gate evidence
- **THEN** the review prompt tells the reviewer to report that as a finding rather than rerun the full suite

### Requirement: OpenCode OpenSpec skill spellings

For `kind = "opencode"`, runtime apply templates, explore prompts and plan prompts SHALL use the installed OpenSpec 2.4+ skill spellings `/openspec-explore`, `/openspec-propose` and `/openspec-apply-change {change}`. Default apply templates for OpenCode SHALL resolve to `/openspec-apply-change {change}`.

#### Scenario: OpenCode default apply template

- **WHEN** the runtime resolves a default apply template for an OpenCode runner without a configured `apply` value
- **THEN** the template is `/openspec-apply-change {change}`

#### Scenario: OpenCode explore and propose prompt

- **WHEN** the runtime composes the planning prompts for an OpenCode runner
- **THEN** the explore prompt begins with `/openspec-explore` and the propose prompt begins with `/openspec-propose`

#### Scenario: OpenCode generated plan prompt

- **WHEN** a plan worker starts for an OpenCode runner
- **THEN** its first prompt begins with `/openspec-explore <scope>`, and `/openspec-propose <scope>` begins a later prompt in the same session

### Requirement: OpenCode legacy plan prompt rejection

OpenCode plan prompts SHALL reject legacy `/opsx-*` and `/opsx:*` spellings in the first token or body with `plan_prompt_engine`, naming `/openspec-explore` as the expected spelling, and SHALL start no worker. Starting a plan worker with `/openspec-propose` as its first prompt SHALL fail with `plan_prompt_propose` and start no worker; the propose turn after a settled explore turn SHALL be accepted.

#### Scenario: Legacy OpenCode token rejected

- **WHEN** an OpenCode plan prompt begins with `/opsx:explore`, `/opsx-explore`, `/opsx:propose` or `/opsx-propose`
- **THEN** plan start fails with `plan_prompt_engine`, names `/openspec-explore`, and starts no worker

#### Scenario: Embedded legacy OpenCode spelling rejected

- **WHEN** an OpenCode plan prompt contains a legacy `/opsx-*` or `/opsx:*` spelling in the operator body
- **THEN** plan start fails with `plan_prompt_engine` and starts no worker

#### Scenario: OpenCode propose-first prompt rejected

- **WHEN** the first prompt of an OpenCode plan worker begins with `/openspec-propose`
- **THEN** plan start fails with `plan_prompt_propose` and starts no worker

### Requirement: Portable test count detection

The test gate SHALL extract executed test counts with portable POSIX and BSD-sed-compatible expressions on both macOS and Linux, recognizing `Ran N tests` and `Ran 1 test` as well as `# tests N` and the existing `1..N`, `N passed`, `Tests: N passed` and `N ok` formats. A green suite reporting `Ran 3 tests` or `# tests 3` SHALL NOT be rejected as `zero_tests`.

#### Scenario: Ran N tests format on BSD sed

- **WHEN** a green suite log reports `Ran 3 tests` and the gate runs under BSD sed
- **THEN** the executed test count is 3 and the gate passes

#### Scenario: Hash tests format on BSD sed

- **WHEN** a green suite log reports `# tests 3` and the gate runs under BSD sed
- **THEN** the executed test count is 3 and the gate passes

#### Scenario: Existing count formats preserved

- **WHEN** a suite log reports an existing format such as `1..4`, `5 passed`, `Tests: 6 passed` or `7 ok`
- **THEN** the gate extracts that positive count as before

### Requirement: Stops name their real cause

Every stop SHALL report the underlying cause and its evidence in the request, message, status and journal, with a remedy when one is known. A generic description of the failed step SHALL NOT replace the cause.

#### Scenario: Worker shows a permission dialog

- **WHEN** a prompt fails because Claude shows its bypass-permissions dialog
- **THEN** the stop names that dialog and the setting that avoids it instead of only reporting a failed prompt

#### Scenario: Cause is unknown

- **WHEN** no cause can be determined
- **THEN** the stop says so and contains the last visible worker output and the error returned by the harness

### Requirement: Request and answer interface

The runtime SHALL provide `boss request` and `boss answer <request-id> <choice> [--extra-rounds <n>]` to validate and record a decision without starting a run or modifying `boss.toml`. Invalid or conflicting answers SHALL fail with named errors and leave state unchanged; repeats SHALL succeed idempotently. Open questions of parked changes SHALL be answerable by their own id.

#### Scenario: Answer is recorded

- **WHEN** the operator runs `boss answer <id> continue` for a pending budget request
- **THEN** state records the answer with its source and does not publish another change or start work until `boss resume`

#### Scenario: Extra rounds are validated

- **WHEN** the operator runs `boss answer <id> continue-extra` without `--extra-rounds` or with `0`, a negative value or a non-integer
- **THEN** the command fails with `invalid_extra_rounds` and leaves the pending request unchanged

#### Scenario: Answer is idempotent

- **WHEN** the operator repeats the same answer for the same pending request
- **THEN** the command succeeds without changing the recorded decision, while a different answer fails with `request_already_answered`

#### Scenario: Stale request id is rejected

- **WHEN** an answer names an id that is neither the current pending request nor an open question of a parked change, or nothing is open
- **THEN** the command fails with `request_not_found` or `no_pending_request` and leaves state unchanged

#### Scenario: Parked question is answered by id

- **WHEN** an answer names the id of an open question of a parked change
- **THEN** it is recorded for that change and the currently active change is not affected

#### Scenario: Choice is validated for the stop

- **WHEN** the operator answers a non-budget request with `continue`, a budget request with an unsupported token, or supplies `--extra-rounds` with a choice that does not take it
- **THEN** the command fails with `invalid_request_choice` and leaves the pending request unchanged

### Requirement: Answer source

Every recorded answer SHALL carry its source: `operator`, `chat-boss`, `deadline`, or `resume` for the default taken by an explicit `boss resume`. An answer with source `chat-boss` SHALL require a reason.

#### Scenario: Chat session decision is recorded

- **WHEN** the bound chat session answers a request it is allowed to decide
- **THEN** the answer records source `chat-boss` and the reason without changing `boss.toml`

#### Scenario: Reason is missing

- **WHEN** an answer with source `chat-boss` has no reason
- **THEN** the command fails with `reason_required` and leaves the request unchanged
