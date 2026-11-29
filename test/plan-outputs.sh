#!/usr/bin/env bash
# Runs the action's "Run kapi" step in plan mode against the kapi stub in
# test/stub, once for each plan shape a kapi release has printed: snake_case
# (kapi 1.4, captured from 1.4.0-rc5), camelCase with memoryExact (1.3) and
# camelCase with tmExact (1.2), plus a plan whose counts carry names the action
# does not know. It asserts the outputs, the job summary and the sticky PR
# comment each produces. It then runs the step on `kapi up` result records
# (1.4 and 1.3) and asserts outcome, passes and parked-locales, and on the
# server-venue records of kapi 1.4: a run still going when the watch ended, a
# run parked or failed at the server, unwritten translations, and a record
# whose values try to break the outputs, the summary or the log. The step
# scripts are read out of action.yml, so the code under test is the code the
# action ships. Needs yq (v4) and jq.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(dirname "$here")"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

yq '.runs.steps[] | select(.id == "run-kapi") | .run' "$root/action.yml" > "$work/step.sh"
if ! grep -q 'kapi-plan.json' "$work/step.sh"; then
  echo "could not read the run-kapi step out of action.yml" >&2
  exit 1
fi
yq '.runs.steps[] | select(.id == "pr-comment") | .run' "$root/action.yml" > "$work/comment.sh"
if ! grep -q 'kapi-report' "$work/comment.sh"; then
  echo "could not read the pr-comment step out of action.yml" >&2
  exit 1
fi

failures=0

output_value() {
  sed -n "s/^$1=//p" "$2" | tail -n 1
}

fail() {
  echo "FAIL $1: $2"
  failures=$((failures + 1))
}

# contains NAME FILE TEXT asserts that FILE contains TEXT.
contains() {
  grep -qF -- "$3" "$2" || fail "$1" "$(basename "$2") lacks '$3'"
}

