# boss-supervisor Specification

## Purpose

Defines the optional foreground per-project supervisor that keeps the boss
autonomous loop alive across child-run pauses, operator answers, transient
failures, and idle queue periods until the operator stops it.

## Requirements

### Requirement: Foreground supervisor lifecycle

`boss supervise` SHALL run as a single long-lived foreground process per
project with its own lock and persisted supervisor state. It SHALL launch the
existing `boss run` or `boss resume` child lifecycle as needed and SHALL refuse
a second supervisor for the same project with `supervisor_locked`. It SHALL NOT
install or require a daemon or systemd service.

#### Scenario: Foreground supervisor starts

- **WHEN** the operator starts `boss supervise --project <path>` with no other supervisor running
- **THEN** it records a running supervisor state and PID, owns the supervisor lock, and drives the project loop from its foreground process

#### Scenario: Second supervisor is refused

- **WHEN** a supervisor is already running for the project and another `boss supervise` is started
- **THEN** the second process fails with `supervisor_locked` without changing state, starting a child, or stealing the lock

#### Scenario: Stale supervisor lock is recovered

- **WHEN** a previous supervisor died without cleaning its lock or state file
- **THEN** a new `boss supervise` detects the stale owner, replaces the stale state safely, and starts normally

### Requirement: Supervisor child orchestration and automatic continuation

Before each child run the supervisor SHALL inspect persisted operator-request
state: launch `boss resume` when a pending request has an answer, launch
`boss run` when no request is pending, and wait without spawning work when a
request is unanswered. It SHALL never answer or choose a request for the
operator. When an answer is recorded, the supervisor SHALL automatically
continue the loop without requiring a manual `boss resume`.

#### Scenario: Child pauses with a pending request

- **WHEN** a child run exits after creating an unanswered operator request
- **THEN** the supervisor records that it is waiting for the request id and starts no child, gate, or worker until an answer or stop arrives

#### Scenario: Operator answer resumes automatically

- **WHEN** the operator records `boss answer <id> <choice>` while the supervisor is waiting
- **THEN** the supervisor observes the answered request and launches `boss resume` automatically, consuming the decision and continuing without a manual trigger

#### Scenario: Repeated polling does not duplicate work

- **WHEN** the supervisor polls an answered or waiting request more than once
- **THEN** it launches at most one child per decision and does not create a duplicate request, gate run, or worker

#### Scenario: Inspect keeps the project paused

- **WHEN** the consumed decision is `inspect` and the child returns `operator_inspect`
- **THEN** the supervisor records the outcome and exits cleanly without restarting work or clearing the paused project state

### Requirement: Supervisor idle watching and bounded retries

After a child reports no next change or a normal idle state, the supervisor
SHALL stay alive and watch for a newly queued or goal-derived change, starting
the next child without a manual trigger. For a child crash, nonzero exit, or
missing result JSON, the supervisor SHALL retry with bounded exponential
backoff and a configurable retry cap, without hot-looping or journal spam.

#### Scenario: New queue work is picked up automatically

- **WHEN** the child reports `no_next_change` and the operator later adds a pending queue item or goal work
- **THEN** the supervisor notices the new work and starts `boss run` without needing a new manual trigger

#### Scenario: Child crash is retried with backoff

- **WHEN** a child exits nonzero or without a valid result JSON
- **THEN** the supervisor waits by the configured backoff, records the retry attempt, and starts another child

#### Scenario: Retry cap fails the supervisor

- **WHEN** child crashes continue past the configured retry cap
- **THEN** the supervisor records a failed supervisor state with the last error and exits nonzero instead of retrying forever

#### Scenario: Idle wait stays quiet

- **WHEN** the project has no next change for many poll intervals
- **THEN** the supervisor does not spawn repeated children or append a journal line per poll

### Requirement: Supervisor stop, status and observability

`boss stop` SHALL stop both the running child and its supervisor and SHALL
prevent the supervisor from restarting work. `boss status` (text and JSON) and
the journal/supervisor log SHALL report supervisor status, PID, child state,
waiting request id, retries, and stop/inspect outcomes. Supervisor state SHALL
survive process restarts without blocking a later clean start.

#### Scenario: Stop while child is running

- **WHEN** the operator runs `boss stop` while the supervisor has an active child run
- **THEN** the child stops at its safe boundary, the supervisor does not start another child, and both exit with the project left paused and inspectable

#### Scenario: Stop while supervisor waits for an answer or idle work

- **WHEN** the operator runs `boss stop` while the supervisor is waiting for an operator answer or for queued work
- **THEN** the supervisor exits promptly, remains stopped, and the project state records the stopped state without starting work

#### Scenario: Status exposes supervisor state

- **WHEN** the operator reads `boss status` or `boss status --json` while a supervisor is active or has exited
- **THEN** the output reports supervisor running state, PID, child/wait state, pending request id, and retry/failure information truthfully

#### Scenario: Restart sees stale supervisor state

- **WHEN** the supervisor process is alive, dead, or exited after a failure and a later status or supervise command runs
- **THEN** status distinguishes live from stale state and a new `boss supervise` starts cleanly after a dead owner

