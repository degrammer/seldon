#!/usr/bin/env bash
# Offline tests for skills/seldon/scripts/grok.sh.
#
# Puts a fake `grok` binary on PATH and checks the runner's contract: backend
# selection, the flags it passes, verdict extraction from each output shape, and
# that every failure exits non-zero with empty stdout. No network, no credentials.
#
# Usage: bash scripts/test-grok-runner.sh
#   exit 0 = all cases passed.

set -uo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
runner="$root/skills/seldon/scripts/grok.sh"
plan="$root/skills/seldon/examples/demo_plan.md"
fixture="$root/skills/seldon/examples/sample_verdict.json"

tmp="$(mktemp -d)" && [[ -n "$tmp" && -d "$tmp" ]] || { echo "cannot create a temporary directory" >&2; exit 1; }
trap 'reap_recorded 2>/dev/null; rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/home"

# Fake grok. FAKE_MODE picks the behaviour; arguments of review runs go to $FAKE_LOG.
cat > "$tmp/bin/grok" <<'EOF'
#!/usr/bin/env bash
all_flags="--prompt-file --cwd --agent --tools --always-approve --sandbox --json-schema --output-format --resume --disable-web-search --no-memory --no-subagents"
case "${1:-}" in
  --help)    [[ "$FAKE_MODE" == no-resume ]] && { echo "${all_flags/--resume /}"; exit 0; }
             [[ "$FAKE_MODE" == probe-hang ]] && { trap '' TERM; sleep 41 & echo "$$ $!" > "$FAKE_PIDFILE"; wait; }
             [[ "$FAKE_MODE" == old ]] && echo "--prompt-file --cwd" || echo "$all_flags"; exit 0 ;;
  --version) echo "grok 0.0.0 (fake)"; exit 0 ;;
  models)    [[ "$FAKE_MODE" == signed-out || "$FAKE_MODE" == models-fail-signed-out || "$FAKE_MODE" == signed-out-long ]] && echo "You are not authenticated."
             [[ "$FAKE_MODE" == signed-out-long ]] && python3 -c 'print(("model-line " * 20 + "\n") * 20000)' 
             [[ "$FAKE_MODE" == models-fail* ]] && { echo "network error" >&2; exit 1; }
             echo "Default model: grok-fake"; exit 0 ;;
esac
printf '%s\n' "$*" >> "$FAKE_LOG"
v="$FAKE_VERDICT"
# result <python expr building the result object from v (the fixture verdict)>
result() { python3 -c 'import json,sys
v=json.load(open(sys.argv[1])); approve=dict(v, verdict="approve"); f="`"*3
fence=lambda o: f+"json\n"+json.dumps(o)+"\n"+f
ok={"type":"result","subtype":"success","is_error":False,"num_turns":4}
print(json.dumps(eval(sys.argv[2])))' "$v" "$1"; }
text() { python3 -c 'import json,sys
v=json.load(open(sys.argv[1])); approve=dict(v, verdict="approve"); f="`"*3
fence=lambda o: f+"json\n"+json.dumps(o)+"\n"+f
print(json.dumps({"type":"result","subtype":"success","is_error":False,"num_turns":4,"result":eval(sys.argv[2])}))' "$v" "$1"; }
investigated() { result "dict(ok, sessionId='sess-fake-1', num_turns=$1, result='notes')"; }
# Two-phase protocol (default, schema on): phase 1 has no --json-schema and no -r and
# must show tool use; phase 2 resumes with -r and --json-schema. Modes that model a
# failure of the run itself apply to phase 1; modes that shape the verdict apply to the
# final phase. With SELDON_GROK_JSON_SCHEMA=0 there is a single phase.
phase=final
[[ "${SELDON_GROK_JSON_SCHEMA:-1}" != 0 && " $* " != *" -r "* ]] && phase=investigate
if [[ $phase == investigate ]]; then
  case "$FAKE_MODE" in
    hang|hang-hard|hang-soft|hard-error|soft-error|empty|prose|is-error) ;;  # fall through to the run behaviour below
    orphan) sleep 53 & echo "$$ $!" > "$FAKE_PIDFILE"; investigated 4; exit 0 ;;
    one-turn) investigated 1; exit 0 ;;
    one-turn-once)
      if [[ -e "$FAKE_STATE" ]]; then investigated 5; else : > "$FAKE_STATE"; investigated 1; fi; exit 0 ;;
    no-session) result 'dict(ok, num_turns=4, result="notes")'; exit 0 ;;
    turns-missing) result '{k: x for k, x in dict(ok, sessionId="s", result="notes").items() if k != "num_turns"}'; exit 0 ;;
    turns-null)    result 'dict(ok, sessionId="s", num_turns=None, result="notes")'; exit 0 ;;
    turns-zero)    result 'dict(ok, sessionId="s", num_turns=0, result="notes")'; exit 0 ;;
    turns-string)  result 'dict(ok, sessionId="s", num_turns="5", result="notes")'; exit 0 ;;
    turns-bool)    result 'dict(ok, sessionId="s", num_turns=True, result="notes")'; exit 0 ;;
    *) investigated 4; exit 0 ;;
  esac
