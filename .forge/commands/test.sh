#!/usr/bin/env bash
# One project's tests, run as a forge command:
#
#   test <core|worker|platform> [<tier>[+<tier>...]|all] [mix test args...]
#
# **A tier** is `unit`, `integration` or `e2e` (`docs/design/testing.md`), `all` being the three. With
# tiers, each runs in a BEAM of its own, in the pyramid's order, with the filter `--exclude test
# --include tier:<t>` and the arguments after it, and the run stops at the first tier that fails:
# the cheap tiers say within seconds that a change is wrong, and the e2e tier, which has real git,
# shell scripts and Chromium in it, is not started on a change a cheaper tier has refused. Each
# tier's time is printed. With no tier word it is one BEAM and the named files as they are, each test
# held to its own tier's rules.
# `$0` is the pinned copy in $FORGE_JOB, not the checkout, so the repository is found by `cd`ing
# into $FORGE_CHECKOUT (`docs/design/commands.md`).
#
# **This exists so that an agent never runs a suite by hand.** An agent's slice is one core, a
# platform test file that waits on the database takes minutes there, and a run that outlives the
# job's wall clock throws away everything the job spent. A command runs on the command pool with
# the cores the gate gets, and an agent may invoke several at once: `[test platform
# test/forge/a_test.exs]` next to `[test worker]`.
#
# Arguments after the project and the tiers go to `mix test` untouched (a file, `file:LINE`,
# `--stale`, `--only tag`). No `--cover`: the floor is the gate's, and a partial run would fail it.
# Exit status is `mix test`'s (0, or 1 for a failure); 2 is the machine or a wrong call, not the
# change (as `check.sh`).
set -euo pipefail
cd "$FORGE_CHECKOUT"

project="${1:-}"
case "$project" in
  core | worker | platform) shift ;;
  *)
    echo "usage: test <core|worker|platform> [<tier>[+<tier>...]|all] [mix test args...]" >&2
    exit 2
    ;;
esac

missing=()
command -v mix > /dev/null 2>&1 || missing+=(mix)
if [ "$project" = platform ]; then
  for tool in initdb pg_ctl psql; do
    command -v "$tool" > /dev/null 2>&1 || missing+=("$tool")
  done
fi
if [ ${#missing[@]} -gt 0 ]; then
  echo "the tests cannot run on this machine: no ${missing[*]}" >&2
  echo "this is the machine, not the change — nothing was checked" >&2
  exit 2
fi

# shellcheck source=bin/lib/mix-cache.sh
. bin/lib/mix-cache.sh
forge_mix_cache_ensure "$PWD"

if [ "$project" = platform ]; then
  # A throwaway postgres on a unix socket, as `bin/check` starts one (`bin/lib/test-postgres.sh`).
  # Always our own here: a command machine has none, and this one never reads an operator's.
  # shellcheck source=bin/lib/test-postgres.sh
  . bin/lib/test-postgres.sh
  trap forge_test_postgres_stop EXIT
  echo "==> postgres"
  forge_test_postgres_start
fi

# The tiers, when the first argument names some: `unit`, `unit+integration`, `all`.
tiers=()
if [[ "${1:-}" =~ ^(unit|integration|e2e|all)(\+(unit|integration|e2e))*$ ]]; then
  words="${1//+/ }"
  shift
  for tier in unit integration e2e; do
    case " $words " in
      *" $tier "* | *" all "*) tiers+=("$tier") ;;
    esac
  done
fi

cd "$project"
mix deps.get > /dev/null

if [ ${#tiers[@]} -eq 0 ]; then
  echo "==> $project: mix test $*"
  env MIX_ENV=test mix test "$@"
  exit $?
fi

# With no file named, a tier is run on the files that declare it (`bin/lib/tier-files.sh`): given
# none `mix test` compiles every file, and the platform spends most of a unit run doing that. A file
# or a flag the caller names is left as the caller gave it.
# shellcheck source=bin/lib/tier-files.sh
. ../bin/lib/tier-files.sh
named=0
for arg in "$@"; do
  case "$arg" in *.exs | *.exs:* | test | test/*) named=1 ;; esac
done

for tier in "${tiers[@]}"; do
  started="$SECONDS"
  files=()
  if [ "$named" = 0 ]; then
    mapfile -t files < <(forge_tier_files . "$tier")
    if [ ${#files[@]} -eq 0 ]; then
      echo "==> $tier $project: no test file declares it"
      continue
    fi
  fi
  echo "==> $tier $project: mix test --exclude test --include tier:$tier $* (${#files[@]} files)"
  status=0
  env MIX_ENV=test mix test --exclude test --include "tier:$tier" "$@" "${files[@]}" || status=$?
  echo "==> $tier $project took $((SECONDS - started)) s"
  [ "$status" = 0 ] || exit "$status"
done
