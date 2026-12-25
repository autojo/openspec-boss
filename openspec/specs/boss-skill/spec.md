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
select the next changes within the allowed number, run exploration and apply in
native Herdr worker tabs, enforce tests and optional review, archive, and
continue until the operator stops. It SHALL explain when changes run in
parallel in worktrees and how to change the machine limits. It SHALL name the
`[limits]` budgets and explain that an explicit resume continues a budget pause
with a fresh window.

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

The boss skill SHALL make the running session the boss of the project. It SHALL
instruct the session to handle every inbox message, decide what it is allowed
to decide and record it with a reason, and present product and irreversible
questions to the operator in plain language with reason, choices and
recommendation. It SHALL NOT invent an operator decision.

#### Scenario: Skill surfaces the pending request

- **WHEN** a message contains a product or irreversible question that goal and specs do not answer
- **THEN** the skill shows the operator the question, its background, every choice and the recommendation, and records the operator's choice with `boss answer`

#### Scenario: Skill does not answer for the operator

- **WHEN** a question is reserved for the operator and no operator decision has been given
- **THEN** the skill records no answer with source `operator` or `chat-boss` and does not edit `boss.toml`

#### Scenario: Skill decides a technical matter

- **WHEN** a message concerns a technical matter and the project leaves these to the boss
- **THEN** the skill decides, records the reason and tells the operator briefly what was decided

#### Scenario: Skill reports per-occurrence continuation

- **WHEN** a budget continuation is chosen by the operator or decided by the session
- **THEN** the skill records that exact answer and reports that any extra rounds apply only to this window and not to later changes or projects

### Requirement: Supervised foreground operation in the boss skill

The boss skill SHALL document `boss start` as the entry point that binds the
running session and starts the long-lived `boss supervise --project <path>`
loop in its own Herdr tab, the automatic continuation after an answer or quota
wait, and the clean `boss stop` exit. It SHALL distinguish it from one-shot
`boss run` and manual `boss dispatch`, and SHALL NOT tell the operator to
repeatedly re-trigger the loop while a supervisor is healthy.

#### Scenario: Skill explains autonomous startup once

- **WHEN** the operator asks the session to start the boss
- **THEN** the skill runs `boss start` once and explains that child loops, answers, quota resets and new queued work continue automatically and that messages arrive in this session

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

### Requirement: Skill keeps the session steerable

The boss skill SHALL let the operator talk to the session, ask for status, stop or redirect work and add own changes to the queue at any time while workers run. The session SHALL NOT block its chat by waiting in the foreground.

#### Scenario: Operator talks during a run

- **WHEN** the operator asks a question while a worker is running
- **THEN** the session answers it and the worker continues undisturbed

#### Scenario: Operator adds a change

- **WHEN** the operator describes or names an own change during a run
- **THEN** the session puts it into the queue ahead of derived changes

### Requirement: Skill derives changes from the goal

The boss skill SHALL tell the session how to derive changes: read goal, specs, archive and queue, name what is missing, cut it into small independent changes in a sensible order, and queue them with a scope. It SHALL NOT invent aims that the goal does not contain.

#### Scenario: Deriving changes

- **WHEN** the runtime asks for further changes
- **THEN** the session queues them and tells the operator briefly which ones and why

#### Scenario: Idea outside the goal

- **WHEN** the session finds a useful improvement that the goal does not cover
- **THEN** it suggests this to the operator and does not queue it

### Requirement: Skill handles planning questions

The boss skill SHALL tell the session to answer planning questions from goal, specs and earlier decisions where these are clear, and to pass the remaining product questions to the operator together in one round.

#### Scenario: Mixed questions

- **WHEN** an explore turn raises one question answered by a spec and two open product questions
- **THEN** the session answers the first with its source and asks the operator the other two together

### Requirement: Skill grades and escalates

The boss skill SHALL give the session criteria for `simple` and `hard`, the rules for normal rounds, progress, raises and handover, and SHALL tell it to inform the operator briefly about each raise and its reason. It SHALL NOT recommend a new session while a higher effort is available in the current one.

#### Scenario: Grading

- **WHEN** a change was planned
- **THEN** the session weighs size, risk, unclear parts and affected areas and records grade and reason

#### Scenario: Stuck change

- **WHEN** a change is judged as stuck in round 3
- **THEN** the session explains that the same worker continues with more effort and why
