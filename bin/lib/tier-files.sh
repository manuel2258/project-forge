#!/usr/bin/env bash
# The test files of a project that declare a tier (`docs/design/testing.md` § Declaring a tier).
#
# **Why the gate names files.** `mix test` compiles every test file it is given, and with none given
# that is all of them, excluded or not: a tier's run of the platform spent 104 of its 131 seconds
# loading all 264 files to run the 287 tests of one tier. A file declares its tier on a `use` line
# (`use Forge.DataCase, tier: :integration`), so the files of a tier are found by looking for
# `tier: :<t>` **anywhere in the file**: one that only mentions the text (a test of the scan, a suite
# written into a heredoc) is given too, which is harmless, because the tag filter
# (`--include tier:<t>`) decides which *tests* run, in a file that holds modules of two tiers as in
# one that only mentions a tier.
#
# Usage: forge_tier_files <project directory> <unit|integration|e2e>
forge_tier_files() {
  (cd "$1" && grep -rlE --include='*_test.exs' "tier: :$2([^a-z0-9_]|$)" test | sort)
}
