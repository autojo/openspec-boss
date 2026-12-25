# boss-project-config Specification

## Purpose

Defines the single per-project `boss.toml`: discovery in the project root without
a global config registry, slim operator-owned schema, isolation from other
projects, and validation of missing or tracked configuration.

## Requirements

### Requirement: Project-local configuration only

Each project SHALL use its own gitignored `boss.toml` at the project root as
its only project configuration. The runtime SHALL NOT read or write a global
`~/.config/openspec-boss/boss.toml`, a global project registry, or shared
runner definitions from another project. The separate machine file SHALL
contain only machine limits.

#### Scenario: Resolve from project root

- **WHEN** a boss command runs inside a project or with `--project <path>`
- **THEN** it reads that project's root `boss.toml`

#### Scenario: No global config

- **WHEN** a project has no `boss.toml`
- **THEN** the runtime reports a project-config error instead of falling back to a global boss.toml or another project's config

#### Scenario: Isolation between projects

- **WHEN** one project's operator edits its `boss.toml`
- **THEN** boss commands in another project see no change to their runners, roles or models

#### Scenario: Machine file with runners

- **WHEN** the machine file contains runners, roles or any key other than the machine limits
- **THEN** it is rejected with a named machine-config error and the default limits apply

### Requirement: Slim project configuration schema

The project `boss.toml` SHALL contain only the project's roles, runners, minimal
model/provider/cost metadata, test command, optional review configuration,
optional `[quota]` thresholds/poll settings, optional `[limits]` round
budgets and the further optional tables that a requirement of this
specification defines. Global defaults, project registries, nested profile/agent tables and
mission configuration SHALL NOT be required or accepted as the old global
layout.

#### Scenario: Minimal runner configuration

- **WHEN** a project configures a runner and role for Codex, Claude Code or OpenCode
- **THEN** the runner resolves with its kind, model, effort and start arguments from the project file

#### Scenario: Optional review off

- **WHEN** the project omits a review runner
- **THEN** the configuration is valid and the loop skips independent review

#### Scenario: Test command configured

- **WHEN** the project declares its test command
- **THEN** the autonomous loop uses that command for the hard test gate

#### Scenario: Optional quota thresholds

- **WHEN** a project declares `[quota]` thresholds or per-harness overrides
- **THEN** the configuration is valid and the quota evaluator uses those values instead of the defaults

#### Scenario: Optional loop limits

- **WHEN** a project declares `[limits]` round budgets
- **THEN** the configuration is valid and the loop uses those limits for its budget windows

### Requirement: Project configuration is operator-owned

The runtime SHALL treat the project `boss.toml` as operator-owned: it MAY
create a template when explicitly asked or report how to create one, but it
SHALL NOT modify an existing file during normal runs. `boss doctor` SHALL warn
when `boss.toml` is tracked by Git rather than ignored.

#### Scenario: Existing config is not rewritten

- **WHEN** a project already has a `boss.toml`
- **THEN** a boss run does not modify it

#### Scenario: Tracked config warning

- **WHEN** `boss.toml` is tracked by Git in the project
- **THEN** doctor warns that the project-local config should be gitignored

### Requirement: Project identity without a registry

Project identity SHALL be derived from the project path or Git repository root,
not from a `[projects]` table. Named lookup through a global config SHALL NOT
be required; commands SHALL accept the project path or use the current project.

#### Scenario: Current directory project

- **WHEN** the operator runs a boss command inside a project checkout
- **THEN** the project is resolved from that checkout or its Git root

#### Scenario: Explicit path project

- **WHEN** the operator passes `--project /path/to/project`
- **THEN** the runtime resolves that path's root `boss.toml` and project state

### Requirement: Quota configuration validation

The project config validator SHALL accept only an optional `[quota]` table with
`enabled`, `five_hour_stop_percent`, `week_stop_percent`, `poll_s` and optional
`claude`/`codex` override tables containing the same numeric settings. Invalid
percentages or non-positive poll intervals SHALL fail with a named
configuration error.

#### Scenario: Defaults when omitted

- **WHEN** the project has no `[quota]` table
- **THEN** quota monitoring uses the 90%/97% defaults and the default poll interval

#### Scenario: Invalid threshold rejected

- **WHEN** a quota threshold is outside 1..100 or not an integer
- **THEN** config validation rejects the project file with a named quota-config error

