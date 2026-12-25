# codex-native-runner Specification

## Purpose

Run Codex CLI as a native Herdr runner alongside Claude Code and OpenCode, with
apply/session/tab starts, bypass mode, engine spellings, model pinning and
honest policy/doctor reporting.

## Requirements

### Requirement: Native Codex runner transport

The runtime SHALL support `kind = "codex"` as a Herdr-native runner for apply,
`boss session`, plan tabs and review tabs. Every native Codex start SHALL pass
`--kind codex` to Herdr and SHALL NOT use the ACP transport.

#### Scenario: Codex apply dispatches natively

- **WHEN** a change is dispatched with a runner whose `kind` is `codex`
- **THEN** the runtime starts the Herdr agent with `--kind codex`

#### Scenario: Codex role tabs start natively

- **WHEN** `boss plan start` or `boss review start` resolves a runner whose
  `kind` is `codex`
- **THEN** the role tab is created and started with Herdr kind `codex`

#### Scenario: Codex session starts natively

- **WHEN** `boss session` resolves a runner whose `kind` is `codex`
- **THEN** it creates a native Codex tab through Herdr

### Requirement: Codex start arguments

For `kind = "codex"`, the runtime SHALL map `model` to `--model <value>`,
`effort` to `--config model_reasoning_effort=<value>`, and an optional runner
`profile` to `--profile <value>`. It SHALL refuse duplicate model, effort or
profile flags in explicit `args`.

#### Scenario: Model and effort mapped

- **WHEN** a Codex runner declares `model = "gpt-6.3-astra"` and
  `effort = "high"`
- **THEN** its start arguments include `--model gpt-6.3-astra` and
  `--config model_reasoning_effort=high`

#### Scenario: Optional profile mapped

- **WHEN** a Codex runner declares `profile = "work"`
- **THEN** its native start arguments include `--profile work`

#### Scenario: Duplicate flag refused

- **WHEN** a Codex runner declares `effort` and also passes
  `model_reasoning_effort` in `args`
- **THEN** runner validation fails before any tab or state is created

#### Scenario: Tab adapter uses runner fields

- **WHEN** a Codex plan or review tab starts from a runner with `model` and
  `effort`
- **THEN** the tab's start arguments carry the mapped model and effort without
  requiring them in `args`

### Requirement: Codex bypass mode

Native Codex starts SHALL default to
`--dangerously-bypass-approvals-and-sandbox` for apply, session, plan and
review starts. An explicit sandbox, approval or bypass flag in runner `args`
SHALL take precedence and SHALL NOT be duplicated.

#### Scenario: Default bypass applied

- **WHEN** a Codex runner starts without sandbox or approval flags in `args`
- **THEN** the start arguments include
  `--dangerously-bypass-approvals-and-sandbox`

#### Scenario: Explicit flags take precedence

- **WHEN** a Codex runner's `args` include `--sandbox workspace-write`
- **THEN** the runtime keeps that explicit sandbox flag and does not add the
  default bypass flag

#### Scenario: Bypass is not duplicated

- **WHEN** a Codex runner's `args` already include
  `--dangerously-bypass-approvals-and-sandbox`
- **THEN** the runtime passes it once

### Requirement: Codex engine spellings

The engine adapter SHALL resolve Codex OpenSpec spellings as
`$openspec-explore` and `$openspec-propose`; the existing apply template remains
`$openspec-apply-change {change}`. The plan prompt gate SHALL accept the Codex
explore spelling for a Codex runner and reject `/opsx-` and `/opsx:` spellings.

#### Scenario: Codex explore spelling

- **WHEN** the runtime resolves the explore command for engine `codex`
- **THEN** it returns `$openspec-explore`

#### Scenario: Codex propose spelling

- **WHEN** the runtime resolves the propose command for engine `codex`
- **THEN** it returns `$openspec-propose`

#### Scenario: Wrong spelling rejected

- **WHEN** a Codex plan prompt begins with `/opsx-explore` or `/opsx:explore`
- **THEN** plan start fails with `plan_prompt_engine`

#### Scenario: Plan prompt uses Codex spellings

- **WHEN** a Codex plan tab succeeds
- **THEN** its first prompt begins with `$openspec-explore`, and the later
  propose prompt in the same session begins with `$openspec-propose`

### Requirement: Codex model verification status

The runtime SHALL read a Codex session model record when available and report
`confirmed`, `mismatch`, or `unverifiable` consistently with other native
kinds. It SHALL NOT report `confirmed` without a readable session record.

#### Scenario: Readable Codex record confirms

- **WHEN** a Codex session record readable by the runtime names the declared
  model
- **THEN** the model status is reported as confirmed with its source

#### Scenario: Missing record stays unverifiable

- **WHEN** no readable Codex session record is available
- **THEN** the model status is `unverifiable`, not `confirmed`

#### Scenario: Quota apply continues while unverifiable

- **WHEN** a quota Codex apply is unverifiable
- **THEN** the apply continues and status labels the model as unverifiable, not
  as a confirmed fact

### Requirement: Codex model pinning and metadata