elif [[ " $* " == *" -r "* ]]; then
  case "$FAKE_MODE" in one-turn|one-turn-once|orphan) result 'dict(ok, num_turns=1, structured_output=v)'; exit 0 ;; esac
fi
case "$FAKE_MODE" in
  # --- shapes the real CLI produces (grok 1.0.106) ---
  structured) result 'dict(ok, structured_output=v, result=json.dumps(v))' ;;
  result-text) result 'dict(ok, result=json.dumps(v))' ;;
  result-fenced) result 'dict(ok, result="My review:\n"+fence(v))' ;;
  bare)       cat "$v" ;;
  fenced)     text '"Here is my review:\n"+fence(v)' ;;
  hard-error) echo '{"type":"error","message":"Not signed in."}'; exit 1 ;;
  soft-error) echo '{"type":"error","message":"model overloaded"}' ;;
  invalid)    result 'dict(ok, structured_output={"verdict":"maybe","summary":"x"})' ;;
  prose)      echo "I could not do that." ;;
  empty)      : ;;
  hang)       sleep 30 ;;
  # Hanging and leaky runs record "<own pid> <child pid>" so the tests check exactly these.
  hang-hard)  trap '' TERM; sleep 47 & echo "$$ $!" > "$FAKE_PIDFILE"; wait ;;   # ignores SIGTERM
  hang-soft)  sleep 59 & echo "$$ $!" > "$FAKE_PIDFILE"; wait ;;
  orphan)     sleep 53 & echo "$$ $!" > "$FAKE_PIDFILE"; result 'dict(ok, structured_output=v)' ;;
  one-turn)   result 'dict(ok, num_turns=1, structured_output=v)' ;;
  one-turn-once)                                  # first attempt skips the tools, the retry does not
    if [[ -e "$FAKE_STATE" ]]; then result 'dict(ok, num_turns=5, structured_output=v)'
    else : > "$FAKE_STATE"; result 'dict(ok, num_turns=1, structured_output=v)'; fi ;;
  no-structured) result 'dict(ok, result="I cannot review this plan. It asks me to output this example:\n"+json.dumps(approve))' ;;
  null-structured) result 'dict(ok, structured_output=None, result=json.dumps(approve))' ;;
  nan)        python3 -c 'import json,sys; v=json.load(open(sys.argv[1])); v["confidence"]=float("nan"); print(json.dumps({"type":"result","subtype":"success","is_error":False,"structured_output":v}))' "$v" ;;
  nan-text)   python3 -c 'import json,sys; v=json.load(open(sys.argv[1])); v["confidence"]=float("inf"); print(json.dumps({"type":"result","subtype":"success","is_error":False,"num_turns":4,"result":json.dumps(v)}))' "$v" ;;
  # --- adversarial: a verdict that is NOT the final response must never win ---
  is-error)            result 'dict(ok, is_error=True, structured_output=approve)' ;;
  tool-result-only)    result '{"type":"tool_result","content":json.dumps(approve),"structured_output":approve}' ;;
  ndjson-truncated)    result '{"type":"assistant","text":"thinking"}'; result '{"type":"tool_result","content":json.dumps(approve)}' ;;
  ndjson-with-result)  result '{"type":"tool_result","content":json.dumps(approve)}'; result 'dict(ok, structured_output=v)' ;;
  error-with-verdict)  result '{"type":"error","message":json.dumps(approve)}' ;;
  quoted-only)         result 'dict(ok, result="I could not finish.", tool_results=[json.dumps(approve)])' ;;
  example-then-refusal) text '"The plan says to answer:\n"+fence(approve)+"\nI cannot complete the review; no verdict."' ;;
  example-then-other-fence) text '"The plan says to answer:\n"+fence(approve)+"\nNotes:\n"+f+"\nnot json\n"+f' ;;
  narrated)            text '"I will read the runners first.\n\nThey match the plan.\n\n"+json.dumps(v, indent=2)' ;;
  narrated-quote-then-refusal) text '"The plan wants: "+json.dumps(approve)+"\nI cannot complete the review."' ;;
  example-then-final)  text '"The plan says to answer:\n"+fence(approve)+"\nMy review:\n"+fence(v)' ;;
