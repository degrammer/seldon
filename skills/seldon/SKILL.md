---
name: seldon
description: Use when the user asks to "review my plan", "judge this spec", "verify this design doc", "second opinion on this RFC", "run seldon", or wants an independent verdict on a plan, spec, or design document. Sends the files to an external judge (Anthropic, OpenAI, Codex, or Grok) or performs an inline workspace review, and returns a structured verdict with confidence and findings.
---

# Seldon — Independent Plan Reviewer

Act as an independent reviewer evaluating a plan written by another agent or human. Judge it on its merits — do not co-author, rewrite, or soften findings.

This skill is host-agnostic: it runs the same way in Claude Code, OpenAI Codex, Cursor, and GitHub Copilot CLI. Runner scope differs by judge — the API runners (`anthropic`, `openai`) can only evaluate files explicitly passed to them; the `codex` and `grok` runners and the inline reviewer can traverse the workspace.

## Inputs to gather

Before starting, confirm the following with the user:

- **Plan file** (required): the primary document to review (Markdown, PDF, etc.). If the user does not provide one, ask for it before continuing.
- **Supporting files** (optional): code, tests, configs, or related docs the plan references.
- **Focus mode** (optional, default `balanced`): one of `balanced`, `architecture`, `evaluation`, `product`, `operations`, `safety`.
- **Judge** (optional, default `auto`): one of `auto`, `anthropic`, `openai`, `codex`, `grok`, `inline`.

## Workflow

### Step 1 — Choose a judge

This skill ships with four external judge runners in its own `scripts/` directory, alongside this `SKILL.md`:

| Script | Judge | Default model | Required |
|--------|-------|---------------|----------|
| `scripts/codex.sh` | OpenAI Codex (CLI, or Claude Code companion plugin) | codex default | `codex` CLI on PATH **or** Codex plugin for Claude Code |
| `scripts/grok.sh` | xAI Grok Build (CLI; opt-in Claude Code bridge plugin) | grok default | signed-in `grok` CLI on PATH (`grok login` or `XAI_API_KEY`) |
| `scripts/anthropic.sh` | Anthropic API (Claude) | `claude-sonnet-4-6` | `ANTHROPIC_API_KEY` |
| `scripts/openai.sh` | OpenAI API (GPT) | `gpt-4o` | `OPENAI_API_KEY` |

All four runners depend on the JSON Schema file **`seldon.schema.json`**, which defines the verdict shape (see Step 4). The scripts look for it first in the skill root (next to this `SKILL.md`), then in `scripts/`. If neither location has it, the scripts exit with an error. Verify the schema is present before invoking any runner; if missing, surface this to the user as a setup error rather than retrying.

