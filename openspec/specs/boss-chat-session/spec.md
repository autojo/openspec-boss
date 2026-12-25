# boss-chat-session Specification

## Purpose

Defines how the chat session that starts the boss becomes the deciding party: how it is bound to a run, how it is woken, who decides which question, and what it learns when a change is finished.

## Requirements

### Requirement: Chat session is the boss

The chat session that starts a run SHALL be the only deciding agent of that run. The runtime SHALL support Claude Code, Codex and OpenCode as chat session and SHALL NOT start a separate agent to make decisions.

#### Scenario: Session starts the boss

- **WHEN** the operator asks a Claude Code, Codex or OpenCode session in Herdr to start the boss
- **THEN** the runtime records that session as the bound chat session and starts the supervised loop without a boss-agent tab

#### Scenario: Decision needed

- **WHEN** a run needs a decision
- **THEN** the bound chat session receives it and no other agent is started to decide

### Requirement: Chat session binding

`boss start` SHALL bind the calling Herdr pane to the project run, and `boss attach` SHALL move the binding to another session. At most one session SHALL be bound per project. Status SHALL show the bound session and whether it is reachable.

#### Scenario: Rebinding from a new session

- **WHEN** the operator runs `boss attach` from another session
- **THEN** later messages go to that session, the previous session gets no more messages, and unhandled messages are offered to the new one

#### Scenario: Started outside Herdr

- **WHEN** `boss start` is called without a Herdr pane
- **THEN** the run starts without a push target, says so, and messages remain readable through `boss inbox`

### Requirement: Durable message inbox

Every message for the chat session SHALL be stored in project state with id, time, kind, change, text and required action before delivery is attempted. `boss inbox` SHALL list unhandled messages, `boss inbox --wait` SHALL block until one exists, and a message SHALL stay unhandled until acknowledged or answered.

#### Scenario: Restart between storing and delivery

- **WHEN** the runtime restarts after a message was stored but before it was delivered
- **THEN** the message is delivered once after the restart

#### Scenario: Waiting for a message

- **WHEN** a session runs `boss inbox --wait` and a worker asks a question
- **THEN** the command returns with that question

### Requirement: Message kinds

The runtime SHALL create one message for each worker question, decision needed, standstill, finished change, failed run and empty queue. Repeated polling of an unchanged state SHALL NOT create another message. Routine transitions SHALL stay in the event feed only.

#### Scenario: Finished change

- **WHEN** a change is archived
- **THEN** the chat session receives exactly one message containing its summary

#### Scenario: Empty queue

- **WHEN** the queue has no more work
- **THEN** the chat session receives exactly one message until new work was added and finished

#### Scenario: Routine step

- **WHEN** a test gate passes
- **THEN** an event is recorded and no message wakes the session

### Requirement: Safe message delivery

The runtime SHALL deliver a message into the bound session only when that session can accept input. It SHALL NOT alter or submit text the operator is typing and SHALL NOT answer an open dialog. If safe delivery is impossible, it SHALL keep the message in the inbox, retry later and show a Herdr notification.

#### Scenario: Session is working

- **WHEN** the bound session is in a turn when a message arrives
- **THEN** the message waits and is delivered after the turn, several waiting messages being combined into one prompt

#### Scenario: Operator is typing

- **WHEN** the operator has unsent text in the input field
- **THEN** that text is neither changed nor submitted by the delivery

#### Scenario: Session shows a dialog

- **WHEN** the bound session shows a question or approval dialog
- **THEN** nothing is sent into the dialog and the message stays unhandled

### Requirement: Closed chat session

When the bound session is no longer reachable, the runtime SHALL finish the current worker or test step, start no further step, keep all state and show a Herdr notification. It SHALL continue without a separate command once a session is bound again.

#### Scenario: Session closed during apply

- **WHEN** the operator closes the chat session while an apply worker runs
- **THEN** the worker turn finishes, its result is stored, no next step starts and a notification names the project

#### Scenario: Session returns

- **WHEN** a session runs `boss attach` afterwards
- **THEN** it receives the unhandled messages and the loop continues at the stored phase