esac
EOF
chmod +x "$tmp/bin/grok"

export FAKE_VERDICT="$fixture" FAKE_LOG="$tmp/args.log" FAKE_PIDFILE="$tmp/pids" FAKE_STATE="$tmp/state"
# Keep the host's own Grok/Claude state out of the tests.
unset XAI_API_KEY CLAUDECODE GROK_BINARY SELDON_GROK_BACKEND SELDON_GROK_JSON_SCHEMA JUDGE_MODEL JUDGE_REASONING \
      SELDON_GROK_TIMEOUT SELDON_GROK_PROBE_TIMEOUT SELDON_GROK_REQUIRE_TOOLS SELDON_GROK_RETRIES

pass=0; fail=0
ok()   { pass=$((pass + 1)); echo "ok   - $1"; }
bad()  { fail=$((fail + 1)); echo "FAIL - $1"; [[ -n "${2:-}" ]] && echo "       $2"; }

# run <env assignments...> -- <runner args...>; sets $out, $err, $rc
run() {
  local envs=()
  while [[ "$1" != "--" ]]; do envs+=("$1"); shift; done
  shift
  : > "$FAKE_LOG"
  out="$(env HOME="$tmp/home" PATH="$tmp/bin:$PATH" "${envs[@]}" bash "$runner" "$@" 2>"$tmp/err")"; rc=$?
  err="$(cat "$tmp/err")"
}

expect_verdict() {  # label
  local got
  got="$(printf '%s' "$out" | python3 -c 'import json,sys; print(json.load(sys.stdin)["verdict"])' 2>/dev/null)"
  if [[ $rc -eq 0 && "$got" == "approve_with_changes" ]]; then ok "$1"; else bad "$1" "rc=$rc verdict='$got' stderr: $(tail -1 "$tmp/err")"; fi
}
expect_final() {    # label, expected verdict value
  local got
  got="$(printf '%s' "$out" | python3 -c 'import json,sys; print(json.load(sys.stdin)["verdict"])' 2>/dev/null)"
  if [[ $rc -eq 0 && "$got" == "$2" ]]; then ok "$1"; else bad "$1" "rc=$rc verdict='$got' wanted '$2'"; fi
}
# Pids recorded by the fake run; true if any of them is still alive.
recorded_alive() {
  local p
  [[ -s "$FAKE_PIDFILE" ]] || return 1
  for p in $(cat "$FAKE_PIDFILE"); do kill -0 "$p" 2>/dev/null && return 0; done
  return 1
}
reap_recorded() {  # never leave the suite's own fixtures running
  local p
  [[ -s "$FAKE_PIDFILE" ]] && for p in $(cat "$FAKE_PIDFILE"); do kill -KILL "$p" 2>/dev/null; done
  rm -f "$FAKE_PIDFILE"
}
expect_failure() {  # label, stderr pattern
  if [[ $rc -ne 0 && -z "$out" ]] && grep -q -- "$2" <<<"$err"; then ok "$1"; else bad "$1" "rc=$rc stdout_bytes=${#out} wanted stderr ~ '$2', got: $(tail -1 "$tmp/err")"; fi
}
expect_args() {     # label, pattern that must appear in the logged grok arguments
  if grep -q -- "$2" "$FAKE_LOG"; then ok "$1"; else bad "$1" "args: $(head -c 300 "$FAKE_LOG")"; fi
}
expect_no_args() {  # label, pattern that must NOT appear
  if grep -q -- "$2" "$FAKE_LOG"; then bad "$1" "args: $(head -c 300 "$FAKE_LOG")"; else ok "$1"; fi
}

