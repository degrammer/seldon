#!/usr/bin/env bash
# Offline tests for the API judge runners (anthropic.sh, openai.sh).
# A fake `curl` on PATH returns canned API responses: no network, no API keys.
#
# Usage: bash scripts/test-api-runners.sh

set -uo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
scripts="$repo/skills/seldon/scripts"
fixture="$repo/skills/seldon/examples/sample_verdict.json"
plan="$repo/skills/seldon/examples/demo_plan.md"
[[ -f "$fixture" && -f "$plan" ]] || { echo "missing fixtures" >&2; exit 1; }

tmp="$(mktemp -d)" && [[ -n "$tmp" && -d "$tmp" ]] || { echo "cannot create a temporary directory" >&2; exit 1; }
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/tmpdir"

# Fake curl. FAKE_PROVIDER picks the response shape, FAKE_MODE the behaviour.
# The request body (read from stdin) goes to $FAKE_BODY, the arguments to $FAKE_ARGS.
cat > "$tmp/bin/curl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" > "$FAKE_ARGS"
cat > "$FAKE_BODY"
[[ "$FAKE_MODE" == curl-fail ]] && { echo "curl: (7) Failed to connect" >&2; exit 7; }
python3 - "$FAKE_PROVIDER" "$FAKE_MODE" "$FAKE_VERDICT" <<'PY'
import json, sys
provider, mode, verdict_path = sys.argv[1:4]
verdict = open(verdict_path).read().strip()
text = {
    "ok": verdict,
    "fenced": "Here is my review:\n```json\n" + verdict + "\n```",
    "not-json": "I think the plan is fine.",
    "schema-invalid": json.dumps(dict(json.loads(verdict), verdict="maybe")),
    "missing-field": json.dumps({k: v for k, v in json.loads(verdict).items() if k != "confidence"}),
    "nan": verdict.replace('"confidence": ', '"confidence": NaN, "x": ', 1),
    "array": "[1, 2, 3]",
}.get(mode, verdict)
if mode == "api-error":
    body = ({"type": "error", "error": {"type": "authentication_error", "message": "invalid x-api-key"}}
            if provider == "anthropic" else {"error": {"message": "Incorrect API key", "type": "invalid_request_error"}})
elif mode == "garbage":
    print("<html>502 Bad Gateway</html>"); sys.exit(0)
elif provider == "anthropic":
    blocks = [{"type": "text", "text": text}]
    if mode == "thinking-first":
        blocks.insert(0, {"type": "thinking", "thinking": "hmm"})
    body = {"type": "message", "content": blocks}
else:
    body = {"choices": [{"message": {"role": "assistant", "content": text}}]}
print(json.dumps(body))
PY
EOF
chmod +x "$tmp/bin/curl"

export FAKE_VERDICT="$fixture" FAKE_BODY="$tmp/body.json" FAKE_ARGS="$tmp/args.log"

pass=0; fail=0
ok()  { pass=$((pass + 1)); echo "ok   - $1"; }
bad() { fail=$((fail + 1)); echo "FAIL - $1"; [[ -n "${2:-}" ]] && echo "       $2"; }

# run <provider> <env assignments...> -- <runner args...>; sets $out, $err, $rc
run() {
  local provider="$1"; shift
  local envs=()
  while [[ "$1" != "--" ]]; do envs+=("$1"); shift; done
  shift
  : > "$FAKE_BODY"; : > "$FAKE_ARGS"
  out="$(env PATH="$tmp/bin:$PATH" FAKE_PROVIDER="$provider" ANTHROPIC_API_KEY=test-key OPENAI_API_KEY=test-key \
         "${envs[@]}" bash "$scripts/$provider.sh" "$@" 2>"$tmp/err")"; rc=$?
  err="$(cat "$tmp/err")"
}

expect_verdict() {  # label
  local got
  got="$(printf '%s' "$out" | python3 -c 'import json,sys; print(json.load(sys.stdin)["verdict"])' 2>/dev/null)"
  if [[ $rc -eq 0 && -n "$got" ]]; then ok "$1"; else bad "$1" "rc=$rc err=$(head -c 300 <<<"$err")"; fi
}
expect_failure() {  # label, stderr pattern
  if [[ $rc -ne 0 && -z "$out" ]] && grep -qi -- "$2" <<<"$err"; then ok "$1"
  else bad "$1" "rc=$rc out=$(head -c 120 <<<"$out") err=$(head -c 300 <<<"$err")"; fi
}
body_has() {  # label, python expression over the parsed request body `b`
  if python3 -c "import json,sys; b=json.load(open(sys.argv[1])); sys.exit(0 if ($2) else 1)" "$FAKE_BODY" 2>/dev/null; then ok "$1"
  else bad "$1" "body: $(head -c 300 "$FAKE_BODY")"; fi
}

