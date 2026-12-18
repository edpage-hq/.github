#!/usr/bin/env bash
# Called by action.yml. Writes run=true|false and reason=... to GITHUB_OUTPUT.
# Fails open: whatever goes wrong, the answer is run=true. Written for the
# bash 3.2 of macOS as well (self-hosted Mac runner).
set -uo pipefail
set -f # globs below are patterns to compare, never to expand

decide() {
  {
    echo "run=$1"
    echo "reason=$2"
  } >> "$GITHUB_OUTPUT"
  if [ "$1" = false ]; then
    echo "::notice title=CI skipped::$2"
  else
    echo "$2"
  fi
  exit 0
}

api() {
  [ -n "${TOKEN:-}" ] || return 1
  curl -fsSL --retry 2 \
    -H "Authorization: Bearer $TOKEN" \
    -H "Accept: application/vnd.github+json" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    "${GITHUB_API_URL:-https://api.github.com}/repos/$GITHUB_REPOSITORY/$1"
}

# Glob to anchored extended regex: `**/` any folders (or none), `**` anything,
# `*` anything but a slash, `?` one character but a slash.
glob_to_regex() {
  local glob=$1 re='' i c
  for ((i = 0; i < ${#glob}; i++)); do
    c=${glob:i:1}
    case "$c" in
      '*')
        if [ "${glob:i+1:1}" = '*' ]; then
          if [ "${glob:i+2:1}" = '/' ]; then
            re+='(.*/)?'
            i=$((i + 2))
          else
            re+='.*'
            i=$((i + 1))
          fi
        else
          re+='[^/]*'
        fi
        ;;
      '?') re+='[^/]' ;;
      '.' | '+' | '^' | '$' | '(' | ')' | '[' | ']' | '{' | '}' | '|' | "\\") re+="\\$c" ;;
      *) re+=$c ;;
    esac
  done
  printf '^%s$' "$re"
}

event=${GITHUB_EVENT_NAME:-}

if [ "$event" = workflow_dispatch ] && [ "${RUN_ON_DISPATCH:-true}" != false ]; then
  decide true "Started by hand: running."
fi
if [ "${GITHUB_RUN_ATTEMPT:-1}" != 1 ]; then
  decide true "Re-run: running."
fi

tree=$(git rev-parse 'HEAD^{tree}' 2> /dev/null) || decide true "No checkout to compare: running."

# 1. The same tree already passed under every key.
if [ -n "${KEYS// /}" ]; then
  all_passed=true
  for key in $KEYS; do
    name="ci-pass-$(printf '%s' "$key" | tr -c 'A-Za-z0-9._-' '-')-$tree"
    count=$(api "actions/artifacts?name=$name&per_page=10" 2> /dev/null |
      jq '[.artifacts[] | select(.expired | not)] | length' 2> /dev/null) || count=''
    if [ -z "$count" ]; then
      echo "Could not read the artifacts (missing actions: read?); not skipping on the tree."
      all_passed=false
      break
    fi
    if [ "$count" -eq 0 ]; then
      all_passed=false
      break
    fi
  done
  if [ "$all_passed" = true ]; then
    decide false "Tree ${tree:0:12} already passed ($KEYS): skipping."
  fi
fi

# 2. Every changed file is one the job does not care about.
if [ -z "$(printf '%s' "$IGNORE_PATHS" | tr -d '[:space:]')" ]; then
  decide true "Tree not tested yet: running."
fi

files=''
case "$event" in
  pull_request | pull_request_target)
    number=$(jq -r '.pull_request.number // empty' "$GITHUB_EVENT_PATH")
    [ -n "$number" ] || decide true "No pull request number: running."
    page=1
    while :; do
      chunk=$(api "pulls/$number/files?per_page=100&page=$page" 2> /dev/null | jq -r '.[].filename') ||
        decide true "Could not list the pull request's files: running."
      [ -n "$chunk" ] || break
      files+="$chunk"$'\n'
      [ "$(printf '%s\n' "$chunk" | wc -l)" -ge 100 ] || break
      page=$((page + 1))
      [ "$page" -le 30 ] || decide true "Too many files to check: running."
    done
    ;;
  push)
    before=$(jq -r '.before // empty' "$GITHUB_EVENT_PATH")
    case "$before" in
      '' | 0000000000000000000000000000000000000000) decide true "New branch, nothing to compare with: running." ;;
    esac
    compare=$(api "compare/$before...$GITHUB_SHA" 2> /dev/null) ||
      decide true "Could not compare with the previous push: running."
    [ "$(jq '.files | length' <<< "$compare")" -lt 300 ] ||
      decide true "Too many files to check: running."
    files=$(jq -r '.files[].filename' <<< "$compare")
    ;;
  *) decide true "Tree not tested yet: running." ;;
esac

[ -n "$(printf '%s' "$files" | tr -d '[:space:]')" ] || decide true "No changed file found: running."

regexes=()
for glob in $IGNORE_PATHS; do
  regexes+=("$(glob_to_regex "$glob")")
done

while IFS= read -r file; do
  [ -n "$file" ] || continue
  ignored=false
  for re in "${regexes[@]}"; do
    if [[ $file =~ $re ]]; then
      ignored=true
      break
    fi
  done
  [ "$ignored" = true ] || decide true "$file changed: running."
done <<< "$files"

decide false "Only ignored paths changed ($(printf '%s' "$IGNORE_PATHS" | tr -s '[:space:]' ' ')): skipping."