### Requirement: Worker questions

Workers SHALL raise questions with `boss ask`, giving the question, a category (`technical`, `product` or `irreversible`), options and a recommendation. The runtime SHALL stop that worker phase, forward the question unchanged and deliver the answer into the same worker session.

#### Scenario: Question is answered

- **WHEN** a plan worker asks a product question and an answer is recorded
- **THEN** the same worker session receives question and answer and continues without starting over

#### Scenario: Question without category

- **WHEN** a worker calls `boss ask` without a valid category
- **THEN** the question is treated as `product`

#### Scenario: Several questions

- **WHEN** a worker raises several questions before ending its turn
- **THEN** they arrive as one message and each can be answered by its own id

### Requirement: Decision authority

The chat session SHALL decide `technical` matters itself, including retries, cleanup and further rounds, and SHALL give a reason. It SHALL pass `product` questions to the operator unless goal or specs answer them, citing the source when they do. A project MAY require the operator for technical matters too.

#### Scenario: Technical decision

- **WHEN** a worker startup failed and a retry is reasonable
- **THEN** the chat session records the retry with source `chat-boss` and a reason and informs the operator without waiting

#### Scenario: Product question answered by a spec

- **WHEN** a product question is already answered by the goal or a spec
- **THEN** the chat session answers it and names that source

#### Scenario: Operator decides everything

- **WHEN** `technical_decisions = "operator"` is configured
- **THEN** an answer from the chat session is accepted only as the relayed choice of the operator

### Requirement: Irreversible actions wait for the operator

Questions of category `irreversible`, such as deleting data or deploying, SHALL be answered only by the operator. Neither a deadline nor the chat session's own judgement SHALL answer them.

#### Scenario: Deadline passes

- **WHEN** an irreversible question stays unanswered beyond the configured deadline
- **THEN** the change is parked and no answer is recorded

#### Scenario: Chat session tries to answer

- **WHEN** an answer with source `chat-boss` is given for an irreversible question
- **THEN** it is rejected with `operator_decision_required`

### Requirement: Parking an unanswered question

With `unanswered = "park"`, a change whose question the operator has not answered SHALL be parked when other work is available: its work is kept on its own branch, its question stays open and the queue continues. After the answer it SHALL resume at the stored phase with priority over new work.

#### Scenario: Other work exists

- **WHEN** a product question is open and the queue has another ready change
- **THEN** the change is parked and the next change starts

#### Scenario: No other work exists

- **WHEN** a question is open and nothing else is ready
- **THEN** the change stays active and waits for the answer

#### Scenario: Answer arrives later

- **WHEN** the operator answers while another change is active
- **THEN** the active change finishes first and the parked change then resumes with its worker session, or with a handover if that session is gone

#### Scenario: Saving the work fails

- **WHEN** the parked work cannot be committed, for example because a commit hook rejects it
- **THEN** the hook is not bypassed, the change stays active and the chat session is told the cause

### Requirement: Deadline for unanswered questions

With `unanswered = "deadline"`, a `product` question that stays unanswered for the configured time SHALL be answered with its recommendation. The answer SHALL carry source `deadline` and SHALL appear in the summary of the change.

#### Scenario: Deadline passes

- **WHEN** a product question with a recommendation is unanswered for `deadline_min` minutes
- **THEN** the recommendation is recorded with source `deadline` and the worker continues

#### Scenario: No recommendation

- **WHEN** the question has no recommendation when the deadline passes
- **THEN** no answer is invented and the change is parked

### Requirement: Change summary

For every finished change the runtime SHALL store a summary with what the change implements, its commits, executed tests, review rounds, open notes, decisions with their source and duration. The chat session SHALL present it to the operator in plain language.

#### Scenario: Change finished

- **WHEN** a change is archived
- **THEN** its summary is stored, contained in the message and readable later with `boss summary <change>`

#### Scenario: Decisions were made without the operator

- **WHEN** a question was decided by deadline or by the chat session
- **THEN** the summary lists question, chosen answer, source and reason