for p in anthropic openai; do
  run $p FAKE_MODE=ok -- "$plan"; expect_verdict "$p: valid verdict is printed"
  [[ "$(printf '%s' "$out" | python3 -c 'import json,sys; print(json.load(sys.stdin) == json.load(open(sys.argv[1])))' "$fixture")" == True ]] \
    && ok "$p: printed verdict equals the API's verdict" || bad "$p: printed verdict equals the API's verdict"
  body_has "$p: request carries the model" 'b["model"]'
  body_has "$p: request carries the plan text" '"smoke-test harness" in json.dumps(b)'
  body_has "$p: request carries the schema" '"blocking_findings" in json.dumps(b)'
  grep -q -- "--data-binary @-" "$FAKE_ARGS" && ok "$p: body is sent on stdin" || bad "$p: body is sent on stdin" "$(cat "$FAKE_ARGS")"
  grep -q "test-key" "$FAKE_BODY" && bad "$p: API key stays out of the body" || ok "$p: API key stays out of the body"

  run $p FAKE_MODE=ok JUDGE_MODEL=my-model -- "$plan"; body_has "$p: JUDGE_MODEL overrides the model" 'b["model"] == "my-model"'
  run $p FAKE_MODE=ok -- --focus safety "$plan"; body_has "$p: --focus reaches the prompt" '"Focus: safety." in json.dumps(b) and "hallucination controls" in json.dumps(b)'
  run $p FAKE_MODE=ok -- "$plan"; body_has "$p: default focus is balanced" '"Focus: balanced." in json.dumps(b) and "hallucination controls" not in json.dumps(b)'
  run $p FAKE_MODE=ok -- "$plan" "$fixture"; body_has "$p: supporting files reach the prompt" '"sample_verdict.json" in json.dumps(b)'
  run $p FAKE_MODE=fenced -- "$plan"; expect_verdict "$p: fenced verdict is unwrapped"

  run $p FAKE_MODE=api-error -- "$plan"; expect_failure "$p: API error exits non-zero" "API error"
  run $p FAKE_MODE=garbage -- "$plan"; expect_failure "$p: non-JSON API response exits non-zero" "API error"
  run $p FAKE_MODE=curl-fail -- "$plan"; expect_failure "$p: network failure exits non-zero" "request failed"
  run $p FAKE_MODE=not-json -- "$plan"; expect_failure "$p: non-JSON verdict is rejected" "not valid JSON"
  run $p FAKE_MODE=schema-invalid -- "$plan"; expect_failure "$p: verdict outside the enum is rejected" "violates seldon.schema.json"
  run $p FAKE_MODE=missing-field -- "$plan"; expect_failure "$p: verdict missing a field is rejected" "violates seldon.schema.json"
  run $p FAKE_MODE=nan -- "$plan"; expect_failure "$p: NaN is rejected" "non-finite"
  run $p FAKE_MODE=array -- "$plan"; expect_failure "$p: a JSON array is rejected" "not a JSON object"

  run $p FAKE_MODE=ok ANTHROPIC_API_KEY= OPENAI_API_KEY= -- "$plan"; expect_failure "$p: missing API key exits non-zero" "is not set"
  run $p FAKE_MODE=ok -- "$tmp/no-such-plan.md"; expect_failure "$p: missing plan file exits non-zero" "Missing file"
  run $p FAKE_MODE=ok -- --focus nonsense "$plan"; expect_failure "$p: unknown focus exits non-zero" "Unsupported focus"

  # A plan larger than the macOS argument limit (ARG_MAX is 1 MiB) must still be sent.
  python3 -c 'print("# Big plan\n" + "- step that repeats\n" * 120000)' > "$tmp/big.md"
  run $p FAKE_MODE=ok -- "$tmp/big.md"; expect_verdict "$p: a 2 MB plan is sent"
  [[ $(wc -c < "$FAKE_BODY") -gt 2000000 ]] && ok "$p: the whole 2 MB plan is in the request" || bad "$p: the whole 2 MB plan is in the request" "$(wc -c < "$FAKE_BODY") bytes"

  run $p FAKE_MODE=ok TMPDIR="$tmp/tmpdir" -- "$plan"; expect_verdict "$p: works with a custom TMPDIR"
  [[ -z "$(ls -A "$tmp/tmpdir")" ]] && ok "$p: temporary files are removed" || bad "$p: temporary files are removed" "$(ls -A "$tmp/tmpdir")"
done

run anthropic FAKE_MODE=thinking-first -- "$plan"; expect_verdict "anthropic: verdict is read from the first text block"

echo
echo "$pass passed, $fail failed"
[[ $fail -eq 0 ]]
