#!/usr/bin/env bash
# Seldon judge runner via xAI Grok Build.
#
# Two backends (SELDON_GROK_BACKEND=cli|bridge; default: cli):
#   cli     — `grok` CLI on PATH, or $GROK_BINARY (works in any host or shell;
#             `npm i -g @xai-official/grok`). Runs headless with the read-only `explore`
#             agent in two phases: an investigation that must call tools, then a resume
#             of that session under `--json-schema`, so the verdict shape is constrained
#             by Grok. "Must call tools" is checked by turn count (num_turns > 1): a
#             heuristic that proves tool calls happened, not that every citation was read.
#   bridge  — `grok-bridge.mjs` from the Grok Build plugin for Claude Code
#             (https://github.com/xai-org/grok-build-plugin-cc, `/grok-build:check`).
#             Opt-in only, never auto-selected: the bridge runs Grok's default agent
#             (shell and web tools available, auto-approved) and cannot be restricted
#             to the `explore` agent, so do not use it on plans you do not trust.
#
# Optional: JUDGE_MODEL, JUDGE_REASONING (low|medium|high; default: Grok's own default).
#           SELDON_GROK_TIMEOUT — seconds before a review run is stopped (default 900).
#           SELDON_GROK_REQUIRE_TOOLS=0 accepts a verdict given without any tool call
#           (default: rejected as unverified, then retried SELDON_GROK_RETRIES times, default 1).
#           SELDON_GROK_PROBE_TIMEOUT — seconds allowed for each preflight command
#           (`grok --help`, `grok models`, `grok --version`; default 30).
#           Every grok/node process runs in its own process group. When it ends, times
#           out, or this script is interrupted, anything left in that group gets SIGTERM
#           and, 5 s later, SIGKILL — nothing outlives the runner.
#           SELDON_GROK_JSON_SCHEMA=0 drops `--json-schema` (cli backend) and relies on
#           the prompt alone; the verdict is still validated before it is printed.
#
# Usage:
#   bash scripts/grok.sh [--focus balanced|architecture|evaluation|product|operations|safety] \
#        <plan-file> [supporting-file ...]
#   bash scripts/grok.sh --probe      # exit 0 if a usable backend exists, 1 otherwise
#
# Output contract (identical for both backends):
#   stdout — exactly one JSON object matching ../seldon.schema.json, newline-terminated.
#   stderr — diagnostics only. Non-zero exit on any failure.

set -euo pipefail

# --- Config ---
BACKEND="${SELDON_GROK_BACKEND:-auto}"
# Grok accepts low|medium|high. `xhigh` is the codex runner's default, so map it down
# rather than fail when one JUDGE_REASONING is exported for several judges.
JUDGE_REASONING="${JUDGE_REASONING:-}"
if [[ "$JUDGE_REASONING" == "xhigh" ]]; then
  echo "[seldon] JUDGE_REASONING=xhigh is not a Grok effort level; using high" >&2
  JUDGE_REASONING="high"
fi
TIMEOUT_SECS="${SELDON_GROK_TIMEOUT:-900}"
PROBE_TIMEOUT="${SELDON_GROK_PROBE_TIMEOUT:-30}"
for value in "$TIMEOUT_SECS" "$PROBE_TIMEOUT"; do
  case "$value" in ''|*[!0-9]*|0)
    echo "SELDON_GROK_TIMEOUT and SELDON_GROK_PROBE_TIMEOUT must be positive numbers of seconds" >&2; exit 1 ;;
  esac
done
KILL_GRACE=5
# A Grok run that never calls a tool has not read the workspace; on grok 1.0.106 such
# answers were observed citing files that do not exist. By default they are rejected and
# the review is retried (cli backend; the bridge reports no turn count).
REQUIRE_TOOLS="${SELDON_GROK_REQUIRE_TOOLS:-1}"
RETRIES="${SELDON_GROK_RETRIES:-1}"
case "$RETRIES" in ''|*[!0-9]*) echo "SELDON_GROK_RETRIES must be a non-negative integer" >&2; exit 1 ;; esac

