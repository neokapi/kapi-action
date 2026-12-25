#!/usr/bin/env bash
# Runs the action's steps for `command: check` in a project that may keep its
# rules in Bowrain, against the kapi stub in test/stub: "Read the project's
# context", then "Run kapi" with what that step found, then "Sticky PR comment".
# It asserts whether the rules were read, how the check ended and what the
# comment says. The step scripts are read out of action.yml, so the code under
# test is the code the action ships. Needs yq (v4) and jq.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(dirname "$here")"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

for step in rules run-kapi pr-comment; do
  STEP="$step" yq '.runs.steps[] | select(.id == strenv(STEP)) | .run' "$root/action.yml" > "$work/$step.sh"
  [ -s "$work/$step.sh" ] || { echo "could not read the $step step out of action.yml" >&2; exit 1; }
done

failures=0
fail() {
  echo "FAIL $1: $2"
  failures=$((failures + 1))
}
value() {
  sed -n "s/^$1=//p" "$2" | tail -n 1
}

connected='version: v1
server:
  url: https://bowrain.example'
unconnected='version: v1
defaults:
  source_locale: en'

# rules_case NAME KAPI_YAML VERSION KIND TOKEN SYNC_EXIT WANT_READ WANT_SYNCED WANT_RC WANT_COMMENT
#
# Settings a case adds go in front: SYNC (context-sync), REQUIRE
# (require-rules), ARGS, PROJECT. An empty KAPI_YAML leaves the file out.
# WANT_SYNCED is how often the rules were read from the server.
rules_case() {
  local name="$1" recipe="$2" version="$3" kind="$4" token="$5" sync_exit="$6"
  local want_read="$7" want_synced="$8" want_rc="$9" want_comment="${10}"
  local dir="$work/cases/$name" before="$failures" rc=0
  mkdir -p "$dir/tmp" "$dir/repo"
  : > "$dir/output"; : > "$dir/ran"; : > "$dir/summary"; : > "$dir/sync"
  [ -z "$recipe" ] || printf '%s\n' "$recipe" > "$dir/repo/kapi.yaml"

  (
    cd "$dir/repo"
    export PATH="$here/stub:$PATH" RUNNER_TEMP="$dir/tmp" GITHUB_STEP_SUMMARY="$dir/summary"
    export KAPI_STUB_VERSION="$version" KAPI_STUB_KIND="$kind" KAPI_STUB_SYNC="$dir/sync"
    export KAPI_STUB_SYNC_EXIT="$sync_exit" KAPI_SERVER_TOKEN="$token"
    export COMMAND=check ARGS="${ARGS:---ship}" PROJECT="${PROJECT:-}" PLAN=false
    CONTEXT_SYNC="${SYNC:-auto}" GITHUB_OUTPUT="$dir/output" bash "$work/rules.sh" || exit $?
    RULES_READ="$(value rules-read "$dir/output")"
    RULES_HEAD="$(value rules-head "$dir/output")"
    RULES_WHY="$(value rules-why "$dir/output")"
    export RULES_READ RULES_HEAD RULES_WHY
    REQUIRE_RULES="${REQUIRE:-false}" GITHUB_OUTPUT="$dir/ran" bash "$work/run-kapi.sh" || rc=$?
    GH_STUB_LOG="$dir/gh" GH_TOKEN=unused REPO=neokapi/kapi-action PR_NUMBER=1 \
      RUN_URL="https://github.com/neokapi/kapi-action/actions/runs/1" MODE="" OUTCOME="" \
      GATE="$(value gate "$dir/ran")" RESULT="$(value result "$dir/ran")" \
      CAUSE="$(value did-not-run-cause "$dir/ran")" \
      DID_NOT_RUN_SUMMARY="$(value did-not-run-summary "$dir/ran")" \
      bash "$work/pr-comment.sh"
    exit "$rc"
  ) > "$dir/stdout" 2>&1 || rc=$?

  [ "$rc" = "$want_rc" ] || fail "$name" "exit code: got '$rc', want '$want_rc'"
  local got
  got="$(value rules-read "$dir/output")"
  [ "$got" = "$want_read" ] || fail "$name" "rules-read: got '$got', want '$want_read'"
  got="$(grep -c . "$dir/sync" || true)"
  [ "$got" = "$want_synced" ] || fail "$name" "read the rules $got time(s), want $want_synced"
  got="$(cat "$dir/gh/body.md" 2>/dev/null || true)"
  case "$want_comment" in
    "") [ -z "$got" ] || fail "$name" "posted a comment: $got" ;;
    *) case "$got" in *"$want_comment"*) ;; *) fail "$name" "comment lacks '$want_comment': $got" ;; esac ;;
  esac
  # A sentence about missing rules is written only when they are missing.
  if [ "$want_read" != "false" ] && grep -q "Not checked with your team's rules" "$dir/stdout"; then
    fail "$name" "warned about rules that are not missing"
  fi
  if [ "$want_read" = "false" ] && ! grep -q "^::warning title=Not checked with your team's rules::" "$dir/stdout"; then
    fail "$name" "did not warn that the rules are missing"
  fi

  if [ "$failures" = "$before" ]; then echo "ok   $name"; else sed 's/^/     | /' "$dir/stdout"; fi
}

