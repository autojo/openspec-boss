# boss-worker-turns Specification

## Purpose

Defines how the runtime recognises what a worker turn resulted in, how long a worker may run, and how leftovers, late files and read failures are handled without silent hangs or false stops.

## Requirements

### Requirement: Named turn outcome

Every worker turn SHALL end with exactly one recorded outcome: `finished`, `question`, `limit_reached`, `dialog_open`, `standstill` or `crashed`, together with its evidence. Only `finished` SHALL advance the change to the next phase.

#### Scenario: Worker finished

- **WHEN** the harness reports the end of the turn and the expected result is present
- **THEN** the outcome is `finished` and the next phase starts

#### Scenario: Idle is not enough

- **WHEN** Herdr reports idle or blocked but the harness record shows the turn is still running
- **THEN** the turn is not treated as finished

#### Scenario: Harness record unavailable

- **WHEN** no harness record can be read for a longer time but Herdr reports the end of the turn
- **THEN** the outcome is derived from Herdr, result files and process activity, and is marked as derived

### Requirement: Questions in plain text are recognised

When a turn ends without the expected result and without `boss ask`, the runtime SHALL give the last worker answer to the chat session as a possible question instead of reporting only a missing result.

#### Scenario: Plan worker asks and ends

- **WHEN** a plan worker ends after less than a minute without artifacts and its last answer contains a question
- **THEN** the outcome is `question` and the chat session receives the text of that answer

#### Scenario: No question recognisable

- **WHEN** the last answer contains no question
- **THEN** the stop names the missing result and contains the last answer

### Requirement: Limit reached during a turn

When a worker stops because its provider's usage limit is reached, the outcome SHALL be `limit_reached`. The runtime SHALL wait as for a quota pause and then continue the same worker session with the unfinished task. It SHALL NOT run the test gate for that turn.

#### Scenario: Claude limit during a fix

- **WHEN** a Claude worker reports its usage limit in the middle of a fix
- **THEN** the change waits until the reset time, no gate runs, and the same session is then told to continue

#### Scenario: Reset time unknown

- **WHEN** the limit message contains no readable reset time
- **THEN** the runtime checks at the configured quota interval and status shows that the time is unknown

### Requirement: Open dialogs are reported

When a worker shows a dialog that needs input, the outcome SHALL be `dialog_open`. The chat session SHALL receive the dialog text without waiting for the standstill time, and the runtime SHALL NOT answer the dialog itself.

#### Scenario: Permission dialog

- **WHEN** a worker shows a permission or start-up dialog
- **THEN** a message with the dialog text and a known remedy is created within one minute

### Requirement: Progress decides how long a worker may run

A worker turn SHALL have no fixed maximum duration. Progress SHALL be new session activity, file changes in the project, growing test output or work by the worker's own processes. After `standstill_min` minutes without any progress the outcome SHALL be `standstill`.

#### Scenario: Long productive turn

- **WHEN** a worker runs for three hours and keeps producing activity
- **THEN** it is not interrupted

#### Scenario: Silent test run

- **WHEN** a worker's own test process runs without output but uses CPU time
- **THEN** this counts as progress

#### Scenario: Real standstill

- **WHEN** none of the signals changes for `standstill_min` minutes
- **THEN** the chat session receives a message with the time of the last progress and the evidence

### Requirement: Standstill keeps the worker

A standstill SHALL NOT end the worker or discard its work. The chat session SHALL be able to keep waiting, prompt the same session again, or stop the turn. If the worker progresses before a decision, the message SHALL be withdrawn and the turn continue.

#### Scenario: Worker resumes on its own

- **WHEN** progress appears after a standstill was reported and before a decision
- **THEN** the turn continues and the open decision is closed as resolved

#### Scenario: Prompt again

- **WHEN** the chat session decides to prompt again
- **THEN** the prompt goes into the same session with its context

### Requirement: Notice for long turns

A turn that still progresses after `long_turn_notice_min` minutes SHALL create one message with duration and latest activity. The turn SHALL continue without waiting for an answer.

#### Scenario: Two hours of work

- **WHEN** a turn passes the configured time while progressing
- **THEN** exactly one notice is created for that turn

### Requirement: Leftover background jobs

Processes that a worker leaves running after its finished turn SHALL NOT keep the turn open. If they block the next step longer than `leftover_job_grace_min` minutes, the runtime SHALL end those that provably belong to that worker and record them. Others SHALL only be reported.

#### Scenario: Forgotten test run

- **WHEN** a worker finished and its own test process still blocks the next prompt after the grace time
- **THEN** that process is ended, recorded with command and duration, and the next step starts

#### Scenario: Job below a shared harness service

- **WHEN** an OpenCode worker finished and a background job of its session still runs below the shared OpenCode service
- **THEN** the job list of that session decides the owner, the job is ended and recorded, and jobs of other sessions are not touched

#### Scenario: Unclear owner

- **WHEN** a blocking process cannot be assigned to the worker
- **THEN** it is not ended and the chat session is told what blocks the run

### Requirement: Late files belong to their worker

Files a worker changes after its turn was recorded as ended SHALL be assigned to its change when they appear before the next worker starts and no operator change is known for them. They SHALL NOT cause a `dirty_workspace` stop.

#### Scenario: Late artifacts

- **WHEN** a plan worker writes files of its change after a reported standstill
- **THEN** the files are recorded as owned and the change continues

#### Scenario: Foreign change

- **WHEN** a path changes that the worker demonstrably did not write
- **THEN** the path is treated as foreign as before

### Requirement: Failed reads are retried

A failed or empty read of worker, session or Herdr state SHALL be retried with growing intervals. Only reads that keep failing for `read_failure_min` minutes SHALL lead to a stop, which SHALL name the source that could not be read.

#### Scenario: One unreadable read

- **WHEN** one read of the message history fails and the next succeeds
- **THEN** the run continues without a pause or a message

#### Scenario: Lasting failure

- **WHEN** all reads of a source fail for the configured time
- **THEN** the chat session receives a message naming the source and the last error

### Requirement: Test gate follows the result of a turn

After a finished apply or fix turn the test gate SHALL start without another worker turn. After a fix turn without a code change the gate SHALL run once more for that state of the code; the next such turn SHALL NOT start it, and the chat session SHALL be told that the turn had no effect. A stored green result SHALL NOT replace a gate run before a commit.

#### Scenario: All tasks completed

- **WHEN** an apply worker finishes with all tasks ticked
- **THEN** the gate starts directly

#### Scenario: Fix without a change

- **WHEN** a fix turn ends without a code change after a red gate
- **THEN** the gate runs once more

#### Scenario: Second fix without a change

- **WHEN** the gate was red again for the same code and the next fix turn changes no code either
- **THEN** the red result stays valid, no new gate runs and the reason is reported

#### Scenario: Fix turn with an answer

- **WHEN** a fix turn that delivered the answer to a question changes no code
- **THEN** the gate runs again, even if it was red before for the same code

#### Scenario: Green gate before the answer

- **WHEN** a question from a fix turn is answered after a manual gate run was green
- **THEN** the gate runs before the commit, the question counts as delivered, and every later test phase of the change runs the gate

### Requirement: Journal records changes only

While waiting, the runtime SHALL write to the journal only when phase, outcome or a decision changes. Changing measurements SHALL be shown in status and SHALL NOT add journal lines.

#### Scenario: Long wait

- **WHEN** a worker works for an hour without a change of phase
- **THEN** the journal gains no line per poll while status shows the current activity