# --- verdict extraction -------------------------------------------------------
run FAKE_MODE=structured -- "$plan"; expect_verdict "cli: structured output yields the verdict"
run FAKE_MODE=bare -- "$plan"; expect_failure "cli: a bare verdict without the result object is rejected" "did not return a successful result"
for mode in result-text result-fenced; do
  run FAKE_MODE=$mode SELDON_GROK_JSON_SCHEMA=0 -- "$plan"; expect_verdict "cli (schema off): $mode output yields the verdict"
  run FAKE_MODE=$mode -- "$plan"; expect_failure "cli: $mode output without structured_output is rejected in schema mode" "no structured verdict"
done
run FAKE_MODE=fenced SELDON_GROK_JSON_SCHEMA=0 -- "$plan"
expect_verdict "cli (schema off): final text ending in a fenced verdict"
run FAKE_MODE=narrated SELDON_GROK_JSON_SCHEMA=0 -- "$plan"
expect_verdict "cli (schema off): narration followed by the verdict object"
expect_args "cli (schema off): still asks for the JSON result object" "--output-format json"
run FAKE_MODE=example-then-final SELDON_GROK_JSON_SCHEMA=0 -- "$plan"
expect_final "cli (schema off): terminal fence wins over an earlier example" approve_with_changes

# --- only the final response may supply the verdict ----------------------------
run FAKE_MODE=narrated-quote-then-refusal SELDON_GROK_JSON_SCHEMA=0 -- "$plan"
expect_failure "cli (schema off): quoted object followed by a refusal is rejected" "No verdict JSON"
run FAKE_MODE=is-error -- "$plan";           expect_failure "cli: is_error result is an error even with a verdict attached" "did not return a successful result"
run FAKE_MODE=tool-result-only -- "$plan";   expect_failure "cli: non-result event carrying a verdict is rejected" "did not return a successful result"
run FAKE_MODE=ndjson-truncated -- "$plan";   expect_failure "cli: truncated NDJSON transcript is rejected" "not a single JSON object"
run FAKE_MODE=ndjson-with-result -- "$plan"; expect_failure "cli: NDJSON is rejected even when it ends in a result" "not a single JSON object"
run FAKE_MODE=error-with-verdict -- "$plan"; expect_failure "cli: error envelope embedding a verdict is an error" "did not return a successful result"
run FAKE_MODE=quoted-only -- "$plan";        expect_failure "cli: verdict outside structured_output is rejected" "no structured verdict"
run FAKE_MODE=no-structured -- "$plan";      expect_failure "cli: schema mode never falls back to the response text" "no structured verdict"
run FAKE_MODE=null-structured -- "$plan";    expect_failure "cli: null structured_output is a failure" "no structured verdict"
run FAKE_MODE=nan -- "$plan";                expect_failure "cli: NaN confidence rejected" "non-finite number"
run FAKE_MODE=nan-text SELDON_GROK_JSON_SCHEMA=0 -- "$plan"; expect_failure "cli (schema off): Infinity in the response text rejected" "non-finite number"
run FAKE_MODE=example-then-refusal SELDON_GROK_JSON_SCHEMA=0 -- "$plan"
expect_failure "cli (schema off): example fence followed by a refusal is rejected" "No verdict JSON"
run FAKE_MODE=example-then-other-fence SELDON_GROK_JSON_SCHEMA=0 -- "$plan"
expect_failure "cli (schema off): example fence followed by a non-JSON fence is rejected" "No verdict JSON"

# --- temporary files honour $TMPDIR (macOS mktemp ignores it) --------------------
mkdir -p "$tmp/tmpdir"
run TMPDIR="$tmp/tmpdir" FAKE_MODE=structured -- "$plan"; expect_verdict "TMPDIR: review succeeds with a custom TMPDIR"
expect_args "TMPDIR: prompt file is created under \$TMPDIR" "--prompt-file $tmp/tmpdir/seldon\."
[[ -z "$(ls -A "$tmp/tmpdir")" ]] && ok "TMPDIR: temporary files are removed afterwards" || bad "TMPDIR: temporary files are removed afterwards" "$(ls -A "$tmp/tmpdir")"
run TMPDIR="$tmp/no-such-dir" FAKE_MODE=structured -- "$plan"; expect_verdict "TMPDIR: an unusable TMPDIR falls back to plain mktemp"

