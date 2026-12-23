# boss-skill Specification

## Purpose
Provide the single self-contained `boss` skill for autonomous OpenSpec work:
goal and visible queue intake, the serial change loop, native Herdr workers,
tests, optional review, archive and stop/recovery, with evidence and reporting
rules inline.

## Requirements

### Requirement: Single boss skill

The repository SHALL ship only the `boss` skill for autonomous OpenSpec work;
the `vision` skill, its frontmatter, project-plan procedure and shared RUN block
drift rule SHALL be removed. The boss skill SHALL describe goal/backlog intake,
the visible queue and the serial change loop without loading another skill.

#### Scenario: Single installed skill

- **WHEN** the repository skills are inspected
- **THEN** only `boss` is installed and `vision` is absent

#### Scenario: No shared block drift

- **WHEN** the repository tests inspect the skill files
- **THEN** they no longer expect byte-identical shared blocks in two skills

### Requirement: Autonomous loop procedure

The boss skill SHALL tell the agent to maintain the visible goal/queue/status,
select one active change, run per-change exploration and apply in native Herdr
worker tabs, enforce tests and optional review, archive, and continue until the
operator stops. It SHALL NOT reference missions, parallel slots or worktrees. It
SHALL name the project `[limits]` budgets and explain that an explicit resume
continues a budget pause with a fresh window.

#### Scenario: Skill continues autonomously

- **WHEN** a change archives and a next change is available
- **THEN** the skill updates queue and journal and continues without asking for approval

#### Scenario: Skill stops on operator request

- **WHEN** the operator stops the loop
- **THEN** the skill stops starting new work and reports the current state

#### Scenario: Skill explains budget resume

- **WHEN** the agent reports a `tests_failed` or `review_findings` pause
- **THEN** the skill names the effective limit and says that an explicit resume
  continues the pending fix in a fresh budget window

### Requirement: Evidence rules for acceptance

The boss skill SHALL require a real test count and failing-test evidence before
accepting an apply: a zero-test or count-less success is not a pass, a changed
screen requires all tests that open it, and claims of no change require a
control that can detect a change. Undocumented destructive options require a
scope check or disposable trial.

#### Scenario: Green gate ran nothing

- **WHEN** a test command exits zero without a positive test count
- **THEN** the skill treats the gate as not run

#### Scenario: Changed screen

- **WHEN** an apply changes a screen that other tests also open
- **THEN** the skill requires every test that opens that screen, not only the new tests

### Requirement: Reporting proof and review model

The boss skill SHALL separate measured proof from inference in reports,
correct earlier wrong statements with their consequences, name the configured
review model and findings when a review runs, and forbid asking the operator to
touch a resource while an operation is reading or writing it.

#### Scenario: Review reported to operator

- **WHEN** a configured review runner reviews a change
- **THEN** the status names the reviewer model and reports its findings

#### Scenario: Earlier explanation contradicted

- **WHEN** later evidence contradicts an earlier statement
- **THEN** the next report corrects the statement and updates affected files or tasks

### Requirement: Operator request handling in the boss skill

The boss skill SHALL instruct the agent to present a pending operator request
with its stop kind, reason, tailored choices and exact `boss answer`/`boss
resume` commands whenever `boss run`, `boss status` or `boss request` reports
one, and to wait for the operator's own decision. The skill SHALL NOT choose or
answer a request on the operator's behalf, SHALL NOT edit `[limits]` in
`boss.toml` to unblock an occurrence, and SHALL explain that `continue-extra`
applies only to the current window.

#### Scenario: Skill surfaces the pending request

- **WHEN** `boss run` ends with `pending_operator_request` or `boss status` shows a pending request
- **THEN** the skill reports the request id, stop kind, reason and every offered choice to the operator and asks which choice to record

#### Scenario: Skill does not answer for the operator

- **WHEN** no operator decision has been given
- **THEN** the skill runs neither `boss answer` nor `boss resume` to continue the paused loop and does not edit `boss.toml`

#### Scenario: Skill reports per-occurrence continuation

- **WHEN** the operator chooses a budget continuation
- **THEN** the skill records that exact answer and resumes, and reports that any extra rounds apply only to this window and not to later changes or projects

### Requirement: Supervised foreground operation in the boss skill

The boss skill SHALL document `boss supervise --project <path>` as the
long-lived foreground entry point started once in a persistent Herdr tab, the
automatic continuation after an operator answer or quota wait, and the clean
`boss stop` exit. It SHALL distinguish it from one-shot `boss run` and manual
`boss dispatch`, and SHALL NOT tell the operator to repeatedly re-trigger the
loop while a supervisor is healthy.

#### Scenario: Skill explains autonomous startup once

- **WHEN** the operator asks how to keep a project running without repeated triggers
- **THEN** the skill directs them to start `boss supervise --project <path>` once in a persistent foreground tab and explains that child loops, operator answers, quota resets and new queued work continue automatically

#### Scenario: Skill explains answer continuation

- **WHEN** a pending operator request is answered while a supervisor is running
- **THEN** the skill explains that `boss answer` records the decision and the healthy supervisor consumes it automatically without a separate `boss resume`

#### Scenario: Skill explains stop and manual dispatch boundaries

- **WHEN** the operator asks how to stop the supervisor or uses `boss dispatch`
- **THEN** the skill states that `boss stop` ends both child and supervisor, and that `boss dispatch` is only a one-shot manual apply start rather than a persistent loop

### Requirement: Skill assigns the full acceptance suite to the runtime gate

The boss skill SHALL state that the runtime test gate is the single full
acceptance-suite run per tested commit, and that an independent reviewer uses
the supplied gate evidence plus focused diagnostics and mutations rather than
repeating the full suite. It SHALL state that project text requiring a worker
or reviewer to run the full suite does not override that boundary.

#### Scenario: Skill explains reviewer scope

- **WHEN** the skill describes the independent review step
- **THEN** it states that the reviewer relies on runtime gate evidence and does not repeat the full configured suite

#### Scenario: Conflicting project instructions are addressed

- **WHEN** the skill describes worker and reviewer prompts
- **THEN** it states that project instructions demanding the full suite from a worker or reviewer do not override the runtime gate ownership

### Requirement: Engine-specific OpenSpec skill documentation

The `boss` skill, `README.md` and the shipped OpenCode agent profiles SHALL present the installed engine-specific OpenSpec skill spellings: Claude Code and OpenCode use `/openspec-explore`, `/openspec-propose` and `/openspec-apply-change {change}`, while Codex uses `$openspec-explore`, `$openspec-propose` and `$openspec-apply-change {change}`. They SHALL NOT present `/opsx-*` spellings as current OpenCode skills.

#### Scenario: Skill table names OpenCode skills

- **WHEN** the `boss` skill spelling table is read
- **THEN** the OpenCode row lists `/openspec-explore`, `/openspec-propose` and `/openspec-apply-change {change}`

#### Scenario: README example and table use OpenCode skills

- **WHEN** the README runner example and spelling table are read
- **THEN** the OpenCode runner uses `apply = "/openspec-apply-change {change}"` and the OpenCode row lists the installed `/openspec-*` skill spellings

#### Scenario: OpenCode agent profiles name installed skills

- **WHEN** `config/opencode/agents/boss-plan.md` and `boss-apply.md` are read
- **THEN** the plan profile names `/openspec-explore` and `/openspec-propose`, the apply profile names `/openspec-apply-change`, and neither points at `/opsx-*` commands