# plan_case NAME OUTPUT MISSING MEMORY AI TOKENS SENTENCE ROW...
#
# Runs the plan step with the stub printing test/plan-output/OUTPUT, then the
# sticky PR comment step with what it wrote. MISSING..TOKENS are the outputs
# the step must write (empty for a count it must report as missing). SENTENCE
# and each ROW must appear in the summary and in the comment.
plan_case() {
  local name="$1" output="$2" missing="$3" memory="$4" ai="$5" tokens="$6" sentence="$7"
  shift 7
  local dir="$work/cases/$name"
  mkdir -p "$dir/tmp"
  : > "$dir/output"
  : > "$dir/summary"
  local before="$failures"

  local rc=0
  env \
    PATH="$here/stub:$PATH" \
    COMMAND=up ARGS="" PROJECT="" PLAN=true FAIL_ON_PARKED=false \
    RUNNER_TEMP="$dir/tmp" GITHUB_OUTPUT="$dir/output" GITHUB_STEP_SUMMARY="$dir/summary" \
    KAPI_STUB_OUTPUT="$here/plan-output/$output" KAPI_STUB_EXIT=0 KAPI_STUB_ARGV="$dir/argv" \
    bash "$work/step.sh" > "$dir/stdout" 2>&1 || rc=$?
  [ "$rc" = 0 ] || fail "$name" "exit code: got '$rc', want '0'"

  local got
  for pair in mode=plan "plan-missing=$missing" "plan-memory-exact=$memory" "plan-ai-remaining=$ai" "plan-token-estimate=$tokens"; do
    got="$(output_value "${pair%%=*}" "$dir/output")"
    [ "$got" = "${pair#*=}" ] || fail "$name" "${pair%%=*}: got '$got', want '${pair#*=}'"
  done
  got="$(tr '\n' ' ' < "$dir/argv")"
  [ "$got" = "up --plan --json " ] || fail "$name" "kapi argv: got '$got', want 'up --plan --json '"
  if grep -q null "$dir/summary"; then
    fail "$name" "the summary prints null"
  fi

  contains "$name" "$dir/summary" "$sentence"
  contains "$name" "$dir/summary" "| Locale | Collection | Pending | Content memory exact | AI remaining | Token estimate |"
  local row
  for row in "$@"; do
    contains "$name" "$dir/summary" "$row"
  done
  if [ -n "$missing" ] && [ -n "$memory" ] && [ -n "$ai" ] && [ -n "$tokens" ]; then
    contains "$name" "$dir/stdout" "Plan: ${missing} unit(s) pending, ${memory} from content memory, ${ai} for AI (~${tokens} tokens)."
  else
    contains "$name" "$dir/stdout" "::warning::kapi's plan did not report:"
  fi

  rc=0
  env \
    PATH="$here/stub:$PATH" GH_STUB_LOG="$dir/gh" \
    GH_TOKEN=unused REPO=neokapi/kapi-action PR_NUMBER=1 \
    RUN_URL="https://github.com/neokapi/kapi-action/actions/runs/1" \
    MODE="$(output_value mode "$dir/output")" OUTCOME="" PASSES="" PARKED="" \
    GATE="" RESULT="" CAUSE="" DID_NOT_RUN_SUMMARY="" \
    RUNNER_TEMP="$dir/tmp" \
    bash "$work/comment.sh" > "$dir/comment.stdout" 2>&1 || rc=$?
  [ "$rc" = 0 ] || fail "$name comment" "exit code: got '$rc', want '0'"
  if [ ! -f "$dir/gh/body.md" ]; then
    fail "$name comment" "posted no comment"
  else
    contains "$name comment" "$dir/gh/body.md" "$sentence"
    contains "$name comment" "$dir/gh/body.md" "| Locale | Collection | Pending | Content memory exact | AI remaining | Token estimate |"
    for row in "$@"; do
      contains "$name comment" "$dir/gh/body.md" "$row"
    done
    if grep -q null "$dir/gh/body.md"; then
      fail "$name comment" "the comment prints null"
    fi
  fi

  if [ "$failures" = "$before" ]; then
    echo "ok   $name"
  else
    sed 's/^/     | /' "$dir/stdout" "$dir/summary"
    if [ -f "$dir/gh/body.md" ]; then
      sed 's/^/     > /' "$dir/gh/body.md"
    fi
  fi
}

# result_case NAME OUTPUT OUTCOME PASSES PARKED runs the step as `kapi up`
# with the stub printing the NDJSON stream test/up-output/OUTPUT and asserts
# the outputs it reads from the closing result record.
result_case() {
  local name="$1" output="$2" want_outcome="$3" want_passes="$4" want_parked="$5"
  local dir="$work/cases/$name"
  mkdir -p "$dir/tmp"
  : > "$dir/output"
  : > "$dir/summary"
  local before="$failures"

  local rc=0
  env \
    PATH="$here/stub:$PATH" \
    COMMAND=up ARGS="" PROJECT="" PLAN=false FAIL_ON_PARKED=false \
    RUNNER_TEMP="$dir/tmp" GITHUB_OUTPUT="$dir/output" GITHUB_STEP_SUMMARY="$dir/summary" \
    KAPI_STUB_OUTPUT="$here/up-output/$output" KAPI_STUB_EXIT=0 KAPI_STUB_ARGV="$dir/argv" \
    bash "$work/step.sh" > "$dir/stdout" 2>&1 || rc=$?
  [ "$rc" = 0 ] || fail "$name" "exit code: got '$rc', want '0'"

  local got
  for pair in "outcome=$want_outcome" "passes=$want_passes" "parked-locales=$want_parked"; do
    got="$(output_value "${pair%%=*}" "$dir/output")"
    [ "$got" = "${pair#*=}" ] || fail "$name" "${pair%%=*}: got '$got', want '${pair#*=}'"
  done
  contains "$name" "$dir/summary" "| Outcome | **${want_outcome}** |"
  contains "$name" "$dir/summary" "| Parked locales | ${want_parked:-—} |"

  if [ "$failures" = "$before" ]; then
    echo "ok   $name"
  else
    sed 's/^/     | /' "$dir/stdout" "$dir/summary"
  fi
}

