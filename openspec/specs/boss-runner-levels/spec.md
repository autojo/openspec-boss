# boss-runner-levels Specification

## Purpose

Defines how a change gets a runner that fits its difficulty and how the boss helps a stuck worker: first with more effort in the same session, and only then with a new session or another model.

## Requirements

### Requirement: Grading a change

After planning and before the first apply, the chat session SHALL grade a change as `simple` or `hard` with a short reason. The grade SHALL be stored, shown in queue and status, and used to choose the ladder.

#### Scenario: Simple change

- **WHEN** the plan describes a small, clearly bounded change
- **THEN** it is graded `simple` with a reason and starts on the first step of the ladder for simple changes

#### Scenario: No grade given

- **WHEN** the chat session cannot give a grade
- **THEN** the change is treated as `hard`

#### Scenario: Grade by the operator

- **WHEN** the queue entry carries a level or the operator names one in the chat
- **THEN** that level is used and not changed by the chat session

### Requirement: Ladder of steps

Each level SHALL define an ordered list of steps for apply, each with a runner and an optional effort, and MAY define runners for plan and review. A change SHALL start on the first step and only move forward.

#### Scenario: Raise within a runner

- **WHEN** two consecutive steps use the same runner with different effort
- **THEN** moving to the next step raises the effort of the existing session

#### Scenario: Change of runner

- **WHEN** the next step uses another runner
- **THEN** moving to it is a handover to a new session

#### Scenario: No ladder

- **WHEN** the project configures no levels
- **THEN** the runner from `[roles]` is used and a stuck change is reported to the chat session

### Requirement: Structured review findings

Each finding SHALL have a stable id, a kind (`behaviour`, `test`, `spec` or `cosmetic`) and a description. From the second round on, the reviewer SHALL receive the previous findings and state for each whether it is fixed or still open.

#### Scenario: Second round

- **WHEN** a review runs after a fix
- **THEN** every earlier finding is marked as fixed or open under its previous id, and new findings get new ids

#### Scenario: Finding without a kind

- **WHEN** the reviewer gives no valid kind
- **THEN** the finding is treated as `behaviour`

### Requirement: Normal review rounds

The first `escalate_after_rounds` review rounds with findings (default 3) SHALL be handled in the same apply session with unchanged effort.

#### Scenario: Second round with findings

- **WHEN** the second review reports findings
- **THEN** the same session gets them without a raise

#### Scenario: Clean within the normal rounds

- **WHEN** the third review is clean
- **THEN** the change is finished without any escalation

### Requirement: Judging progress

From round `escalate_after_rounds` on, each round with findings SHALL be judged as `progressing` or `stuck`. It is `stuck` when a finding returns or stays open after a fix, or when the number of non-cosmetic findings did not fall. The chat session MAY overrule this with a reason.

#### Scenario: Progress

- **WHEN** round 3 has one new finding and all four earlier ones are fixed
- **THEN** the change is judged as progressing and continues with the same effort

#### Scenario: Returning finding

- **WHEN** a finding that was reported as fixed appears again
- **THEN** the change is judged as stuck

#### Scenario: Overruled

- **WHEN** the chat session considers a round judged as stuck to be progress
- **THEN** it continues without a raise and the reason is recorded

### Requirement: Effort first in the same session

When a change is stuck, the runtime SHALL first raise the effort one step in the same session and keep its context. After a raise, at least `rounds_per_step` rounds (default 2) SHALL run before the next one.

#### Scenario: Raise keeps the context

- **WHEN** a stuck Claude, Codex or OpenCode session gets the next effort
- **THEN** it continues under the same session id and receives the open findings

#### Scenario: Raise is not effective

- **WHEN** the harness record shows that the session still uses the old effort
- **THEN** no fix prompt is sent and the chat session is told

#### Scenario: Still stuck directly after a raise

- **WHEN** the first round after a raise is judged as stuck
- **THEN** no further raise happens before `rounds_per_step` rounds have run

### Requirement: Handover to a new session

A new session or another model SHALL take over only when no higher effort is left in the current runner, the context is nearly full, or the session cannot be continued. It SHALL receive a handover with the state, open findings, and what was tried and why it failed.

#### Scenario: Highest effort is not enough

- **WHEN** the change is stuck on the last step of its runner and the ladder has another runner
- **THEN** the new session starts with the written handover

#### Scenario: Context nearly full

- **WHEN** the readable context usage exceeds `context_handover_percent`
- **THEN** a new session with the same runner and effort takes over at the next turn boundary

#### Scenario: Context not readable

- **WHEN** the harness does not report its context usage
- **THEN** no handover happens for this reason

### Requirement: End of the ladder

When a change is stuck and the ladder has no further step, or `max_review_rounds` is reached, the change SHALL stop with an overview of all rounds. The operator SHALL be asked, and the project's rule for unanswered questions SHALL apply.

#### Scenario: Tenth round

- **WHEN** the tenth review still has findings with the default setting
- **THEN** the operator gets the open findings, what was tried and a recommendation

#### Scenario: Rule applies

- **WHEN** the operator does not answer
- **THEN** the change is parked, or the recommendation is followed after the deadline, depending on the project

### Requirement: Cosmetic findings do not prolong a change

After the first `escalate_after_rounds` rounds, a review with only `cosmetic` findings SHALL count as clean. The findings SHALL be listed in the change summary. Findings of any other kind SHALL always be fixed.

#### Scenario: Only cosmetic findings

- **WHEN** round 4 reports only cosmetic findings
- **THEN** the change is finished and the summary lists them

#### Scenario: Missing test

- **WHEN** round 4 reports a missing test
- **THEN** the finding goes to the worker as before

#### Scenario: Early round

- **WHEN** round 2 reports only cosmetic findings
- **THEN** they are fixed

### Requirement: Escalation applies to one change

A raised effort or changed runner SHALL apply only to the current change. The next change SHALL start on the first step of its own level. The runtime SHALL NOT change `boss.toml` or the default effort of a harness.

#### Scenario: Next change

- **WHEN** a change ended with the highest effort
- **THEN** the following change starts on the first step of its ladder

#### Scenario: Defaults of the harness

- **WHEN** the effort of a Claude session is raised
- **THEN** new sessions of the operator outside the run keep their previous default

### Requirement: Escalations are visible

Every grade, raise and handover SHALL be recorded with round, reason, old and new runner and effort. Status SHALL show the current step, and the summary SHALL list all of them.

#### Scenario: Reading the summary

- **WHEN** a change with one raise is finished
- **THEN** its summary names the round, the reason and both effort levels

### Requirement: Reviewer differs from the builder

`boss doctor` SHALL warn when a step of a ladder or the project roles would let the same model build and review a change. The warning SHALL NOT prevent a run.

#### Scenario: Same model for both

- **WHEN** apply and review use the same model
- **THEN** doctor names the level or role and the model