pass="✅ **Gate: pass**. Every requested gate passed."
without="⚠️ **Gate: pass, without the rules your team keeps in Bowrain**. The gates that did run passed."
unsure="⚠️ **Gate: pass, rules may be missing**. The gates that did run passed."

#          name                  kapi.yaml      version      kind    token sync read  times rc comment
rules_case connected             "$connected"   1.5.0        server  tok   0    true  1     0  "$pass"
rules_case connected-candidate   "$connected"   1.5.0-rc11   server  tok   0    true  1     0  "$pass"
rules_case connected-v           "$connected"   v1.5.0       server  tok   0    true  1     0  "$pass"
rules_case connected-later       "$connected"   2.0.0        server  tok   0    true  1     0  "$pass"
rules_case no-token              "$connected"   1.5.0        server  ""    0    false 0     0  "$without KAPI_SERVER_TOKEN is not set in this job."
rules_case unreachable           "$connected"   1.5.0        server  tok   5    false 1     5  ""
rules_case git-needs-no-token    "$connected"   1.5.0        git     ""    0    true  1     0  "$pass"
rules_case unconnected           "$unconnected" 1.5.0        local   ""    0    none  0     0  "$pass"
rules_case unreadable            "$connected"   1.5.0        ""      tok   0    false 0     0  "$unsure kapi could not read kapi.yaml"
rules_case no-project            ""             1.5.0        local   tok   0    none  0     0  "$pass"
# The token never goes to a kapi that would send it to any server named in kapi.yaml.
rules_case older-connected       "$connected"   1.4.0        server  tok   0    false 0     0  "$without This job runs kapi 1.4.0"
rules_case older-says-local      "$connected"   1.4.0        local   tok   0    false 0     0  "$unsure kapi 1.4.0 could not say"
rules_case older-cannot-say      "$connected"   1.2.0        ""      tok   0    false 0     0  "$unsure kapi 1.2.0 could not say"
rules_case older-unconnected     "$unconnected" 1.2.0        ""      ""    0    none  0     0  "$pass"
rules_case development-build     "$connected"   dev          server  tok   0    false 0     0  "$without"

ARGS="--ship -p docs/kapi.yaml"        rules_case project-in-args  "$connected" 1.5.0 server  tok 0 false 0 0 "$unsure args names the project."
ARGS="--ship --project=docs/kapi.yaml" rules_case project-in-args2 "$connected" 1.5.0 server  tok 0 false 0 0 "$unsure args names the project."

SYNC=pull  rules_case asked-to-read       "$connected"   1.4.0 server  tok 0 true 1 0 "$pass"
SYNC=pull  rules_case asked-to-read-fails "$connected"   1.5.0 server  tok 5 ""   1 5 ""
SYNC=never rules_case unknown-value       "$connected"   1.5.0 server  tok 0 ""   0 1 ""

did_not_run="⚠️ **Did not run** (\`rules_not_read\`): require-rules is set and the project's rules were not read."
REQUIRE=true rules_case required-and-read        "$connected"   1.5.0 server  tok 0 true  1 0 "$pass"
REQUIRE=true rules_case required-without-token   "$connected"   1.5.0 server  ""  0 false 0 4 "$did_not_run KAPI_SERVER_TOKEN is not set"
REQUIRE=true rules_case required-server-removed  "$unconnected" 1.5.0 local   tok 0 none  0 4 "$did_not_run The project names no Bowrain server"
REQUIRE=true rules_case required-project-removed ""             1.5.0 local   tok 0 none  0 4 "$did_not_run The project names no Bowrain server"
REQUIRE=true SYNC=pull rules_case required-asked-unconnected "$unconnected" 1.5.0 local tok 0 none 1 4 "$did_not_run"

if [ "$failures" -gt 0 ]; then
  echo "$failures assertion(s) failed"
  exit 1
fi
echo "every case passed"