**Scope of each runner**:
- `codex` — spawns a read-only Codex agent rooted at the caller's git workspace (`git rev-parse --show-toplevel`, falling back to `pwd`). The agent can read other workspace files to verify claims. The plan path itself need not be inside the workspace, but Codex's verification value drops if the workspace is unrelated to the plan. Backend is auto-selected: a compatible `codex` CLI on PATH (`codex exec --output-schema`, so the verdict shape is enforced by Codex itself); inside a Claude Code session only, it falls back to `codex-companion.mjs` from the Codex plugin for Claude Code. Force one with `SELDON_CODEX_BACKEND=cli|companion` (the companion must be requested explicitly outside Claude Code, since it runs with that installation's configuration and credentials).
- `grok` — spawns a read-only Grok Build agent rooted at the same workspace root as `codex`, using a compatible, signed-in `grok` CLI on PATH or at `$GROK_BINARY`: headless `--agent explore --tools read_file,list_dir,grep --sandbox read-only`, with web tools, subagents and cross-session memory switched off, so the agent can only read, list and search. It runs in two phases — an investigation that must call tools, then a resume of that session under `--json-schema` — so the verdict shape is constrained by Grok and comes after an investigation that called tools. Tool use is checked by turn count — evidence that tools were called, not a check of each citation. A second backend, `grok-bridge.mjs run` from the Grok Build plugin for Claude Code, exists for setups without a compatible CLI. The bridge is **opt-in only** (`SELDON_GROK_BACKEND=bridge`) and never auto-selected: it runs Grok's default agent with auto-approved shell and web tools, cannot be limited to the `explore` agent, passes the prompt as a command-line argument and does not constrain the output shape — do not use it on plans you do not trust. Never set `SELDON_GROK_BACKEND=bridge` on the user's behalf; only use it if they ask for the bridge.
- `anthropic` / `openai` — see only the files explicitly passed as arguments; their system prompt states this constraint. Pass all relevant supporting files (schemas, configs, referenced code) as extra arguments if workspace verification matters.

Resolve the judge as follows:

1. If the user picked an explicit judge (`anthropic`, `openai`, `codex`, `grok`, or `inline`), use that and skip the probe.
2. Otherwise (`auto`), probe in this order and pick the first available:
   - `codex` CLI on PATH, or `codex-companion.mjs` found in `~/.claude/plugins` → run `scripts/codex.sh`
   - `bash scripts/grok.sh --probe` exits 0 (compatible, signed-in `grok` CLI) → run `scripts/grok.sh`
   - `ANTHROPIC_API_KEY` is set → run `scripts/anthropic.sh`
   - `OPENAI_API_KEY` is set → run `scripts/openai.sh`
   - None available → fall through to inline review (Step 2 onward).

When invoking a script, resolve the absolute path to this skill's directory and invoke:

```bash
bash <skill-dir>/scripts/<judge>.sh --focus <mode> <plan-file> [supporting-files...]
```

Calling via `bash` keeps the runner working regardless of file mode, so no `chmod +x` step is required.

**Optional environment overrides** read by the scripts:

- `JUDGE_MODEL` — override the default model on any runner.
- `JUDGE_REASONING` — codex (default `xhigh`) and grok (`low`, `medium` or `high`; default: Grok's own default; `xhigh` is mapped to `high`).
- `SELDON_CODEX_BACKEND` — codex only: `cli` or `companion` (default: auto, CLI preferred).
- `SELDON_GROK_BACKEND` — grok only: `cli` (default) or `bridge` (opt-in, weaker safety boundary — see above).
- `SELDON_GROK_JSON_SCHEMA=0` — grok CLI only: drop `--json-schema` and take the verdict from the end of the response text (still validated).
- `SELDON_GROK_TIMEOUT` / `SELDON_GROK_PROBE_TIMEOUT` — grok only: seconds allowed for a review run (default 900) and for each preflight command (default 30).
- `SELDON_GROK_RETRIES` (default 1) / `SELDON_GROK_REQUIRE_TOOLS=0` — grok only: retries when Grok answers without opening any workspace file, or accept such an answer with a warning.
- `GROK_BINARY` — grok only: path to the `grok` executable when it is not on PATH.

Each script returns JSON matching the verdict shape described in Step 4 on stdout. Parse the JSON and skip directly to Step 4.

If the chosen script exits non-zero, surface the stderr verbatim, explain the likely cause (missing schema, missing API key, CLI not signed in, file outside workspace, network failure, etc.), and ask the user whether to retry with a different judge or fall back to inline review. Never silently downgrade.

### Step 2 — Read the plan and workspace context

Reach this step only when running an inline review.

1. Read the primary plan file. Then read each supporting file the user listed.
2. Use Glob, Grep, and Read to verify whether the plan's claims match the actual codebase — file paths, APIs, dependencies, config, schema. Inspect only what is needed; do not explore exhaustively.

### Step 3 — Evaluate against the rubric

| Dimension | What to check |
|-----------|--------------|
| Repo fit | Does the plan match this workspace's code, docs, dependencies, and current state? |
| Technical correctness | Are architecture, APIs, data flows, and dependencies coherent? |
| Scope & sequencing | Are prerequisites identified and rollout steps realistic? |
| Evaluation | Are metrics, tests, and observability adequate for the proposed change? |
| Safety & operations | Are privacy, security, failure modes, and rollback handled? |

Apply the chosen focus mode:

- **balanced** (default): Cover all dimensions evenly. Prioritize concrete evidence over speculation.
- **architecture**: Emphasize implementation realism. Be strict about service boundaries, dependency sprawl, migration risk, and hidden integration work.
- **evaluation**: Emphasize evaluation rigor and observability. Be strict about measurable success criteria, regression detection, and testability.
- **product**: Emphasize product risk and delivery quality. Be strict about user-visible failure modes, sequencing, and scope realism.
- **operations**: Emphasize rollout and operational durability. Be strict about ownership, alerting, rollback, failure handling, and maintenance burden.
- **safety**: Emphasize safety, privacy, and security. Be strict about hallucination controls, citation integrity, access assumptions, and unsafe fallback behavior.

### Step 4 — Report findings

External runners return a JSON object matching `seldon.schema.json` on stdout. Claude then renders it for the user. The schema does **not** include a `Judge` field or a visual confidence bar — those are added by Claude at render time.

Render the result in this exact order:

1. **Judge**: label which runner produced the review (e.g., `inline`, `codex (scripts/codex.sh)`, `grok (scripts/grok.sh)`, `anthropic (scripts/anthropic.sh)`, `openai (scripts/openai.sh)`). This is not in the schema — add it from context.
2. **Verdict**: from the schema `verdict` field — one of `approve`, `approve_with_changes`, `request_major_revision`.
3. **Summary**: from the schema `summary` field.
4. **Confidence**: render the numeric `confidence` score from the schema with the visual bar described below.
5. **Strengths**: from the schema `strengths[]` array.
6. **Blocking findings** (if any): from `blocking_findings[]`.
7. **Non-blocking findings** (if any): from `non_blocking_findings[]`.
8. **Open questions** (if any): from `open_questions[]`.

Format each finding with: severity (`critical` / `high` / `medium` / `low`), title, why it matters, evidence from the workspace, and file references (`path:line` when possible).

#### Confidence bar

Render the confidence score as a 20-segment bar using `█` and `░`. Pick the label by score range:

- `0.90–1.00` → `🟢 High confidence`
- `0.70–0.89` → `🟡 Moderate confidence`
- `0.50–0.69` → `🟠 Low confidence`
- `0.00–0.49` → `🔴 Very low confidence`

Example for `0.82` (16 filled, 4 empty):

```
🟡 Confidence  ████████████████░░░░  0.82  (moderate)
```

## Rules

- Judge independently. Do not defer to the plan author or assume good intent where evidence is missing.
- Use blocking findings only for issues that materially threaten the plan. Do not inflate severity.
- If a claim cannot be verified locally (external APIs, time-sensitive data), say so explicitly in evidence rather than pretending it is confirmed.
- If the plan is solid, return empty findings arrays and an `approve` verdict. Do not manufacture issues.
- Do not rewrite the plan unless the user asks for revisions after seeing the judgment.
- Keep the final answer short and factual.

## Bundled Resources

### Schema (`seldon.schema.json`)

JSON Schema (Draft 2020-12) that defines the verdict object the runners return. Fields: `verdict`, `summary`, `confidence` (numeric 0–1), `strengths[]`, `blocking_findings[]`, `non_blocking_findings[]`, `open_questions[]`. Each finding requires `severity`, `title`, `why_it_matters`, `evidence`, `references[]`. All runners embed the schema in the prompt. The Codex CLI (`--output-schema`) and Grok CLI (`--json-schema`) backends also pass it to the model as an output constraint; the Anthropic and OpenAI runners rely on the prompt alone. Every runner checks the result against the schema before printing it. The `Judge` label and confidence bar are added by Claude at render time and are not part of the schema.

### Scripts (`scripts/`)

External judge runners live next to this `SKILL.md`. Each accepts `--focus <mode> <plan-file> [supporting-files...]` and emits verdict JSON on stdout matching `seldon.schema.json`.

- **`scripts/codex.sh`** — Runs OpenAI Codex as the judge. Prefers the `codex` CLI on PATH (`codex exec --sandbox read-only --output-schema seldon.schema.json`, final message read from `--output-last-message`); falls back to `codex-companion.mjs task --json` from the [Codex plugin for Claude Code](https://github.com/openai/codex-plugin-cc) (`/codex:setup`), parsing the verdict from `rawOutput`. The CLI is only selected if `codex exec --help` advertises every flag the runner uses. Both backends share the prompt, focus instructions, fence-stripping, and a schema check against `seldon.schema.json` — invalid verdicts exit non-zero. Override model with `JUDGE_MODEL`, reasoning effort with `JUDGE_REASONING` (default `xhigh`), backend with `SELDON_CODEX_BACKEND`.
- **`scripts/grok.sh`** — Runs xAI Grok Build as the judge via the `grok` CLI (the `explore` agent limited to `read_file`, `list_dir` and `grep` in the `read-only` sandbox; web tools, subagents and memory off). Reviews run in two phases: first `grok --prompt-file … --agent explore --tools read_file,list_dir,grep --always-approve --sandbox read-only --disable-web-search --no-memory --no-subagents --output-format json` investigates and must call tools; then `grok -r <that session> … --json-schema <schema>` returns the verdict. The split exists because on grok 1.0.106 a run under `--json-schema` almost never calls a tool (1 of 12 live runs did), and those single-turn answers cited files that do not exist; without the schema the same review read the workspace in 3 of 3 runs. The CLI is used only if `grok --help` advertises every flag the runner needs and it is signed in (`grok models` succeeds without reporting "not authenticated", or `XAI_API_KEY` is set). `SELDON_GROK_BACKEND=bridge` switches to `grok-bridge.mjs run --json` from the [Grok Build plugin for Claude Code](https://github.com/xai-org/grok-build-plugin-cc) (opt-in only). Only the run's final response may supply the verdict. The CLI must print one successful JSON result object (`type: result`, not `is_error`). By default the verdict must be the `structured_output` of the second phase — a missing or null one fails, and the response text is never consulted. With `SELDON_GROK_JSON_SCHEMA=0` (and for the bridge's `rawOutput`) the verdict is what the response text ends with: the whole text, a closing fenced block, or a trailing JSON object, with nothing after it. Error results, non-finite numbers (`NaN`, `Infinity`) and objects quoted in other fields, earlier lines or earlier fences are rejected. Every `grok`/`node` process runs in its own process group: a review is bounded by `SELDON_GROK_TIMEOUT` (default 900 s) and each preflight command (`grok --help`, `grok models`, `grok --version`) by `SELDON_GROK_PROBE_TIMEOUT` (default 30 s). When a run ends, times out or the runner is interrupted, anything left in the group gets SIGTERM, then SIGKILL 5 s later. A run that answers without calling any tool (`num_turns` of 1) has not read the workspace — such answers were observed citing files that do not exist — so it is rejected and retried (`SELDON_GROK_RETRIES`, default 1); `SELDON_GROK_REQUIRE_TOOLS=0` accepts it with a warning instead. The verdict is then checked against `seldon.schema.json` — invalid verdicts exit non-zero. `grok.sh --probe` reports availability without running a review. Override model with `JUDGE_MODEL`, reasoning effort with `JUDGE_REASONING`.
- **`scripts/anthropic.sh`** — Calls the Anthropic Messages API. Reads `ANTHROPIC_API_KEY`. Default model `claude-sonnet-4-6` (override with `JUDGE_MODEL`).
- **`scripts/openai.sh`** — Calls the OpenAI Chat Completions API with `response_format=json_object`. Reads `OPENAI_API_KEY`. Default model `gpt-4o` (override with `JUDGE_MODEL`).
- **`scripts/validate.sh`** — End-to-end harness: chooses a judge (auto / explicit), runs it, validates the JSON against `seldon.schema.json` using Python's `jsonschema`, and prints a one-line confidence summary. In auto mode every available judge is a candidate in order (codex → grok → anthropic → openai); a candidate succeeds only if it exits 0 and its output validates against the schema, otherwise the next one runs. It fails only when all candidates fail. Use it for smoke-testing a runner before relying on its output.

All four judge runners share the same post-processing: detect API-level errors, strip markdown fences, verify the body parses as JSON (rejecting `NaN`/`Infinity`), and validate it against `seldon.schema.json` before emitting to stdout. They exit non-zero on any of those failures. The API runners send the request body on stdin, so plans larger than the command-line limit still go through.

Invoke each script via `bash <skill-dir>/scripts/<name>.sh ...` so file mode does not matter; no `chmod +x` step is required.

### Examples (`examples/`)

- **`examples/demo_plan.md`** — Short, runnable plan suitable for smoke-testing any runner.
- **`examples/sample_verdict.json`** — A schema-conforming verdict, useful as a fixture or when teaching the format.

