# boss-parallel-work Specification

## Purpose

Defines how several changes and projects share one machine: which limits apply, which changes may run together, where they are built, and how their results are merged safely one after another.

## Requirements

### Requirement: Machine-wide limits

The runtime SHALL limit running workers, active changes per project and full test runs on a machine across all projects. Without configuration the limits SHALL be 2 workers, 1 change per project and 1 test run.

#### Scenario: Two projects on one machine

- **WHEN** two projects run and all worker slots are taken
- **THEN** a further worker of either project waits for a free slot

#### Scenario: Test run in another project

- **WHEN** a full test run is active in one project and the limit is 1
- **THEN** the gate of the other project waits and its status names the project it waits for

### Requirement: Limits can be changed while running

`boss machine` SHALL show limits and usage, and `boss machine set` SHALL change limits at once. Lowering a limit SHALL NOT stop running work; it SHALL only delay new starts. The chat session SHALL be able to do this on request of the operator.

#### Scenario: Raising in the chat

- **WHEN** the operator asks for three parallel changes
- **THEN** the new limit applies to the next start without restarting the run

#### Scenario: Lowering below usage

- **WHEN** the worker limit is set to 1 while 3 workers run
- **THEN** all three continue and no new one starts until fewer than one is running

### Requirement: Slots survive crashes and are fair

A slot SHALL be released when its owner ends or dies. Waiting requests SHALL be served in their order across projects, and a wait for a slot SHALL be visible in status and SHALL NOT count as a standstill.

#### Scenario: Owner dies

- **WHEN** a process holding a slot is killed
- **THEN** the slot becomes free without manual cleanup

#### Scenario: Order

- **WHEN** two projects wait for a slot
- **THEN** the one that has waited longer gets it first

### Requirement: Only unrelated changes run together

Each planned change SHALL name the areas it will probably touch: files or directories and specs. A change SHALL run beside another only if these areas do not overlap and neither depends on the other. Unknown areas SHALL count as overlapping.

#### Scenario: Different areas

- **WHEN** two ready changes name different directories and specs and a slot is free
- **THEN** both run at the same time

#### Scenario: Overlap

- **WHEN** two changes name the same spec
- **THEN** the second waits and status names the reason

#### Scenario: Operator decides

- **WHEN** the operator asks to run two overlapping changes together
- **THEN** they run together and the decision is recorded

### Requirement: Worktree per parallel change

When more than one change per project is allowed, each change SHALL be built in its own worktree on its branch `boss/<change>`, outside the project checkout. The checkout SHALL then stay free for the operator. With a limit of one, the project checkout SHALL be used.

#### Scenario: Two changes

- **WHEN** two changes run in one project
- **THEN** each has its own worktree and neither sees unfinished files of the other

#### Scenario: Operator works alongside

- **WHEN** the operator edits files in the checkout while changes run in worktrees
- **THEN** the run neither stops nor commits these files

#### Scenario: Limit raised during a run

- **WHEN** the limit rises while a change is built in the checkout
- **THEN** that change is finished there and new ones use worktrees

### Requirement: Worktrees are prepared and removed

A new worktree SHALL be prepared with the configured setup command before a worker starts; a failure SHALL be reported with its output. After merge, the worktree SHALL be removed. A worktree with unsaved work SHALL never be removed automatically.

#### Scenario: Setup fails

- **WHEN** the setup command ends with an error
- **THEN** no worker starts and the chat session gets the output

#### Scenario: Planning files are ignored by Git

- **WHEN** a project ignores `openspec/changes/` and a change starts in a worktree
- **THEN** the artifacts of this change are available in its worktree, and its results are back in the checkout after archive

#### Scenario: Unsaved work

- **WHEN** a worktree to be removed contains uncommitted files
- **THEN** it stays and the chat session is told

### Requirement: Merging one at a time

Only one change per project SHALL be merged at a time. If the base branch moved since the change was tested, the base SHALL be merged into the change and the full test gate SHALL pass on the merged state before the change reaches the base branch.

#### Scenario: Base moved

- **WHEN** another change was merged after the test gate of this one
- **THEN** the base is merged into it, the gate runs again and only a green result is merged

#### Scenario: Red on the merged state

- **WHEN** the gate fails on the merged state
- **THEN** the base stays unchanged and the worker of the change gets the failure

#### Scenario: Base unchanged

- **WHEN** the base is the same as during the test gate
- **THEN** no second gate runs

### Requirement: Conflicts go to the worker of the change

A merge conflict, including one in the specs during archive, SHALL be resolved in the change's own worker session. A resolution that changes code SHALL be tested and reviewed again. The base branch SHALL never contain a half-finished merge.

#### Scenario: Conflict in code

- **WHEN** merging the base causes a conflict
- **THEN** the worker of the change resolves it on its branch, followed by gate and review

#### Scenario: Conflict stays unresolved

- **WHEN** the worker cannot resolve the conflict
- **THEN** the change waits, the chat session is told and other changes continue

### Requirement: Changes do not block each other

State, phase, questions, budget and worker SHALL be kept per change. A change that waits for an answer, a provider limit or a slot SHALL NOT hold up another change that can continue.

#### Scenario: One change waits for an answer

- **WHEN** one of two changes has an open product question
- **THEN** the other continues and the question names its change

#### Scenario: Provider limit

- **WHEN** the limit of one provider is reached
- **THEN** only changes that need this provider wait