# up_case NAME OUTPUT WANT_RC ASSERTION... runs the step as `kapi up` on the
# NDJSON stream test/up-output/OUTPUT, then the sticky PR comment step on the
# outputs it wrote, and checks each ASSERTION:
#
#   env:KEY=VALUE      set KEY for the step (FAIL_ON_PARKED, FAIL_ON_STILL_RUNNING)
#   out:KEY=VALUE      the step wrote VALUE for the output KEY
#   summary:TEXT       the job summary contains TEXT (likewise stdout:, comment:)
#   !summary:TEXT      the job summary lacks TEXT (likewise !stdout:, !comment:)
#
# Every case also checks what a hostile value in the record could break: each
# line of $GITHUB_OUTPUT is one known key, the summary and the comment hold no
# control character and no line longer than 1200 characters, and every log
# line that starts with :: is a workflow command the action itself writes.
up_case() {
  local name="$1" output="$2" want_rc="$3"
  shift 3
  local dir="$work/cases/$name"
  mkdir -p "$dir/tmp"
  : > "$dir/output"
  : > "$dir/summary"
  local before="$failures"

  local envs=(FAIL_ON_PARKED=false FAIL_ON_STILL_RUNNING=false)
  local a
  for a in "$@"; do
    case "$a" in env:*) envs+=("${a#env:}") ;; esac
  done

  local rc=0
  env \
    PATH="$here/stub:$PATH" \
    COMMAND=up ARGS="" PROJECT="" PLAN=false "${envs[@]}" \
    RUNNER_TEMP="$dir/tmp" GITHUB_OUTPUT="$dir/output" GITHUB_STEP_SUMMARY="$dir/summary" \
    KAPI_STUB_OUTPUT="$here/up-output/$output" KAPI_STUB_EXIT=0 KAPI_STUB_ARGV="$dir/argv" \
    bash "$work/step.sh" > "$dir/stdout" 2>&1 || rc=$?
  [ "$rc" = "$want_rc" ] || fail "$name" "exit code: got '$rc', want '$want_rc'"

  # The comment step reads the step's outputs, as the action wires them.
  rc=0
  env \
    PATH="$here/stub:$PATH" GH_STUB_LOG="$dir/gh" \
    GH_TOKEN=unused REPO=neokapi/kapi-action PR_NUMBER=1 \
    RUN_URL="https://github.com/neokapi/kapi-action/actions/runs/1" \
    MODE="" GATE="" RESULT="" CAUSE="" DID_NOT_RUN_SUMMARY="" \
    OUTCOME="$(output_value outcome "$dir/output")" \
    PASSES="$(output_value passes "$dir/output")" \
    PARKED="$(output_value parked-locales "$dir/output")" \
    STAGE="$(output_value stage "$dir/output")" \
    UNWRITTEN="$(output_value unwritten-count "$dir/output")" \
    RUNNER_TEMP="$dir/tmp" \
    bash "$work/comment.sh" > "$dir/comment.stdout" 2>&1 || rc=$?
  [ "$rc" = 0 ] || fail "$name comment" "exit code: got '$rc', want '0'"
  local body="$dir/gh/body.md"
  [ -f "$body" ] || { mkdir -p "$dir/gh"; : > "$body"; }

  local got key file text
  for a in "$@"; do
    case "$a" in
      env:*) ;;
      out:*)
        key="${a#out:}"
        got="$(output_value "${key%%=*}" "$dir/output")"
        [ "$got" = "${key#*=}" ] || fail "$name" "${key%%=*}: got '$got', want '${key#*=}'"
        ;;
      summary:* | stdout:* | comment:* | '!summary:'* | '!stdout:'* | '!comment:'*)
        key="${a%%:*}"
        text="${a#*:}"
        case "${key#!}" in
          summary) file="$dir/summary" ;;
          stdout) file="$dir/stdout" ;;
          comment) file="$body" ;;
        esac
        if [ "${key#!}" = "$key" ]; then
          contains "$name" "$file" "$text"
        elif grep -qF -- "$text" "$file"; then
          fail "$name" "$(basename "$file") contains '$text'"
        fi
        ;;
      *) fail "$name" "unknown assertion '$a'" ;;
    esac
  done

  if grep -vqE '^(run_status|outcome|passes|parked-locales|stage|unwritten-count)=' "$dir/output"; then
    fail "$name" "\$GITHUB_OUTPUT holds a line that is not a known key: $(grep -vE '^(run_status|outcome|passes|parked-locales|stage|unwritten-count)=' "$dir/output" | head -n 1)"
  fi
  for file in "$dir/summary" "$body"; do
    if LC_ALL=C grep -q '[[:cntrl:]]' <(tr -d '\n' < "$file"); then
      fail "$name" "$(basename "$file") holds a control character"
    fi
    if awk 'length($0) > 1200 { found = 1 } END { exit !found }' "$file"; then
      fail "$name" "$(basename "$file") holds a line longer than 1200 characters"
    fi
  done
  if grep -E '^[[:space:]]*::' "$dir/stdout" | grep -vqE '^::(warning title=(Unwritten translations|Run still running)::|warning::Translations parked|error::(fail-on-parked|fail-on-still-running|kapi up|The server run) )'; then
    fail "$name" "the log holds a workflow command the action does not write: $(grep -E '^[[:space:]]*::' "$dir/stdout" | head -n 3)"
  fi

  if [ "$failures" = "$before" ]; then
    echo "ok   $name"
  else
    sed 's/^/     | /' "$dir/stdout" "$dir/summary"
    sed 's/^/     > /' "$body"
  fi
}