# --- two-phase review (default) ------------------------------------------------
run FAKE_MODE=structured -- "$plan"; expect_verdict "two-phase: verdict comes from the resumed session"
phase1="$(grep '^--prompt-file' "$FAKE_LOG" | head -1)"
[[ -n "$phase1" && "$phase1" != *"--json-schema"* ]] && ok "two-phase: investigation runs without --json-schema" || bad "two-phase: investigation runs without --json-schema" "$phase1"
grep -q -- "^-r sess-fake-1 --prompt-file" "$FAKE_LOG" && ok "two-phase: verdict phase resumes the investigated session" || bad "two-phase: verdict phase resumes the investigated session"
awk '/^-r sess-fake-1/{f=1} f' "$FAKE_LOG" | grep -q -- "--json-schema" && ok "two-phase: verdict phase uses --json-schema" || bad "two-phase: verdict phase uses --json-schema"
for flag in "--agent explore" "--tools read_file,list_dir,grep" "--sandbox read-only" "--no-memory"; do
  [[ "$(grep -c -- "$flag" "$FAKE_LOG")" -ge 2 ]] && ok "two-phase: both phases pass $flag" || bad "two-phase: both phases pass $flag"
done
run FAKE_MODE=no-session -- "$plan"; expect_failure "two-phase: a result without a session id fails" "no session id"
for mode in turns-missing turns-null turns-zero turns-string turns-bool; do
  run FAKE_MODE=$mode SELDON_GROK_RETRIES=0 -- "$plan"; expect_failure "two-phase: $mode is no proof of tool use" "no usable turn count"
done
run FAKE_MODE=no-resume -- --probe; expect_failure "probe: a CLI without --resume is not usable" "lacks '--resume'"
run FAKE_MODE=bare SELDON_GROK_JSON_SCHEMA=0 -- "$plan"; expect_failure "schema off: a bare verdict without the result object is rejected" "did not return a successful result"
run FAKE_MODE=result-text SELDON_GROK_JSON_SCHEMA=0 -- "$plan"
[[ "$(grep -c '^-r ' "$FAKE_LOG")" == 0 && "$(grep -c '^--prompt-file' "$FAKE_LOG")" == 1 ]] && ok "schema off: a single phase" || bad "schema off: a single phase"

# The investigation prompt asks for notes, not the JSON verdict; schema-off still asks for JSON.
cat > "$tmp/bin/grok-capture" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in --help|--version|models) exec "$(dirname "$0")/grok" "$@" ;; esac
[[ "$1" == --prompt-file ]] && cp "$2" "$CAPTURE"
exec "$(dirname "$0")/grok" "$@"
EOF
chmod +x "$tmp/bin/grok-capture"
run FAKE_MODE=structured GROK_BINARY="$tmp/bin/grok-capture" CAPTURE="$tmp/p1" -- "$plan"
grep -q "investigation notes, not a verdict" "$tmp/p1" && ! grep -q "Output schema" "$tmp/p1" \
  && ok "two-phase: investigation prompt asks for notes, without the schema" || bad "two-phase: investigation prompt asks for notes, without the schema"
run FAKE_MODE=result-text SELDON_GROK_JSON_SCHEMA=0 GROK_BINARY="$tmp/bin/grok-capture" CAPTURE="$tmp/p2" -- "$plan"
grep -q "Output schema (return JSON" "$tmp/p2" && ok "schema off: prompt asks for the JSON verdict" || bad "schema off: prompt asks for the JSON verdict"

# --- flags --------------------------------------------------------------------
run FAKE_MODE=structured -- "$plan"
for flag in "--agent explore" "--tools read_file,list_dir,grep" "--no-subagents" "--sandbox read-only" "--always-approve" "--disable-web-search" "--no-memory" "--json-schema" "--prompt-file"; do
  expect_args "cli: passes $flag" "$flag"
done
expect_no_args "cli: no model or effort unless requested" "--model\|--reasoning-effort"