# --- Temporary files and cleanup ---
# macOS mktemp ignores $TMPDIR (it uses the per-user /var/folders directory), which
# sandboxes often block; honour $TMPDIR when it is set and usable, else use the
# system default (GNU mktemp honours $TMPDIR, so it is unset for the fallback).
tmpfile() { mktemp "${TMPDIR:-/tmp}"/seldon.XXXXXXXX 2>/dev/null || env -u TMPDIR mktemp; }
prompt_file="$(tmpfile)"; stderr_file="$(tmpfile)"; raw_file="$(tmpfile)"
timeout_flag="$(tmpfile)"; probe_out="$(tmpfile)"; probe_err="$(tmpfile)"
ACTIVE_GROUP=""; ACTIVE_WATCHER=""

# Stop every process left in process group $1: SIGTERM, then SIGKILL after KILL_GRACE.
# Uses only the shell's kill (`kill -0 -- -PGID` succeeds while any member is alive),
# so cleanup does not depend on pgrep or other external tools.
stop_group() {
  local group="$1" ticks=0
  kill -0 -- "-$group" 2>/dev/null || return 0
  kill -TERM -- "-$group" 2>/dev/null || true
  while kill -0 -- "-$group" 2>/dev/null && (( ticks < KILL_GRACE * 10 )); do
    sleep 0.1; ticks=$((ticks + 1))
  done
  kill -KILL -- "-$group" 2>/dev/null || true
}

