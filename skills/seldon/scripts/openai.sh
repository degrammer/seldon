#!/usr/bin/env bash
# Seldon judge runner for the OpenAI Chat Completions API (via curl).
# Prerequisites: OPENAI_API_KEY environment variable; python3 on PATH.
# Optional: JUDGE_MODEL overrides the default model.
#
# Usage:
#   bash scripts/openai.sh [--focus balanced|architecture|evaluation|product|operations|safety] \
#        <plan-file> [supporting-file ...]
#
# Emits verdict JSON on stdout matching ../seldon.schema.json.

set -euo pipefail

# --- Config (override via environment) ---
JUDGE_MODEL="${JUDGE_MODEL:-gpt-4o}"

# --- Argument parsing ---
usage() {
  echo "Usage: $0 [--focus balanced|architecture|evaluation|product|operations|safety] <plan-file> [supporting-file ...]" >&2
  exit "${1:-1}"
}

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

[[ -z "${OPENAI_API_KEY:-}" ]] && { echo "OPENAI_API_KEY is not set" >&2; exit 1; }

# --- Read plan file ---
primary_plan="$1"; shift
[[ -f "$primary_plan" ]] || { echo "Missing file: $primary_plan" >&2; exit 1; }
plan_content="$(cat "$primary_plan")"

supporting_content=""
for path in "$@"; do
  [[ -f "$path" ]] || { echo "Missing file: $path" >&2; exit 1; }
  supporting_content+="--- $path ---"$'\n'"$(cat "$path")"$'\n\n'
done

# --- Focus instructions ---
case "$focus" in
  architecture) focus_inst="Emphasize architecture and implementation realism. Be strict about service boundaries, dependency sprawl, migration risk, and hidden integration work." ;;
  evaluation)   focus_inst="Emphasize evaluation rigor and observability. Be strict about measurable success criteria, regression detection, and testability." ;;
  product)      focus_inst="Emphasize product risk and delivery quality. Be strict about user-visible failure modes, sequencing, and scope realism." ;;
  operations)   focus_inst="Emphasize rollout and operational durability. Be strict about ownership, alerting, rollback, failure handling, and maintenance burden." ;;
  safety)       focus_inst="Emphasize safety, privacy, and security. Be strict about hallucination controls, citation integrity, access assumptions, and unsafe fallback behavior." ;;
  *)            focus_inst="Keep the review balanced across repo fit, correctness, sequencing, evaluation, operations, and safety. Prioritize concrete evidence over speculation." ;;
esac

# --- Read schema ---
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
schema_path="$script_dir/../seldon.schema.json"
[[ -f "$schema_path" ]] || schema_path="$script_dir/seldon.schema.json"
[[ -f "$schema_path" ]] || { echo "seldon.schema.json not found in skill root or scripts/" >&2; exit 1; }
schema="$(cat "$schema_path")"

# --- Build request ---
system_prompt="You are an independent plan reviewer. Evaluate the plan based on the files provided in this prompt. You only have access to the files explicitly passed here — you cannot traverse the workspace. Return JSON matching the provided schema. Focus: $focus. $focus_inst"

user_prompt="Plan file ($primary_plan):
$plan_content

${supporting_content:+Supporting files:
$supporting_content}

Output schema:
$schema

Return ONLY valid JSON matching the schema. No markdown wrapping."

# --- Request (prompts go through temp files and the body through stdin, so large
# plans cannot hit the command-line or environment size limit) ---
# macOS mktemp ignores $TMPDIR (it uses the per-user /var/folders directory), which
# sandboxes often block; honour $TMPDIR when it is set and usable, else use the
# system default (GNU mktemp honours $TMPDIR, so it is unset for the fallback).
tmpfile() { mktemp "${TMPDIR:-/tmp}"/seldon.XXXXXXXX 2>/dev/null || env -u TMPDIR mktemp; }
system_file="$(tmpfile)"; user_file="$(tmpfile)"; content_file="$(tmpfile)"
trap 'rm -f "$system_file" "$user_file" "$content_file"' EXIT
printf '%s' "$system_prompt" > "$system_file"
printf '%s' "$user_prompt" > "$user_file"

response="$(python3 -c '
import json, sys
s = open(sys.argv[1], encoding="utf-8").read()
u = open(sys.argv[2], encoding="utf-8").read()
model = sys.argv[3]
print(json.dumps({"model": model, "temperature": 0.2, "response_format": {"type": "json_object"}, "messages": [{"role": "system", "content": s}, {"role": "user", "content": u}]}))
' "$system_file" "$user_file" "$JUDGE_MODEL" | curl -sS https://api.openai.com/v1/chat/completions \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer $OPENAI_API_KEY" \
  --data-binary @-)" || { echo "OpenAI API request failed (network error or curl failure)" >&2; exit 1; }

# Detect API-level errors before parsing content
if ! printf '%s' "$response" | python3 -c 'import json,sys; r=json.load(sys.stdin); sys.exit(1 if "error" in r else 0)' 2>/dev/null; then
  echo "OpenAI API error:" >&2
  printf '%s\n' "$response" >&2
  exit 1
fi

# Extract content
content="$(printf '%s' "$response" | python3 -c 'import json,sys; r=json.load(sys.stdin); print(r["choices"][0]["message"]["content"])' 2>/dev/null)" || {
  echo "Failed to parse OpenAI response:" >&2
  printf '%s\n' "$response" >&2
  exit 1
}

# --- Post-processing: strip fences, verify JSON, validate against schema, emit ---
# Validation uses `jsonschema` when importable; otherwise a dependency-free checker
# (the same one codex.sh and grok.sh use). Schema-invalid verdicts exit non-zero.
printf '%s' "$content" > "$content_file"
content="$(python3 - "$content_file" "$schema_path" <<'PY2'
import sys, re, json
for s in (sys.stdout, sys.stderr):
    if hasattr(s, "reconfigure"):
        s.reconfigure(encoding="utf-8", errors="replace")

def reject_constant(name):
    raise ValueError(f"non-finite number {name}")

text = open(sys.argv[1], encoding="utf-8").read().strip()
m = re.search(r"```(?:json)?\s*(\{.*\})\s*```", text, re.DOTALL)
text = m.group(1) if m else text
try:
    data = json.loads(text, parse_constant=reject_constant)
except (json.JSONDecodeError, ValueError) as e:
    print(f"Output is not valid JSON: {e}", file=sys.stderr)
    sys.exit(1)
if not isinstance(data, dict):
    print("Output is not a JSON object", file=sys.stderr)
    sys.exit(1)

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
print(json.dumps(data, ensure_ascii=False, allow_nan=False))
PY2
)" || exit 1

printf '%s\n' "$content"