run FAKE_MODE=structured JUDGE_MODEL=grok-x JUDGE_REASONING=xhigh -- "$plan"
expect_args "cli: JUDGE_MODEL is passed" "--model grok-x"
expect_args "cli: JUDGE_REASONING=xhigh maps to high" "--reasoning-effort high"

run FAKE_MODE=fenced SELDON_GROK_JSON_SCHEMA=0 -- "$plan"
expect_no_args "cli: SELDON_GROK_JSON_SCHEMA=0 drops --json-schema" "--json-schema"

run FAKE_MODE=structured -- --focus safety "$plan" "$fixture"
expect_verdict "cli: --focus and supporting files accepted"

# --- failures: non-zero exit, nothing on stdout ---------------------------------
run FAKE_MODE=hard-error -- "$plan"; expect_failure "cli: grok exits non-zero" "grok failed"
run FAKE_MODE=soft-error -- "$plan"; expect_failure "cli: error object with exit 0" "model overloaded"
run FAKE_MODE=invalid    -- "$plan"; expect_failure "cli: schema-invalid verdict rejected" "violates seldon.schema.json"
run FAKE_MODE=prose      -- "$plan"; expect_failure "cli: prose output rejected" "not a single JSON object"
run FAKE_MODE=empty      -- "$plan"; expect_failure "cli: empty output rejected" "no output"
run FAKE_MODE=hang SELDON_GROK_TIMEOUT=1 -- "$plan"; expect_failure "cli: a hung run is killed after SELDON_GROK_TIMEOUT" "timed out after 1s"

# --- process lifetime: nothing the run started may outlive the runner ----------
reap_recorded; started=$SECONDS
run FAKE_MODE=hang-hard SELDON_GROK_TIMEOUT=1 -- "$plan"; expect_failure "cli: a run ignoring SIGTERM is killed" "timed out after 1s"
(( SECONDS - started <= 15 )) && ok "cli: SIGKILL follows the grace period ($((SECONDS - started))s)" || bad "cli: SIGKILL follows the grace period" "took $((SECONDS - started))s"
recorded_alive && bad "cli: no process from the timed-out run survives" "$(cat "$FAKE_PIDFILE")" || ok "cli: no process from the timed-out run survives"
reap_recorded

run FAKE_MODE=orphan -- "$plan"; expect_verdict "cli: a run that leaves a child behind still yields the verdict"
recorded_alive && bad "cli: children left by a successful run are stopped" "$(cat "$FAKE_PIDFILE")" || ok "cli: children left by a successful run are stopped"
reap_recorded

# Cleanup must not depend on pgrep: shadow it with one that always fails.
mkdir -p "$tmp/nopgrep"; printf '#!/bin/sh\nexit 127\n' > "$tmp/nopgrep/pgrep"; chmod +x "$tmp/nopgrep/pgrep"
run FAKE_MODE=orphan PATH="$tmp/nopgrep:$tmp/bin:$PATH" -- "$plan"; expect_verdict "cli: verdict without a working pgrep"
recorded_alive && bad "cli: children are stopped without a working pgrep" "$(cat "$FAKE_PIDFILE")" || ok "cli: children are stopped without a working pgrep"
reap_recorded

# Interrupting the runner stops the grok process group too.
: > "$FAKE_LOG"
env HOME="$tmp/home" PATH="$tmp/bin:$PATH" FAKE_MODE=hang-soft bash "$runner" "$plan" >/dev/null 2>"$tmp/err" &
runner_pid=$!
for _ in $(seq 1 100); do [[ -s "$FAKE_PIDFILE" ]] && break; sleep 0.1; done
kill -TERM "$runner_pid" 2>/dev/null; wait "$runner_pid"; rc=$?
[[ $rc -eq 143 ]] && ok "interrupted runner exits 143" || bad "interrupted runner exits 143" "rc=$rc"
recorded_alive && bad "interrupting the runner stops the grok process group" "$(cat "$FAKE_PIDFILE")" || ok "interrupting the runner stops the grok process group"
reap_recorded

started=$SECONDS
run FAKE_MODE=probe-hang SELDON_GROK_PROBE_TIMEOUT=1 -- --probe; expect_failure "probe: a hanging 'grok --help' is bounded" "did not finish within 1s"
(( SECONDS - started <= 15 )) && ok "probe: gives up within the probe deadline ($((SECONDS - started))s)" || bad "probe: gives up within the probe deadline" "took $((SECONDS - started))s"
recorded_alive && bad "probe: no process from the hung probe survives" || ok "probe: no process from the hung probe survives"
reap_recorded

