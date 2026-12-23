# boss-project-config Specification

## Purpose

Defines the single per-project `boss.toml`: discovery in the project root without
a global config registry, slim operator-owned schema, isolation from other
projects, and validation of missing or tracked configuration.

## Requirements

### Requirement: Project-local configuration only

Each project SHALL use its own gitignored `boss.toml` at the project root as
its only boss configuration. The runtime SHALL NOT read or write a global
`~/.config/openspec-boss/boss.toml`, a global project registry, or shared
runner definitions from another project.

#### Scenario: Resolve from project root

- **WHEN** a boss command runs inside a project or with `--project <path>`
- **THEN** it reads that project's root `boss.toml`

#### Scenario: No global config

- **WHEN** a project has no `boss.toml`
- **THEN** the runtime reports a project-config error instead of falling back to a global boss.toml or another project's config

#### Scenario: Isolation between projects

- **WHEN** one project's operator edits its `boss.toml`
- **THEN** boss commands in another project see no change to their runners, roles or models

### Requirement: Slim project configuration schema

The project `boss.toml` SHALL contain only the project's roles, runners, minimal
model/provider/cost metadata, test command, optional review configuration,
optional `[quota]` thresholds/poll settings and optional `[limits]` round
budgets. Global defaults, project registries, nested profile/agent tables and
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
`max_apply_fix_rounds` and `max_review_rounds`, each a positive integer.
Omitted values SHALL default to 3 test-fix attempts and 5 review rounds, and
the existing `BOSS_MAX_APPLY_FIX_ROUNDS` and `BOSS_MAX_REVIEW_ROUNDS`
environment overrides SHALL win over project configuration.

#### Scenario: Defaults when omitted

- **WHEN** the project has no `[limits]` table
- **THEN** the loop uses 3 test-fix attempts and 5 review rounds per window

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

### Requirement: Agent policy configuration

The project `boss.toml` SHALL accept an optional `[agent]` table with `enabled`, `max_auto_retries` (default 2), `max_auto_extra_rounds` (default 2), `heartbeat_s` (default 600) and optional `notify_command`. Agent policy SHALL be enabled by default only when `roles.boss` is configured; explicit `enabled = false` disables autonomous decisions.

#### Scenario: Defaults when agent table omitted

- **WHEN** a project configures `roles.boss` and omits `[agent]`
- **THEN** autonomous policy is enabled with two retries, two extra rounds per budget occurrence, a 600-second heartbeat interval, and no notifier runs

#### Scenario: Heartbeat interval is configurable

- **WHEN** the project sets `[agent] heartbeat_s = 300`
- **THEN** active-turn heartbeat events use a 300-second slot interval

#### Scenario: Disable autonomous decisions

- **WHEN** the project sets `[agent] enabled = false`
- **THEN** no boss-agent decision is recorded and decision events keep the existing operator-request flow

### Requirement: Agent configuration validation

Invalid types, unknown keys or invalid limits in `[agent]` SHALL fail with a named agent-config error without changing project state.

#### Scenario: Invalid agent settings rejected

- **WHEN** `[agent]` has a negative retry cap, non-integer limit, unknown key or non-boolean `enabled`
- **THEN** configuration validation fails with a named agent-config error without changing project state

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