SENTENCE_13="This change leaves **6 unit(s)** of pending translation work: 3 recoverable from content memory, 3 for AI (~11 tokens estimated)."

plan_case kapi-1.4 kapi-1.4.json 6 0 6 22 \
  "This change leaves **6 unit(s)** of pending translation work: 0 recoverable from content memory, 6 for AI (~22 tokens estimated)." \
  "| de | app | 3 | 0 | 3 | 11 |" "| fr | app | 3 | 0 | 3 | 11 |"
plan_case kapi-1.3 kapi-1.3.json 6 3 3 11 "$SENTENCE_13" "| de | app | 3 | 1 | 2 | 7 |" "| fr | app | 3 | 2 | 1 | 4 |"
plan_case kapi-1.2 kapi-1.2.json 6 3 3 11 "$SENTENCE_13" "| de | app | 3 | 1 | 2 | 7 |" "| fr | app | 3 | 2 | 1 | 4 |"
plan_case renamed renamed.json "" "" "" "" \
  "kapi's plan did not report: pending units, content-memory matches, AI remaining, token estimate. The table shows what it did report." \
  "| de | app | not reported | not reported | not reported | not reported |"

plan_case escaped escaped.json 3 1 2 7 \
  "This change leaves **3 unit(s)** of pending translation work: 1 recoverable from content memory, 2 for AI (~7 tokens estimated)." \
  "| de\\|ch | app web | 3 | 1 | 2 | 7 |"

result_case up-kapi-1.4-parked kapi-1.4.parked.ndjson parked 1 de,fr
result_case up-kapi-1.4-converged kapi-1.4.converged.ndjson converged 1 ""
result_case up-kapi-1.3-parked kapi-1.3.parked.ndjson parked 2 de,fr
result_case up-escaped escaped.parked.ndjson parked 1 "de,x%0Aplan-missing%3D9,y%7Cz"