#### Scenario: Malformed quota table rejected

- **WHEN** `[quota]` or a per-harness quota table has a non-table or unknown shape
- **THEN** config validation rejects the project file instead of silently ignoring quota settings

### Requirement: Limits configuration validation

The project config validator SHALL accept an optional `[limits]` table with
`max_apply_fix_rounds`, `max_review_rounds`, `escalate_after_rounds` and
`rounds_per_step`, each a positive integer, and `context_handover_percent`
from 1 to 100. Omitted values SHALL default to 3 test-fix attempts, 10 review
rounds, 3 normal rounds, 2 rounds per step and 85 percent, and
the existing `BOSS_MAX_APPLY_FIX_ROUNDS` and `BOSS_MAX_REVIEW_ROUNDS`
environment overrides SHALL win over project configuration.

#### Scenario: Defaults when omitted

- **WHEN** the project has no `[limits]` table
- **THEN** the loop uses 3 test-fix attempts and 10 review rounds per window and judges progress from round 3 on

#### Scenario: Project limits are used

- **WHEN** the project sets `[limits] max_review_rounds = 20` and
  `max_apply_fix_rounds = 6`
- **THEN** budget windows use 20 review rounds and 6 test-fix attempts without
  environment overrides

#### Scenario: Environment overrides project limits

- **WHEN** the project sets a limit and the matching environment variable is set
- **THEN** the environment value is effective for that process

#### Scenario: Invalid limits rejected

- **WHEN** a limit is not an integer or is less than 1, or `[limits]` contains
  an unknown key or non-table shape
- **THEN** config validation rejects the project file with a named config error

### Requirement: Claude apply command doctor warning

`boss doctor` SHALL warn read-only when a Claude runner's `apply` template does not name the installed `openspec-apply-change` skill, and `boss init` SHALL emit `apply = "/openspec-apply-change {change}"` for Claude. The runtime SHALL NOT modify an existing project `boss.toml`.

#### Scenario: Legacy Claude spelling is reported

- **WHEN** `boss doctor` inspects a Claude runner whose `apply` template begins with `/opsx:apply`
- **THEN** it reports a warning naming the runner, the template and `/openspec-apply-change`, without modifying `boss.toml`

#### Scenario: Correct Claude template is accepted

- **WHEN** a Claude runner's `apply` template uses `/openspec-apply-change {change}`
- **THEN** the Claude apply-command check reports ok

#### Scenario: Generated template uses Claude skill name

- **WHEN** `boss init` generates a project configuration with a Claude runner
- **THEN** the generated runner uses `apply = "/openspec-apply-change {change}"`

### Requirement: OpenCode apply command doctor warning

`boss doctor` SHALL warn read-only when an OpenCode runner's `apply` template uses a legacy `/opsx-*` or `/opsx:*` spelling or does not mention `openspec-apply-change`, naming the runner, the template and the expected `/openspec-apply-change {change}`. `boss init` SHALL emit `apply = "/openspec-apply-change {change}"` for OpenCode runners. The runtime SHALL NOT modify an existing project `boss.toml`.

#### Scenario: Legacy OpenCode spelling is reported

- **WHEN** `boss doctor` inspects an OpenCode runner whose `apply` template uses `/opsx-apply {change}` or `/opsx:apply {change}`
- **THEN** it reports a warning naming the runner, the template and `/openspec-apply-change {change}`, without modifying `boss.toml`

#### Scenario: Custom OpenCode template is reported

- **WHEN** `boss doctor` inspects an OpenCode runner whose `apply` template does not mention `openspec-apply-change`
- **THEN** it reports a read-only warning naming the runner, the template and `/openspec-apply-change {change}`

#### Scenario: Correct OpenCode template is accepted

- **WHEN** an OpenCode runner's `apply` template uses `/openspec-apply-change {change}`
- **THEN** the OpenCode apply-command check reports ok

#### Scenario: Generated template uses OpenCode skill name

- **WHEN** `boss init` generates a project configuration with an OpenCode runner
- **THEN** the generated runner uses `apply = "/openspec-apply-change {change}"`

### Requirement: Chat and question configuration

`boss.toml` SHALL accept an optional `[questions]` table with `unanswered` (`park` or `deadline`, default `park`), `deadline_min` (default 60) and `technical_decisions` (`boss` or `operator`, default `boss`), and an optional `[chat]` table with `heartbeat_s` (default 600) and `notify_command`. Invalid values or unknown keys SHALL fail with a named error.