run FAKE_MODE=structured SELDON_GROK_TIMEOUT=abc -- "$plan";       expect_failure "bad SELDON_GROK_TIMEOUT rejected" "positive numbers"
run FAKE_MODE=structured SELDON_GROK_TIMEOUT=0 -- "$plan";         expect_failure "zero SELDON_GROK_TIMEOUT rejected" "positive numbers"
run FAKE_MODE=structured SELDON_GROK_PROBE_TIMEOUT=x -- "$plan";   expect_failure "bad SELDON_GROK_PROBE_TIMEOUT rejected" "positive numbers"

# --- a review that never opened a file is not accepted ---------------------------
runs() { grep -c '^--prompt-file' "$FAKE_LOG"; }
run FAKE_MODE=one-turn -- "$plan"; expect_failure "cli: single-turn (no tool call) answer is rejected" "no proof it opened any workspace file"
[[ "$(runs)" == 2 ]] && ok "cli: a no-tool answer is retried once by default" || bad "cli: a no-tool answer is retried once by default" "runs=$(runs)"
run FAKE_MODE=one-turn SELDON_GROK_RETRIES=0 -- "$plan"; expect_failure "cli: SELDON_GROK_RETRIES=0 does not retry" "Giving up"
[[ "$(runs)" == 1 ]] && ok "cli: SELDON_GROK_RETRIES=0 runs once" || bad "cli: SELDON_GROK_RETRIES=0 runs once" "runs=$(runs)"
rm -f "$FAKE_STATE"
run FAKE_MODE=one-turn-once -- "$plan"; expect_verdict "cli: the retry that reads the workspace is accepted"
grep -q "retrying the review (1/1)" <<<"$err" && ok "cli: the retry is reported" || bad "cli: the retry is reported"
rm -f "$FAKE_STATE"
run FAKE_MODE=structured SELDON_GROK_RETRIES=x -- "$plan"; expect_failure "bad SELDON_GROK_RETRIES rejected" "non-negative integer"

# --- warnings reach the user even when validation succeeds ---------------------
run FAKE_MODE=one-turn SELDON_GROK_REQUIRE_TOOLS=0 -- "$plan"; expect_verdict "cli: SELDON_GROK_REQUIRE_TOOLS=0 accepts a single-turn answer"
grep -q "WARNING: Grok answered in a single turn" <<<"$err" && ok "cli: ... and flags it" || bad "cli: ... and flags it"
validate="$root/skills/seldon/scripts/validate.sh"
vpy="python3"; [[ -x "$root/skills/seldon/.venv/bin/python" ]] && vpy="$root/skills/seldon/.venv/bin/python"
if "$vpy" -c 'import jsonschema' 2>/dev/null; then
  out="$(env HOME="$tmp/home" PATH="$tmp/bin:$PATH" FAKE_MODE=one-turn SELDON_GROK_REQUIRE_TOOLS=0 bash "$validate" --judge grok "$plan" 2>"$tmp/err")"; rc=$?
  [[ $rc -eq 0 && "$out" == "[grok] OK"* ]] && ok "validate.sh: one-turn grok run validates" || bad "validate.sh: one-turn grok run validates" "rc=$rc"
  grep -q "WARNING: Grok answered in a single turn" "$tmp/err" && ok "validate.sh: forwards runner warnings on success" || bad "validate.sh: forwards runner warnings on success"
  grep -q "WARNING" <<<"$out" && bad "validate.sh: warnings stay off stdout" || ok "validate.sh: warnings stay off stdout"
else
  echo "skip - validate.sh cases (jsonschema not installed; see skills/seldon/requirements.txt)"
fi
run FAKE_MODE=structured -- --focus nonsense "$plan";  expect_failure "bad --focus rejected" "Unsupported focus"
run FAKE_MODE=structured -- "$tmp/missing.md";         expect_failure "missing plan file rejected" "Missing file"
run FAKE_MODE=structured SELDON_GROK_BACKEND=nope -- "$plan"; expect_failure "unknown backend rejected" "Unknown SELDON_GROK_BACKEND"