### Requirement: Supervisor resumes after autonomous decision

The supervisor SHALL treat an answer recorded by an enabled boss-agent policy the same as an operator answer and launch one `boss resume` automatically. It SHALL NOT itself answer, choose or alter a request; failures or caps leave the existing unanswered-request wait behavior unchanged.

#### Scenario: Boss-agent decision resumes automatically

- **WHEN** the boss agent records a permitted autonomous answer for the pending request
- **THEN** the supervisor observes the answered request and launches `boss resume` once, without requiring an operator command

#### Scenario: Autonomous answer does not duplicate resume

- **WHEN** the supervisor polls an autonomous answer more than once
- **THEN** it launches at most one child for that decision and does not create a duplicate request, gate run or worker

### Requirement: Meaningful transition event stream

The supervisor SHALL append one durable JSON object per meaningful loop boundary to `.boss/events.jsonl`, including event id, timestamp, source, type, change, phase and outcome when applicable. Meaningful events SHALL include change started, exploration skipped or complete, apply settled, test gate result, review result, archived, budget pause, operator request, model mismatch, quota wait or resume, supervisor stop or failure and queue drained. Repeated polls SHALL NOT create duplicate events.

#### Scenario: Change transition emits events

- **WHEN** a change is archived and the next queued change starts
- **THEN** `.boss/events.jsonl` gains an archived event for the finished change and a change-started event for the next change with timestamps and change names

#### Scenario: Repeated polling stays quiet

- **WHEN** the supervisor polls an unchanged waiting or idle project many times
- **THEN** no duplicate event is appended for the same transition

#### Scenario: Events survive restart

- **WHEN** the supervisor or run process restarts while a change is active
- **THEN** existing events remain readable and no duplicate event is created for an already recorded transition

### Requirement: Periodic active-turn heartbeat

While a change or worker turn is active, the supervisor SHALL emit one `turn-heartbeat` event per configured `heartbeat_s` slot with a bounded progress snapshot (phase, elapsed time, state/journal activity, test log activity, suite lock and worker/session state). Heartbeats SHALL wake the boss agent or notifier like other events, SHALL NOT run while idle, waiting for a request or waiting for quota, and SHALL NOT duplicate within one slot.

#### Scenario: Active long turn emits heartbeat

- **WHEN** an apply or test turn stays active for a configured heartbeat interval
- **THEN** one heartbeat event is appended with elapsed time, phase, log/state activity and worker/session evidence, and the configured boss agent or notifier is invoked once

#### Scenario: Heartbeat lets boss inspect a slow worker

- **WHEN** a worker or test gate runs longer than expected and a heartbeat fires
- **THEN** the boss agent receives the snapshot and may keep waiting, notify the operator, retry, stop or escalate before the settle timeout

#### Scenario: Idle and waiting states stay quiet

- **WHEN** the supervisor is idle, waiting for an unanswered request or waiting for quota
- **THEN** no heartbeat events or agent wakeups are generated

### Requirement: Boss-agent wakeup and fallback

For decision-worthy events (actionable pauses, budget exhaustion, model mismatch, repeated failures and requests), the supervisor SHALL invoke the configured `roles.boss` runner with the event JSON, current status and bounded policy context when agent policy is enabled. Agent wakeup SHALL be bounded and serialized so one event does not spawn concurrent agent turns, and an unavailable or failed agent turn SHALL fall back to the existing unanswered operator request.

#### Scenario: Decision event wakes boss agent

- **WHEN** an enabled project with `roles.boss` records a decision-worthy pause event
- **THEN** the supervisor starts one boss-agent turn with the event id, request context and policy limits, and records the agent's decision or failure

#### Scenario: Concurrent events serialize

- **WHEN** multiple decision events arrive while a boss-agent turn is active
- **THEN** the supervisor queues them in order or coalesces them without starting concurrent boss-agent turns for the same project

#### Scenario: Agent failure falls back

- **WHEN** the boss-agent runner is missing or its turn fails or times out
- **THEN** the pending request stays unanswered, the failure is journaled once, and the supervisor does not hot-loop agent retries

### Requirement: Operator event visibility and notification

`boss status`, `boss status --json`, the Herdr status tab and a `boss events` view SHALL show the latest event, recent transition feed and unread event count; `boss events --ack` SHALL advance the read cursor. If `notify_command` is configured, the runtime SHALL invoke it for meaningful events with the event JSON on stdin and non-blocking failure handling.

#### Scenario: Status shows current transitions

- **WHEN** a change is archived and a new change starts while the operator opens `boss status` or the status tab
- **THEN** the view shows both recent transitions with times and reports how many events are newer than the read cursor

#### Scenario: Notifier receives event

- **WHEN** a meaningful event occurs and `notify_command` is configured
- **THEN** the runtime invokes the command once with the event JSON on stdin and a nonzero or missing notifier only logs a warning

#### Scenario: Acknowledge clears unread count

- **WHEN** the operator runs `boss events --ack`
- **THEN** the read cursor advances to the latest event and status reports zero unread events