The runtime SHALL treat a native `codex` runner with a declared `model` as
model-pinned and SHALL report its `[models]` provider, vendor and billing
metadata. A subscription-backed model SHALL be usable with `billing = "quota"`.
Native Codex starts SHALL pass the declared model and effort arguments and
verify them after the first answer rather than refusing before the prompt.

#### Scenario: Codex counts as pinned

- **WHEN** a Codex runner declares `model = "gpt-6.3-astra"`
- **THEN** model checks treat it as pinned and `boss model list` does not report it as unpinned

#### Scenario: Vendor and billing metadata reported

- **WHEN** a Codex runner's model has a `[models]` entry with provider, vendor
  and billing
- **THEN** `boss model list` and `boss model check` report that provider,
  vendor and billing metadata for the runner

#### Scenario: Subscription quota model dispatches

- **WHEN** a Codex runner uses a catalog entry with `billing = "quota"`
- **THEN** dispatch is allowed without a pre-prompt confirmation

### Requirement: Codex doctor diagnostics

The runtime SHALL NOT claim an enforced command-pattern deny list for a native
Codex runner under bypass mode; the bypass boundary is documented as the
actual harness boundary. `boss doctor` SHALL report a missing Codex CLI, a
missing or stale Herdr integration and a runner without explicit sandbox or
approval flags as a bypass-boundary warning, read-only, and SHALL NOT write or
modify `~/.codex/config.toml`.

#### Scenario: Doctor reports bypass boundary

- **WHEN** `boss doctor` inspects a Codex runner without an explicit sandbox,
  approval or bypass flag in `args`
- **THEN** the `codex_bypass:<runner>` check is a warning naming bypass mode and
  the unenforced command-pattern deny list

#### Scenario: Doctor checks Codex without writing

- **WHEN** `boss doctor` inspects a Codex runner and its Herdr integration
- **THEN** it reports missing prerequisites or an outdated integration read-only
  and never edits `~/.codex/config.toml`

#### Scenario: Explicit sandbox boundary

- **WHEN** a Codex runner already passes an explicit sandbox, approval or
  bypass flag in `args`
- **THEN** the `codex_bypass:<runner>` check is ok and does not add a duplicate
  bypass flag

### Requirement: Codex documentation parity

The single `boss/SKILL.md`, README and CHANGELOG SHALL document Codex as a
native runner kind with its engine spellings, bypass default,
`model`/`effort`/`profile` fields and `billing = "quota"` subscription usage.

#### Scenario: Boss skill names Codex

- **WHEN** the boss skill is inspected
- **THEN** it names Codex engine spellings, bypass mode and quota billing

#### Scenario: Single skill documentation

- **WHEN** the repository documentation is inspected
- **THEN** Codex native runner behaviour is documented without a second skill

### Requirement: Codex rate-limit nudge suppression

Every native Codex start SHALL pass
`--config notice.hide_rate_limit_model_nudge=true` by default so boss-managed
tabs do not show Codex's low-credit model-switch nudge. The runtime SHALL NOT
modify `~/.codex/config.toml`, and an explicit
`notice.hide_rate_limit_model_nudge` setting in runner `args` SHALL take
precedence without being duplicated.

#### Scenario: Default start suppresses the nudge

- **WHEN** a Codex runner starts without an explicit
  `notice.hide_rate_limit_model_nudge` setting in `args`
- **THEN** its start arguments include
  `--config notice.hide_rate_limit_model_nudge=true` alongside the mapped
  model, effort and bypass default

#### Scenario: Explicit nudge setting takes precedence

- **WHEN** a Codex runner's `args` already set
  `notice.hide_rate_limit_model_nudge`
- **THEN** the runtime keeps that explicit setting and does not add a second
  `notice.hide_rate_limit_model_nudge` argument

#### Scenario: User Codex configuration stays untouched

- **WHEN** the runtime starts a Codex apply, session, plan or review tab
- **THEN** `~/.codex/config.toml` is unchanged and the nudge suppression is
  scoped to the boss-managed start invocation

### Requirement: Codex worker turn settle evidence

The runtime SHALL NOT treat a Codex worker turn as settled from a single Herdr idle/done transition alone when readable Codex session or project activity shows the turn is still running or writing. It SHALL require a quiet/complete evidence check before advancing or pausing, record the observed evidence in state or journal, and judge a turn without readable evidence by Herdr state and progress.

#### Scenario: Early idle with ongoing writes does not settle

- **WHEN** Herdr reports idle for a Codex plan worker but readable session or file activity shows the worker is still writing
- **THEN** the runtime keeps waiting while progress is visible instead of advancing to the artifact check

#### Scenario: Quiet Codex turn settles normally

- **WHEN** a Codex worker finishes and its session and project activity remain quiet through the evidence check
- **THEN** the turn settles and the normal next phase runs

#### Scenario: Unreadable evidence uses existing fallback

- **WHEN** no readable Codex session or activity evidence exists for a worker whose Herdr state is terminal
- **THEN** the runtime uses the Herdr fallback without inventing evidence, and a non-terminal working state keeps waiting or ends as `standstill` instead of settling

#### Scenario: Stuck worker times out

- **WHEN** the worker does not end its turn and shows no progress for the configured standstill time
- **THEN** the outcome is `standstill` with the recorded evidence, while continued activity alone never ends the turn
