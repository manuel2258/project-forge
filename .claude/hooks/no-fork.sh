#!/usr/bin/env bash
# Refuse forked subagents: a fork copies the whole parent context into the subagent.
set -euo pipefail
input=$(cat)
if [ "$(jq -r '.tool_input.subagent_type // empty' <<< "$input")" = "fork" ]; then
  echo "Forks are refused here: a fork copies your whole context (often 150k+ tokens) into the subagent. Use the worker agent with a concrete brief (goal, files, what is ruled out, what to return), or scout to locate something." >&2
  exit 2
fi
exit 0