#### Scenario: Defaults

- **WHEN** both tables are omitted
- **THEN** unanswered questions park the change, the chat session decides technical matters and no notifier runs

#### Scenario: Deadline mode

- **WHEN** a project sets `unanswered = "deadline"` and `deadline_min = 60`
- **THEN** unanswered product questions follow their recommendation after 60 minutes in that project only

#### Scenario: Invalid value

- **WHEN** `unanswered` is neither `park` nor `deadline`, or `deadline_min` is not a positive integer
- **THEN** validation fails with a named questions-config error and state is unchanged

### Requirement: Retired boss-agent keys

A project file that still contains `roles.boss` or `[agent]` SHALL keep loading. The runtime SHALL ignore these keys, and `boss doctor` SHALL warn and name the replacement in `[chat]` or `[questions]` without changing the file.

#### Scenario: Old file

- **WHEN** a project configures `roles.boss` and `[agent] enabled = true`
- **THEN** the run starts without a boss agent and doctor names the retired keys and their replacements

#### Scenario: Agent was disabled

- **WHEN** a project contains `[agent] enabled = false`
- **THEN** doctor points to `technical_decisions = "operator"` as the setting that keeps every decision with the operator

### Requirement: Worker turn configuration

`boss.toml` SHALL accept an optional `[workers]` table with `standstill_min` (default 20), `long_turn_notice_min` (default 120), `leftover_job_grace_min` (default 10) and `read_failure_min` (default 5), each a positive integer. Invalid values or unknown keys SHALL fail with a named error.

#### Scenario: Defaults

- **WHEN** the table is omitted
- **THEN** the default values apply

#### Scenario: Slow machine

- **WHEN** a project sets `standstill_min = 40`
- **THEN** a standstill is reported only after 40 minutes without progress

#### Scenario: Invalid value

- **WHEN** a value is zero, negative or not an integer
- **THEN** validation fails with a named workers-config error

### Requirement: Plan-ahead configuration

The optional `[workers]` table SHALL accept `plan_ahead` as a boolean, default `true`. With `false`, the next change SHALL be planned only after the current one is finished. A non-boolean value SHALL fail with a named workers-config error.

#### Scenario: Switched off

- **WHEN** a project sets `plan_ahead = false`
- **THEN** no plan worker runs beside another worker of that project

### Requirement: Level configuration

`boss.toml` SHALL accept an optional `[levels.simple]` and `[levels.hard]` table with `apply` as a list of steps in the form `runner` or `runner@effort`, and optional `plan` and `review` runners. An unknown runner, an effort the harness does not support, or an empty list SHALL fail with a named levels-config error.

#### Scenario: Two levels

- **WHEN** a project defines `apply = ["deepseek@high", "deepseek@max", "claude@high"]` for simple changes
- **THEN** a stuck simple change first gets effort `max` in the same session and only then a handover to Claude

#### Scenario: Only one level defined

- **WHEN** a project defines only `[levels.hard]`
- **THEN** simple changes use the runners from `[roles]`

#### Scenario: Unknown runner

- **WHEN** a step names a runner that is not configured
- **THEN** validation fails and names the step

### Requirement: Machine limits file

Machine limits SHALL be read from `~/.config/openspec-boss/machine.toml` with `workers`, `changes_per_project` and `test_runs`, each a positive integer. `boss machine set` SHALL be the only command that writes this file, and `boss doctor` SHALL show the limits in effect and where they come from.

#### Scenario: No file

- **WHEN** the file does not exist
- **THEN** the default limits apply and doctor says so

#### Scenario: Invalid value

- **WHEN** a limit is zero or not an integer
- **THEN** the default limits apply, doctor and status name the error, and no run is stopped

### Requirement: Parallel configuration of a project

`boss.toml` SHALL accept an optional `[parallel]` table with `max_changes`, which can only lower the machine limit, `setup` as the command that prepares a worktree, and `worktree_dir`. Invalid values or unknown keys SHALL fail with a named parallel-config error.

#### Scenario: Project stays serial

- **WHEN** the machine allows two changes and the project sets `max_changes = 1`
- **THEN** this project builds one change at a time in its checkout

#### Scenario: Higher than the machine

- **WHEN** a project sets a value above the machine limit
- **THEN** the machine limit applies
