# boss-quota-monitoring Specification

## Purpose

Defines read-only subscription quota observation for Claude Code and Codex,
threshold evaluation, preflight and post-turn gating, and the visible
`waiting_quota` pause/resume contract of the autonomous boss.

## Requirements

### Requirement: Quota observation adapters

The runtime SHALL observe subscription quota read-only for `kind = "claude"`
and `kind = "codex"` runners. Codex quota SHALL be read from bounded session
rollout records (`primary` five-hour and `secondary` weekly windows), and
Claude quota SHALL be read from the existing statusline state file. The runtime
SHALL NOT write provider state files.

#### Scenario: Codex rollouts are readable

- **WHEN** the latest Codex session rollout contains rate limits
- **THEN** the runtime reports both windows with used percent, window length and reset time

#### Scenario: Claude statusline state is readable

- **WHEN** the Claude rate-limits state file contains five-hour or weekly usage
- **THEN** the runtime reports those windows with used percent and reset time

#### Scenario: Source is missing or unreadable

- **WHEN** a provider quota source is absent, malformed or unreadable
- **THEN** the provider quota is reported as unknown rather than as zero usage

### Requirement: Quota thresholds and eligibility

The runtime SHALL treat a provider as blocked when an observable window is at or
above its configured stop threshold and its reset time has not passed, or when
the provider explicitly reports a reached limit. Defaults SHALL be 90% for the
five-hour window and 97% for the weekly window, configurable in `[quota]`.
Unknown quota data SHALL allow work with a visible warning, not deadlock it.

#### Scenario: Usage is below the buffer

- **WHEN** every observable window is below its threshold and no limit-reached flag is set
- **THEN** the provider quota is eligible and a worker may start

#### Scenario: Window reaches the threshold

- **WHEN** one observable window is at or above its threshold before its reset time
- **THEN** the provider is blocked until the reset time of the blocking window(s)

#### Scenario: Reset time has passed

- **WHEN** a recorded window's reset time is earlier than the current time
- **THEN** that recorded window is treated as fresh for eligibility

#### Scenario: Unknown quota

- **WHEN** no fresh quota source is available for a harness
- **THEN** the worker may start and status or journal records the quota as unknown with a warning

### Requirement: Quota preflight before starting work

Before creating a change branch or starting explore, apply, test-fix, review or
review-fix work, the runtime SHALL check the quota of the runner that would
handle that phase. When blocked, it SHALL start no worker and enter
`waiting_quota` with the provider, blocking window and reset time while keeping
the active change or queued change intact.

#### Scenario: Blocked before a queued change starts

- **WHEN** the plan or apply runner's quota is blocked before a new change begins
- **THEN** no branch or worker is created, the queue item stays pending, and state becomes `waiting_quota`

#### Scenario: Blocked before a phase starts

- **WHEN** the active change's next phase needs a blocked runner
- **THEN** no tab is started for that phase, the phase is preserved, and state becomes `waiting_quota`

#### Scenario: Blocked before review

- **WHEN** a configured review runner's quota is blocked after the commit
- **THEN** review does not start and the active change waits in `waiting_quota` before review

### Requirement: Quota check after a worker turn

After every worker turn settles, the runtime SHALL check the worker runner's
quota before advancing to tests, fix rounds, review, commit or archive. A
blocked check SHALL keep the current phase and replace the next action with a
`waiting_quota` pause.

#### Scenario: Quota exhausted during a turn

- **WHEN** a worker settles after its provider reaches a blocking threshold
- **THEN** the runtime runs no tests, fix round or commit, preserves the phase and records `waiting_quota`

#### Scenario: Quota still has buffer after a turn

- **WHEN** the worker settles with every observable quota window below threshold
- **THEN** the runtime advances the normal lifecycle as before

### Requirement: Quota visibility

The runtime SHALL expose quota status through `boss status`, `boss run --json`,
the journal and `boss doctor`, including provider, window, used percent,
threshold, observed time, source and reset time where available. Doctor SHALL
warn when a configured harness's quota source is missing or stale.

#### Scenario: Status shows blocked quota

- **WHEN** the active or queued work is paused for quota
- **THEN** `boss status` reports `waiting_quota`, the blocking provider/window and the reset time

#### Scenario: Doctor reports a missing source

- **WHEN** a project configures a Claude or Codex runner and its quota source is absent or stale
- **THEN** `boss doctor` reports a warning without modifying provider files

#### Scenario: Journal records the wait and resume

- **WHEN** the loop starts or ends a quota wait
- **THEN** the journal records the provider reason, reset time and resumed change or phase