cleanup() {
  [[ -n "$ACTIVE_WATCHER" ]] && kill "$ACTIVE_WATCHER" 2>/dev/null
  [[ -n "$ACTIVE_GROUP" ]] && stop_group "$ACTIVE_GROUP"
  rm -f "$prompt_file" "$stderr_file" "$raw_file" "$timeout_flag" "$probe_out" "$probe_err"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# run_bounded <seconds> <stdout-file> <stderr-file> <command...>
# Runs the command in its own process group (macOS ships no `timeout`). When it ends,
# leftover group members are stopped; after <seconds> the group gets SIGTERM, then
# SIGKILL after KILL_GRACE, so a command that ignores SIGTERM cannot block the caller.
# Returns the command's status, or 124 on timeout.
run_bounded() {
  local secs="$1" out="$2" err="$3" pid watcher rc=0
  shift 3
  : > "$timeout_flag"
  set -m                       # background job => its own process group (pgid = pid)
  "$@" </dev/null >"$out" 2>"$err" &
  pid=$!
  set +m
  ACTIVE_GROUP="$pid"
  (
    trap 'kill "$s" 2>/dev/null; exit 0' TERM
    sleep "$secs" & s=$!; wait "$s" || exit 0
    echo timeout > "$timeout_flag"
    kill -TERM -- "-$pid" 2>/dev/null
    sleep "$KILL_GRACE" & s=$!; wait "$s" || exit 0
    kill -KILL -- "-$pid" 2>/dev/null
  ) >/dev/null 2>&1 &
  watcher=$!
  ACTIVE_WATCHER="$watcher"
  wait "$pid" || rc=$?
  # The watcher may already have finished (timeout path); under set -e a failed kill must not abort.
  kill "$watcher" 2>/dev/null || true
  wait "$watcher" 2>/dev/null || true
  ACTIVE_WATCHER=""
  stop_group "$pid"            # children the command left behind
  ACTIVE_GROUP=""
  [[ -s "$timeout_flag" ]] && rc=124
  return "$rc"
}

# probe <command...>: a preflight command bounded by PROBE_TIMEOUT. Output is left in
# $probe_out / $probe_err; a timeout is reported here.
probe() {
  local rc=0
  run_bounded "$PROBE_TIMEOUT" "$probe_out" "$probe_err" "$@" || rc=$?
  (( rc == 124 )) && echo "'$*' did not finish within ${PROBE_TIMEOUT}s (SELDON_GROK_PROBE_TIMEOUT)" >&2
  return "$rc"
}

# --- Backend discovery ---
find_bridge() {
  local candidate
  candidate="$(find ~/.claude/plugins -name "grok-bridge.mjs" -path "*/scripts/*" 2>/dev/null | head -1)"
  [[ -n "$candidate" ]] && { echo "$candidate"; return; }
  return 1
}

find_cli() {
  # GROK_BINARY is the override the Grok Build plugin itself honours.
  command -v "${GROK_BINARY:-grok}" 2>/dev/null
}

# The CLI backend needs every one of these flags. Probe the binary's help text so an
# old or unrelated `grok` on PATH is never selected blindly.
REQUIRED_FLAGS=(--prompt-file --cwd --agent --tools --always-approve --sandbox --json-schema
                --output-format --resume --disable-web-search --no-memory --no-subagents)
probe_cli() {
  local bin="$1" flag
  probe "$bin" --help || { echo "'$bin --help' failed" >&2; return 1; }
  for flag in "${REQUIRED_FLAGS[@]}"; do
    grep -q -- "$flag" "$probe_out" || { echo "grok CLI at $bin lacks '$flag'" >&2; return 1; }
  done
}

# `grok models` exits 0 even when signed out, so both its status and its text are
# checked (grok 1.0.106 prints "You are not authenticated."). XAI_API_KEY is the
# documented headless credential and counts as signed in.
probe_auth() {
  local bin="$1"
  [[ -n "${XAI_API_KEY:-}" ]] && return 0
  probe "$bin" models || { echo "'$bin models' failed: $(cat "$probe_out" "$probe_err" | head -1)" >&2; return 1; }
  if grep -qi "not authenticated" "$probe_out" "$probe_err"; then
    echo "grok CLI at $bin is not signed in — run 'grok login' or export XAI_API_KEY" >&2
    return 1
  fi
}

GROK_CLI=""
GROK_BRIDGE=""
case "$BACKEND" in
  auto|cli)
    BACKEND="cli"
    GROK_CLI="$(find_cli)" || { echo "No usable Grok backend: grok CLI not found on PATH (or at \$GROK_BINARY) — npm i -g @xai-official/grok" >&2; exit 1; }
    probe_cli "$GROK_CLI" || exit 1
    probe_auth "$GROK_CLI" || exit 1 ;;
  bridge)
    GROK_BRIDGE="$(find_bridge)" || { echo "grok-bridge.mjs not found — install the Grok Build plugin and run /grok-build:check" >&2; exit 1; }
    command -v node >/dev/null 2>&1 || { echo "the Grok bridge needs node on PATH" >&2; exit 1; }
    # The bridge shells out to the same grok binary, so it must exist and be signed in.
    GROK_CLI="$(find_cli)" || { echo "the Grok bridge needs the grok CLI on PATH (or at \$GROK_BINARY)" >&2; exit 1; }
    probe_auth "$GROK_CLI" || exit 1
    echo "[seldon] WARNING: bridge backend runs Grok's default agent with auto-approved tools (no explore-agent or web-tool restriction); use the cli backend for untrusted plans" >&2 ;;
  *)
    echo "Unknown SELDON_GROK_BACKEND: $BACKEND (expected cli|bridge)" >&2; exit 1 ;;
esac

if [[ "$BACKEND" == "cli" ]]; then
  version="$GROK_CLI"
  probe "$GROK_CLI" --version && version="$(head -1 "$probe_out")"
  echo "[seldon] backend=cli ($version)" >&2
else
  echo "[seldon] backend=bridge ($GROK_BRIDGE)" >&2
fi

# `--probe`: report whether a usable backend exists (exit 0) without running a review.
# validate.sh uses this so auto judge selection applies the same compatibility rules.
[[ "${1:-}" == "--probe" ]] && exit 0

# --- Argument parsing ---
usage() {
  echo "Usage: $0 [--focus balanced|architecture|evaluation|product|operations|safety] <plan-file> [supporting-file ...]" >&2
  exit "${1:-1}"
}

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
schema_path="$script_dir/../seldon.schema.json"
[[ -f "$schema_path" ]] || schema_path="$script_dir/seldon.schema.json"
[[ -f "$schema_path" ]] || { echo "seldon.schema.json not found in skill root or scripts/" >&2; exit 1; }
focus="balanced"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --focus)
      [[ $# -lt 2 ]] && { echo "Missing value for --focus" >&2; usage; }
      focus="$2"; shift 2 ;;
    --help|-h) usage 0 ;;
    --) shift; break ;;
    -*) echo "Unknown option: $1" >&2; usage ;;
    *) break ;;
  esac
done

[[ $# -lt 1 ]] && usage

case "$focus" in
  balanced|architecture|evaluation|product|operations|safety) ;;
  *) echo "Unsupported focus: $focus" >&2; usage ;;
esac

# --- Read files ---
primary_plan="$1"; shift
[[ -f "$primary_plan" ]] || { echo "Missing file: $primary_plan" >&2; exit 1; }
plan_content="$(cat "$primary_plan")"

supporting_content=""
for path in "$@"; do
  [[ -f "$path" ]] || { echo "Missing file: $path" >&2; exit 1; }
  supporting_content+="--- $path ---"$'\n'"$(cat "$path")"$'\n\n'
done

schema="$(cat "$schema_path")"

# --- Focus instructions ---
case "$focus" in
  architecture) focus_inst='Emphasize architecture and implementation realism. Be strict about service boundaries, dependency sprawl, migration risk, and hidden integration work.' ;;
  evaluation)   focus_inst='Emphasize evaluation rigor and observability. Be strict about measurable success criteria, regression detection, and testability.' ;;
  product)      focus_inst='Emphasize product risk and delivery quality. Be strict about user-visible failure modes, sequencing, and scope realism.' ;;
  operations)   focus_inst='Emphasize rollout and operational durability. Be strict about ownership, alerting, rollback, failure handling, and maintenance burden.' ;;
  safety)       focus_inst='Emphasize safety, privacy, and security. Be strict about hallucination controls, citation integrity, access assumptions, and unsafe fallback behavior.' ;;
  *)            focus_inst='Keep the review balanced across repo fit, correctness, sequencing, evaluation, operations, and safety. Prioritize concrete evidence over speculation.' ;;
esac

workspace_root="$(git rev-parse --show-toplevel 2>/dev/null || pwd -P)"

# --- Build prompt (shared) ---
# Two-phase (cli backend, schema on): phase 1 writes investigation notes, not the verdict
# — the verdict is produced once, in phase 2, under --json-schema. Single-phase modes
# (schema off, bridge) ask for the JSON verdict directly.
if [[ "$BACKEND" == "cli" && "${SELDON_GROK_JSON_SCHEMA:-1}" != "0" ]]; then
  task_intro="You are an independent plan reviewer. This is the investigation step: read the plan
and open the workspace files needed to verify its claims. Review only; do not modify files."
  output_section="Reply with concise investigation notes, not a verdict and not JSON (you will be
asked for the structured verdict next, in this same session):
- Each claim you checked: the path:line you opened and what it actually shows.
- Each problem found: severity (critical/high/medium/low), why it matters, evidence (path:line).
- Strengths worth keeping, and open questions you could not settle."
else
  task_intro="You are an independent plan reviewer. Read the plan, inspect the workspace files needed
to verify its claims, then return ONLY valid JSON matching the provided schema — no
markdown fences, no wrapping text, no extra keys. Review only; do not modify files."
  output_section="Output schema (return JSON matching this exactly):
$schema"
fi

cat > "$prompt_file" << EOF
$task_intro

Verify before you write. The workspace root is $workspace_root. You have read_file,
list_dir and grep: use them. Paths in the plan may be relative to a subdirectory, so
locate each file with list_dir or grep first. You know nothing about this repository
except what those tools return — never describe a file's contents, flags, exit codes
or model names from memory. Cite only files you opened, with their real paths, and
label anything you could not check as unverified. Do not answer until you have opened,
with read_file, every workspace file the plan names: an answer given before any tool
call is rejected and the review is run again.

Focus: $focus. $focus_inst

Plan file ($primary_plan):
$plan_content

${supporting_content:+Supporting files:
$supporting_content}

$output_section
EOF

# --- Run backend; each writes its raw stdout to $raw_file ---
fail_run() {
  [[ -s "$timeout_flag" ]] && echo "grok timed out after ${TIMEOUT_SECS}s (raise SELDON_GROK_TIMEOUT to allow longer reviews)" >&2
  echo "$1" >&2
  cat "$stderr_file" >&2
  # Grok reports headless failures as {"type":"error",...} on stdout.
  [[ -s "$raw_file" ]] && cat "$raw_file" >&2
  exit 1
}

if [[ "$BACKEND" == "cli" ]]; then
  # The read-only recipe the Grok Build plugin uses for /grok-build:critique — the
  # `explore` agent inside the `read-only` sandbox, auto-approved because a headless
  # run has no approver — tightened further. On grok 1.0.106 `explore` still carries
  # X search and image/video generation tools, so --tools limits the judge to the
  # three it needs (verified: the agent then reports exactly read_file, list_dir,
  # grep; MCP servers from the user's config are not exposed). Web tools, subagents
  # and cross-session memory are switched off.
  common_args=(--cwd "$workspace_root"
               --agent explore --tools read_file,list_dir,grep
               --always-approve --sandbox read-only
               --disable-web-search --no-memory --no-subagents)
  [[ -n "${JUDGE_MODEL:-}" ]] && common_args+=(--model "$JUDGE_MODEL")
  [[ -n "$JUDGE_REASONING" ]] && common_args+=(--reasoning-effort "$JUDGE_REASONING")
  # Phase 1 always runs without --json-schema: on grok 1.0.106 a schema-constrained run
  # almost never calls a tool (1 of 12 live runs did), while the same prompt without it
  # read the workspace in 3 of 3. With the schema on (the default), phase 2 resumes the
  # phase-1 session and asks for the verdict under --json-schema.
  run_cmd=("$GROK_CLI" --prompt-file "$prompt_file" "${common_args[@]}" --output-format json)
  run_label="grok failed:"
  if [[ "${SELDON_GROK_JSON_SCHEMA:-1}" != "0" ]]; then
    output_mode="investigate"
  else
    output_mode="cli-text"
  fi
else
  # `run` is read-only unless --write is passed (the bridge adds --always-approve
  # and --sandbox read-only itself).
  bridge_args=(run --json --cwd "$workspace_root" --prompt-file "$prompt_file")
  output_mode="bridge"
  [[ -n "${JUDGE_MODEL:-}" ]] && bridge_args+=(--model "$JUDGE_MODEL")
  [[ -n "$JUDGE_REASONING" ]] && bridge_args+=(--effort "$JUDGE_REASONING")
  run_cmd=(node "$GROK_BRIDGE" "${bridge_args[@]}"); run_label="grok bridge failed:"
fi

# --- Shared post-processing: take the final response, validate against schema, emit ---
# Only the run's final response may supply the verdict — never an object quoted in a
# tool result, an earlier message, an example, or an error payload. What counts as the
# final response depends on what was asked for:
#   cli     stdout is one JSON result object (grok 1.0.106, --output-format json):
#             {"type":"result","is_error":false,"result":"<response text>",
#              "num_turns":N,"sessionId":"…", …}.
#             Default: phase 1 ("investigate") must be a successful result with
#             num_turns > 1 (it called tools) and a session id; it yields no verdict.
#             Phase 2 resumes that session with --json-schema and the verdict MUST be
#             its "structured_output" — a missing or null one fails and the response
#             text is never consulted. With SELDON_GROK_JSON_SCHEMA=0 there is one
#             phase: tool use is required and the verdict comes from the response text.
#   bridge  stdout is {"status":0,"rawOutput":"<response text>", …}.
# Response text (schema-off and bridge only) may open with the agent's narration, so
# the verdict must be what it ENDS with: the whole text, a closing fenced block, or a trailing JSON object, with
# nothing after it. A bare verdict object on stdout, without the result object around
# it, is rejected too. Anything else is rejected: no search through other fields, lines or earlier fences.
# Validation uses `jsonschema` when importable; otherwise a dependency-free checker
# that covers everything seldon.schema.json uses (type, required, enum, bounds,
# additionalProperties, items, $ref into $defs). Either way, schema-invalid
# verdicts exit non-zero instead of being passed to the caller as valid.
# extract_verdict <mode>: sets $content (for "investigate": the phase-1 session id).
# Exit 1 = failure; 3 = answered without any tool call.
extract_verdict() {
content="$(python3 - "$raw_file" "$schema_path" "$1" <<'PY'
import sys, json, os
for s in (sys.stdout, sys.stderr):
    if hasattr(s, "reconfigure"):
        s.reconfigure(encoding="utf-8", errors="replace")

raw = open(sys.argv[1], encoding="utf-8").read().strip()
mode = sys.argv[3]

def die(msg):
    print(msg, file=sys.stderr)
    sys.exit(1)

def reject_constant(name):
    # The json module accepts NaN, Infinity and -Infinity; JSON and the schema bounds do not.
    die(f"Grok output contains a non-finite number ({name}); not valid JSON")

def loads(text):
    try:
        return json.loads(text, parse_constant=reject_constant)
    except json.JSONDecodeError:
        return None

def is_verdict(obj):
    return isinstance(obj, dict) and "verdict" in obj

def from_text(text):
    """Response text -> the verdict object it ends with, or None."""
    text = text.strip()
    obj = loads(text)
    if obj is None and text.endswith("```"):          # closing fenced block
        body = text[:-3]
        start = body.rfind("```")
        if start != -1:
            block = body[start + 3:].strip()
            if block[:4].lower() == "json":
                block = block[4:]
            obj = loads(block)
    elif obj is None and text.endswith("}"):          # narration, then the object
        decoder, pos = json.JSONDecoder(parse_constant=reject_constant), text.find("{")
        while pos != -1 and obj is None:
            try:
                candidate, end = decoder.raw_decode(text, pos)
                if end == len(text):
                    obj = candidate
            except json.JSONDecodeError:
                pass
            pos = text.find("{", pos + 1)
    return obj if is_verdict(obj) else None

top = loads(raw)
data = None

def require_result(top):
    if not isinstance(top, dict):
        die("Grok output is not a single JSON object. First 400 chars:\n" + raw[:400])
    if top.get("type") != "result" or top.get("is_error") or top.get("error"):
        detail = top.get("message") or top.get("error") or top.get("result") or f"type={top.get('type')!r}"
        die("Grok did not return a successful result: " + str(detail)[:400])
    usage = top.get("usage") if isinstance(top.get("usage"), dict) else {}
    cost = top.get("total_cost_usd")
    print(f"[seldon] grok result: turns={top.get('num_turns')} models={','.join(top.get('modelUsage') or {}) or '?'}"
          f" reasoning_tokens={usage.get('reasoning_tokens', '?')} output_tokens={usage.get('output_tokens', '?')}"
          f" duration_ms={top.get('duration_ms', '?')}"
          + (f" cost_usd={cost:.4f}" if isinstance(cost, (int, float)) and not isinstance(cost, bool) else ""), file=sys.stderr)

def require_tool_use(top):
    # Evidence of tool use is num_turns, an integer above 1: a single turn means the agent
    # answered without calling a tool (grok 1.0.106). Missing or malformed counts prove
    # nothing and are treated the same way. This shows tools were called, not which files
    # were read or that each citation is right.
    turns = top.get("num_turns")
    if isinstance(turns, int) and not isinstance(turns, bool) and turns > 1:
        return
    what = "in a single turn" if type(turns) is int and turns == 1 else f"with no usable turn count (num_turns={turns!r})"
    if os.environ.get("SELDON_GROK_REQUIRE_TOOLS", "1") != "0":
        print(f"Grok answered {what}, so there is no proof it opened any workspace file; its evidence is unverified", file=sys.stderr)
        sys.exit(3)
    print(f"[seldon] WARNING: Grok answered {what}; treat its evidence as unverified", file=sys.stderr)

if mode == "investigate":
    # Phase 1 yields no verdict: only proof that it read the workspace, and its session.
    require_result(top)
    require_tool_use(top)
    session = top.get("sessionId") or top.get("session_id")
    if not isinstance(session, str) or not session.strip():
        die("Grok result carries no session id; cannot resume it for the verdict")
    print(session.strip())
    sys.exit(0)

if not isinstance(top, dict):
    die("Grok output is not a single JSON object. First 400 chars:\n" + raw[:400])
elif mode in ("cli-schema", "cli-text"):
    require_result(top)
    if mode == "cli-text":
        require_tool_use(top)        # phase 2 (cli-schema) answers from phase 1: one turn is expected
    if mode == "cli-schema":
        data = top.get("structured_output", top.get("structuredOutput"))
        if not is_verdict(data):
            die("Grok returned no structured verdict although --json-schema was given "
                f"(structured_output is {type(data).__name__}); the response text is not used")
    elif isinstance(top.get("result"), str):
        data = from_text(top["result"])
else:  # bridge
    if top.get("status") != 0:
        die(f"Grok bridge reported status {top.get('status')!r}")
    if isinstance(top.get("rawOutput"), str):
        data = from_text(top["rawOutput"])

if data is None:
    hint = f" (top-level keys: {sorted(top)})" if isinstance(top, dict) else ""
    die(f"No verdict JSON in Grok's final response{hint}. First 400 chars:\n{raw[:400]}")

schema = json.load(open(sys.argv[2], encoding="utf-8"))

def fallback_errors(node, inst, path, root):
    if "$ref" in node:
        target = root
        for part in node["$ref"].lstrip("#/").split("/"):
            target = target[part]
        yield from fallback_errors(target, inst, path, root); return
    t = node.get("type")
    types = {"object": dict, "array": list, "string": str, "number": (int, float), "boolean": bool}
    if t and (not isinstance(inst, types[t]) or (t == "number" and isinstance(inst, bool))):
        yield f"{path or '<root>'}: expected {t}"; return
    if "enum" in node and inst not in node["enum"]:
        yield f"{path}: {inst!r} not in {node['enum']}"
    if isinstance(inst, str) and len(inst) < node.get("minLength", 0):
        yield f"{path}: shorter than minLength {node['minLength']}"
    if isinstance(inst, (int, float)) and not isinstance(inst, bool):
        if "minimum" in node and inst < node["minimum"]: yield f"{path}: below minimum {node['minimum']}"
        if "maximum" in node and inst > node["maximum"]: yield f"{path}: above maximum {node['maximum']}"
    if isinstance(inst, dict):
        for key in node.get("required", []):
            if key not in inst: yield f"{path or '<root>'}: missing required '{key}'"
        props = node.get("properties", {})
        if node.get("additionalProperties") is False:
            for key in inst:
                if key not in props: yield f"{path or '<root>'}: unexpected property '{key}'"
        for key, sub in props.items():
            if key in inst: yield from fallback_errors(sub, inst[key], f"{path}.{key}" if path else key, root)
    if isinstance(inst, list) and "items" in node:
        for i, item in enumerate(inst):
            yield from fallback_errors(node["items"], item, f"{path}[{i}]", root)

try:
    from jsonschema import Draft202012Validator
    errors = [f"{'.'.join(str(p) for p in e.path) or '<root>'}: {e.message}"
              for e in Draft202012Validator(schema).iter_errors(data)]
except ImportError:
    errors = list(fallback_errors(schema, data, "", schema))

if errors:
    print(f"Output violates seldon.schema.json ({len(errors)} error(s)):", file=sys.stderr)
    for err in errors[:10]:
        print("  - " + err, file=sys.stderr)
    sys.exit(1)
print(json.dumps(data, ensure_ascii=False, indent=2, allow_nan=False))
PY
)"
}

# --- Run, extract, retry a review that never read the workspace ---
attempt=0
while :; do
  run_bounded "$TIMEOUT_SECS" "$raw_file" "$stderr_file" "${run_cmd[@]}" || fail_run "$run_label"
  [[ -s "$raw_file" ]] || fail_run "grok produced no output:"
  rc=0; extract_verdict "$output_mode" || rc=$?
  (( rc == 0 )) && break
  if (( rc == 3 && attempt < RETRIES )); then
    attempt=$((attempt + 1))
    echo "[seldon] retrying the review ($attempt/$RETRIES)" >&2
    continue
  fi
  (( rc == 3 )) && echo "Giving up: set SELDON_GROK_REQUIRE_TOOLS=0 to accept such a verdict anyway, or raise SELDON_GROK_RETRIES" >&2
  exit 1
done

if [[ "$output_mode" == "investigate" ]]; then
  # Phase 2: resume the session that read the workspace and ask for the structured verdict.
  session_id="$content"
  cat > "$prompt_file" << 'EOF'
Return your final verdict now as JSON matching the output schema, built from your
investigation notes above. Base every finding only on workspace files you opened with your
tools earlier in this session, and cite their real paths (path:line where you can). Use
blocking findings only for issues that materially threaten the plan. Mark anything you did
not verify as unverified.
EOF
  run_bounded "$TIMEOUT_SECS" "$raw_file" "$stderr_file" \
    "$GROK_CLI" -r "$session_id" --prompt-file "$prompt_file" "${common_args[@]}" --json-schema "$schema" \
    || fail_run "grok failed (verdict phase):"
  [[ -s "$raw_file" ]] || fail_run "grok produced no output (verdict phase):"
  extract_verdict cli-schema || exit 1
fi

# Never report success without a verdict on stdout.
[[ -n "$content" ]] || { echo "internal error: no verdict to print" >&2; exit 1; }
printf '%s\n' "$content"
