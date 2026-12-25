# boss-planning Specification

## Purpose

Defines how a change is planned with the real OpenSpec skills, how open questions reach the operator before the proposal is written, and how further changes are derived from the project goal.

## Requirements

### Requirement: Separate explore and propose turns

Planning a change SHALL consist of an explore turn and a later propose turn in the same worker session. Each turn SHALL start by invoking the installed OpenSpec skill in the spelling of its harness. The propose turn SHALL start only after all questions of the explore turn are settled.

#### Scenario: Planning without questions

- **WHEN** the explore turn ends and states that nothing is open
- **THEN** the propose turn starts in the same session and writes the artifacts

#### Scenario: Planning with questions

- **WHEN** the explore turn raises questions
- **THEN** the propose turn starts only after each has an answer and receives all answers with their sources

### Requirement: Explore turn ends with a clear result

The explore turn SHALL end either with questions through `boss ask` or with the explicit statement that nothing is open. It SHALL NOT write planning artifacts or code.

#### Scenario: No clear result

- **WHEN** the turn ends with neither questions nor that statement
- **THEN** the worker is asked once for it, and if it is still missing the chat session receives the last answer

#### Scenario: Code written during explore

- **WHEN** the explore turn changes files outside the planning area
- **THEN** the runtime reports these files and does not start the propose turn

### Requirement: Proof that the skills ran

The runtime SHALL check in the harness record whether the explore and the propose skill were really invoked and record `verified`, `unverifiable` or `not_run` for each. It SHALL NOT report `verified` without a readable record.

#### Scenario: Skill was skipped

- **WHEN** the record shows that the propose skill was not invoked
- **THEN** the turn is repeated once with the skill invocation, and a second failure is reported to the chat session

#### Scenario: Record not readable

- **WHEN** the harness provides no readable record of the invocation
- **THEN** the result is `unverifiable`, planning continues when the artifacts are valid, and the summary says so

### Requirement: Planned change is valid

Before a planned change becomes ready, its required artifacts SHALL be complete and `openspec validate` SHALL accept it. Errors SHALL go back to the same plan session.

#### Scenario: Validation fails

- **WHEN** the validation reports an error after the propose turn
- **THEN** the plan session receives the error text and the change does not become ready

#### Scenario: Validation keeps failing

- **WHEN** it still fails after two corrections
- **THEN** the chat session receives the errors

### Requirement: Changes derived from the goal

When a goal exists and the queue holds fewer than two waiting changes, the chat session SHALL be asked to derive further small changes from goal, specs, archive and parked changes. Each SHALL enter the queue with a descriptive name, a scope and the goal part it serves.

#### Scenario: Queue runs low

- **WHEN** a goal exists and one waiting change is left
- **THEN** the chat session receives one request and adds changes without an approval step

#### Scenario: Already implemented

- **WHEN** a part of the goal is already covered by the specs or the archive
- **THEN** no change is derived for it

#### Scenario: Goal with a supervised queue

- **WHEN** a supervisor works through a queue and a goal exists
- **THEN** the goal is used as soon as the queue runs low

### Requirement: Goal reached

When no useful change can be derived from the goal, the chat session SHALL record this with a reason and tell the operator. The runtime SHALL NOT ask again until goal, specs or queue change.

#### Scenario: Nothing left

- **WHEN** every part of the goal is implemented
- **THEN** the operator is told once which parts were implemented by which changes

#### Scenario: Goal is unclear

- **WHEN** a part of the goal is too unclear to derive a change
- **THEN** the chat session asks the operator a product question instead of guessing

### Requirement: Operator changes alongside a run

The operator SHALL be able to create and edit other changes under `openspec/changes/` while a change is running. Such files SHALL NOT stop the run, SHALL NOT be committed with the running change and SHALL NOT be modified by its workers.

#### Scenario: Writing a second change

- **WHEN** the operator writes a new change while an apply worker runs
- **THEN** the run continues and the files remain uncommitted and unchanged

#### Scenario: Change is being edited

- **WHEN** a queued change of the operator is incomplete
- **THEN** it is not started, and the chat session asks whether it should be planned further

### Requirement: Complete changes are not planned again

A queued change whose required artifacts are complete and valid SHALL skip planning and keep its texts unchanged.

#### Scenario: Finished proposal queued

- **WHEN** the operator queues a complete and valid change
- **THEN** it starts with the apply phase

### Requirement: Planning ahead

While a change is built, tested or reviewed, the runtime SHALL plan the next queued change when a plan worker is allowed to run in addition. The planned-ahead work SHALL only write inside its own change directory.

#### Scenario: Next change is ready

- **WHEN** the running change is archived and the next one was planned ahead
- **THEN** it starts with the apply phase without waiting for planning

#### Scenario: Question ahead of time

- **WHEN** planning ahead raises a product question
- **THEN** the operator is asked while the current change continues

#### Scenario: Base changed meanwhile

- **WHEN** the finished change altered specs or files that the planned one relies on
- **THEN** the plan session checks and updates the plan before it becomes ready

#### Scenario: Machine is busy

- **WHEN** no additional worker is allowed
- **THEN** planning happens after the current change as before