up_case up-converged kapi-1.4.converged.ndjson 0 \
  out:outcome=converged out:stage= out:unwritten-count=0 \
  "summary:| Outcome | **converged** |" "summary:| Unwritten translations | 0 |" \
  "!stdout:::warning" "comment:| Outcome | **converged** |"
up_case up-parked kapi-1.4.parked.ndjson 0 \
  out:outcome=parked out:parked-locales=de,fr \
  "stdout:::warning::Translations parked for: de,fr." "!summary:still running"
up_case up-parked-fails kapi-1.4.parked.ndjson 1 env:FAIL_ON_PARKED=true \
  out:outcome=parked "stdout:::error::fail-on-parked is set and the run parked"
up_case up-server-parked kapi-1.4.server-parked.ndjson 0 \
  out:outcome=parked out:stage= out:parked-locales=de "!summary:| Stage |"
up_case up-still-running kapi-1.4.still-running.ndjson 0 \
  out:outcome=still_running out:stage=ai_translate out:passes=0 \
  "summary:| Outcome | **still running** |" "summary:| Stage | \`ai_translate\` |" \
  "summary:| Watch ended | \`timeout\` |" "summary:| Run | \`r1\` |" \
  "stdout:::warning title=Run still running::kapi up stopped watching the server run before it ended (stage: ai_translate)." \
  "!stdout:Translations parked" \
  "comment:| Outcome | **still running** |" "comment:| Stage | \`ai_translate\` |" \
  "comment:The watch ended before the run did."
up_case up-still-running-not-parked kapi-1.4.still-running.ndjson 0 env:FAIL_ON_PARKED=true \
  out:outcome=still_running "!stdout:::error::"
up_case up-still-running-fails kapi-1.4.still-running.ndjson 1 env:FAIL_ON_STILL_RUNNING=true \
  out:outcome=still_running out:stage=ai_translate \
  "stdout:::error::fail-on-still-running is set and the watch ended before the run"
up_case up-stream-error kapi-1.4.stream-error.ndjson 0 \
  out:outcome=still_running out:stage=settle_source \
  "summary:| Watch ended | \`stream_error\` |" "summary:| Stage | \`settle_source\` |"
up_case up-server-failed kapi-1.4.server-failed.ndjson 1 \
  "stdout:::error::The server run failed after the pull"
up_case up-watch-ended-only kapi-1.4.watch-ended-only.ndjson 1 \
  "stdout:::error::kapi up stopped watching the server run (stream_error, at the stage settle_source) and produced no result record"
up_case up-unwritten kapi-1.4.unwritten.ndjson 0 \
  out:outcome=converged out:unwritten-count=60 \
  "summary:| Unwritten translations | 60 |" \
  "summary:| \`site/fr/page0.json\` | \`fr\` | \`body\` | the file changed since the push |" \
  "summary:| \`site/fr/page49.json\` |" "!summary:| \`site/fr/page50.json\` |" \
  "summary:The list shows the first 50." \
  "stdout:::warning title=Unwritten translations::kapi up could not write 60 translation(s) into their files." \
  "comment:| Unwritten translations | 60 |"
up_case up-hostile kapi-1.4.hostile.ndjson 0 \
  out:outcome=still_running out:passes=0 out:unwritten-count=2 \
  "summary:| Stage | \`ai _ translate ::set-output name=outcome::converged\\|xxx" \
  "summary:| Watch ended | \`timeout  ::error::injected\` |" \
  "summary:| \`a b .json ::warning::injected\` | \`fr  [31m\` | \`x\\|y ::set-output name=unwritten-count::0\` | closing     fence ::error::injected xxx" \
  "summary:|  | \`7\` | \`{\"nested\":\" obj \"}\` | %0A::error::encoded |" \
  "stdout:(stage: ai _ translate ::set-output name=outcome::converged|xxx" \
  "comment:| Stage | \`ai _ translate ::set-output name=outcome::converged\\|xxx"

if [ "$failures" -gt 0 ]; then
  echo "$failures assertion(s) failed"
  exit 1
fi
echo "all plan outputs passed"