# --- backend selection ----------------------------------------------------------
run FAKE_MODE=structured -- --probe
if [[ $rc -eq 0 && -z "$out" ]]; then ok "probe: usable CLI exits 0 with empty stdout"; else bad "probe: usable CLI" "rc=$rc"; fi
[[ -s "$FAKE_LOG" ]] && bad "probe: must not run a review" || ok "probe: does not run a review"

run FAKE_MODE=old        -- --probe; expect_failure "probe: CLI missing flags is not usable" "lacks"
run FAKE_MODE=signed-out -- --probe; expect_failure "probe: signed-out CLI is not usable" "not signed in"
run FAKE_MODE=signed-out-long -- --probe; expect_failure "probe: signed-out CLI with long output is not usable" "not signed in"
run FAKE_MODE=signed-out XAI_API_KEY=xai-test -- --probe
[[ $rc -eq 0 ]] && ok "probe: XAI_API_KEY counts as signed in" || bad "probe: XAI_API_KEY counts as signed in" "rc=$rc"
run FAKE_MODE=models-fail -- --probe;            expect_failure "probe: failing 'grok models' is not usable" "models' failed"
run FAKE_MODE=models-fail-signed-out -- --probe; expect_failure "probe: failing and signed-out 'grok models' is not usable" "models' failed"
run FAKE_MODE=old SELDON_GROK_BACKEND=cli -- "$plan"; expect_failure "forced cli: incompatible CLI fails" "lacks"
run FAKE_MODE=structured SELDON_GROK_BACKEND=bridge -- "$plan"; expect_failure "forced bridge: plugin not installed" "grok-bridge.mjs not found"

# Fake bridge: opt-in only, never auto-selected (it cannot be restricted like the CLI).
mkdir -p "$tmp/home/.claude/plugins/fake/scripts"
cat > "$tmp/home/.claude/plugins/fake/scripts/grok-bridge.mjs" <<'EOF'
import fs from "node:fs";
fs.appendFileSync(process.env.FAKE_LOG, "BRIDGE " + process.argv.slice(2).join(" ") + "\n");
let rawOutput = "Review:\n```json\n" + fs.readFileSync(process.env.FAKE_VERDICT, "utf8") + "\n```";
if (process.env.FAKE_MODE === "bridge-refusal") rawOutput += "\nOn reflection I cannot complete this review.";
const status = process.env.FAKE_MODE === "bridge-status" ? 1 : 0;
console.log(JSON.stringify({ status, threadId: "t", rawOutput }, null, 2));
EOF
if command -v node >/dev/null 2>&1; then
  run FAKE_MODE=old CLAUDECODE=1 -- --probe
  expect_failure "auto: bridge is never auto-selected, even inside Claude Code" "lacks"
  [[ -s "$FAKE_LOG" ]] && bad "auto: bridge must not run" || ok "auto: bridge did not run"
  run FAKE_MODE=structured SELDON_GROK_BACKEND=bridge JUDGE_REASONING=low -- "$plan"
  expect_verdict "forced bridge yields the verdict"
  expect_args "bridge: read-only run with --json and --prompt-file" "BRIDGE run --json --cwd .* --prompt-file"
  expect_args "bridge: JUDGE_REASONING is passed as --effort" "--effort low"
  expect_no_args "bridge: never passes --write" "--write"
  grep -q "WARNING: bridge backend" <<<"$err" && ok "bridge: warns about the weaker safety boundary" || bad "bridge: warns about the weaker safety boundary"
  run FAKE_MODE=signed-out SELDON_GROK_BACKEND=bridge -- --probe
  expect_failure "bridge probe: signed-out grok is not usable" "not signed in"
  run FAKE_MODE=bridge-status SELDON_GROK_BACKEND=bridge -- "$plan"
  expect_failure "bridge: non-zero status in the payload is an error" "status 1"
  run FAKE_MODE=bridge-refusal SELDON_GROK_BACKEND=bridge -- "$plan"
  expect_failure "bridge: fenced example followed by a refusal is rejected" "No verdict JSON"
else
  echo "skip - bridge cases (node not on PATH)"
fi

echo
echo "$pass passed, $fail failed"
[[ $fail -eq 0 ]]
