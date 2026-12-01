#!/usr/bin/env python3
"""Writes the `**Why end to end.**` paragraph into every e2e module that has none (ticket 86, attempt 8).

The reasons are per file and written by hand below: a module that is e2e says what only the real
thing gives it (`docs/design/testing.md` § When an e2e test is justified).
"""
import re, pathlib

root = pathlib.Path(__file__).resolve().parents[3]
GIT = "real git on a real repository"
MIG = "a real migration run against a database of its own, which the SQL sandbox cannot give it"
R = {
 'worker/test/forge_worker/archive_test.exs': "the archive door's real socket directory and the worker's own system environment.",
 'worker/test/forge_worker/harness_test.exs': "a driver is probed by running a stand-in executable.",
 'worker/test/forge_worker/stats_test.exs': "the machine's own `/proc` and disk figures.",
 'worker/test/forge_worker/store_test.exs': "a real HTTP exchange with a store endpoint over a socket.",
 'worker/test/forge_worker/runtime_config_test.exs': "`config/runtime.exs` evaluated in a VM of its own with a real system environment.",
 'worker/test/forge_worker/fixtures_test.exs': "the kit's real-process fixtures (stand-in harness scripts) do what the e2e tests rely on.",
 'worker/test/forge_worker/log_test.exs': "the worker's log file is written on disk and read back.",
 'worker/test/forge_worker/system_update_script_test.exs': "the update script run by `sh` with a stand-in `nix`.",
 'worker/test/forge_worker/link_test.exs': "the worker's whole link to a platform: a real channel, real git and real harness scripts, and the job's user and slice.",
 'worker/test/forge_worker/slice_test.exs': "a process confined by a slice, and its real exit statuses.",
 'worker/test/forge_worker/codex_update_test.exs': "a stand-in `npm` and `codex` run as processes.",
 'worker/test/forge_worker/harness/codex_test.exs': "a stand-in `codex app-server` driven over its pipes.",
 'worker/test/forge_worker/disk_test.exs': "the file system's own free-space figures.",
 'worker/test/forge_worker/archive/mount_test.exs': "the mount helper run as a process, found on the real `PATH`.",
 'worker/test/forge_worker/job/command_copy_test.exs': "a command run in a real copy of a checkout on disk.",
 'worker/test/forge_worker/config_test.exs': "the machine's real memory and core figures (`/proc/meminfo`).",
 'worker/test/forge_worker/job/dir_test.exs': "real job directories, with their modes and ownership.",
 'worker/test/forge_worker/job_lines_test.exs': "a real harness process's output through the line reader.",
 'worker/test/forge_worker/job/runner_streaming_test.exs': "a stand-in harness process, its stdin and its stdout.",
 'worker/test/forge_worker/volume_test.exs': "a real volume directory tree on disk.",
 'worker/test/forge_worker/cleanups_test.exs': "real directories left by jobs, removed.",
 'worker/test/forge_worker/job/workspace_lfs_test.exs': "real git and git-lfs against a bare repository, and the worker's real environment.",
 'worker/test/forge_worker/job/workspace_test.exs': "real git: clone, checkout, reset and push.",
 'worker/test/forge_worker/job/workspace_volume_test.exs': "real git with the ticket's volume on disk.",
 'worker/test/forge_worker/harness/claude_code_test.exs': "the stand-in Claude Code process, run.",
 'worker/test/forge_worker/job/command_test.exs': "real shell commands run as a job: their exit statuses and the environment they see.",
 'worker/test/forge_worker/archive/server_test.exs': "the 9P protocol spoken over a real unix socket.",
 'worker/test/forge_worker/job/runner_codex_test.exs': "the stand-in Codex process run by the runner.",
 'worker/test/forge_worker/job/runner_test.exs': "stand-in harness processes run by the runner: their signals, exits and environment.",
 'worker/test/forge_worker/job/workspace_seed_test.exs': "real git seeding of a checkout.",
 'worker/test/forge_worker/job/exec_test.exs': "real processes started, and a signal reaching their whole process group.",
 'worker/test/forge_worker/job/workspace_command_test.exs': "real git for a command's checkout.",
 'worker/test/forge_worker/job/workspace_user_test.exs': "a job's user and the real ownership of files.",
 'platform/test/forge/changelog_add_test.exs': "`bin/changelog-add`, a shell script, run.",
 'platform/test/forge/demo_test.exs': "a real repository, the real hooks and a mirror push over the platform's own git endpoint.",
 'platform/test/forge/git_lfs_sweep_test.exs': "real git-lfs objects on disk and the sweep that deletes them.",
 'platform/test/forge/git_hooks_mirror_test.exs': "the real git configuration a hook reads.",
 'platform/test/forge/git_lfs_test.exs': "real git-lfs in a real repository.",
 'platform/test/forge/image_builder_script_test.exs': "the image builder's shell script, run.",
 'platform/test/forge/git_test.exs': "git's own behaviour on a real repository, which `Forge.Git` wraps.",
 'platform/test/forge/merge_test.exs': "a real merge of real branches, the real hooks and a mirror.",
 'platform/test/forge/projects_test.exs': "real repositories made, and made to fail, on disk.",
 'platform/test/forge/release_tag_test.exs': "a real annotated tag object made by git and pushed through `pre-receive`.",
 'platform/test/forge/runtime_config_test.exs': "`config/runtime.exs` evaluated in a VM of its own with a real system environment.",
 'platform/test/forge/release_records_test.exs': "a worker's real git pushes over the platform's HTTP endpoint, and the release records written from them.",
 'platform/test/forge/git_spawn_test.exs': "it counts the real processes the platform starts for git.",
 'platform/test/forge/credentials_test.exs': "the node's real logger, lowered to debug.",
 'platform/test/forge/workers_backfill_test.exs': MIG + ".",
 'platform/test/forge/question_options_backfill_test.exs': MIG + ".",
 'platform/test/forge/usage_migration_test.exs': MIG + ".",
 'platform/test/forge/release_migrate_test.exs': MIG + ".",
 'platform/test/forge/holds_milestones_backfill_test.exs': MIG + ".",
 'platform/test/forge/event_retention_migration_test.exs': MIG + ".",
 'platform/test/forge/job_runs_backfill_test.exs': MIG + ".",
 'platform/test/forge/job_timeouts_migration_test.exs': MIG + ".",
 'platform/test/forge/keep_work_test.exs': "real git branches and a real push through the hooks.",
 'platform/test/forge/look/sandbox_pages_browser_test.exs': "Chromium enforcing a page's sandbox, which no other tier can show.",
 'platform/test/forge/look/watch_test.exs': "the global telemetry and logger handlers the look tool attaches.",
 'platform/test/forge/look/browser_test.exs': "a real Chromium and chromedriver driven through the look tool.",
 'platform/test/forge/look/installed_app_test.exs': "a real Chromium checking the installed app's manifest, service worker and offline page.",
 'platform/test/forge/look/guard_test.exs': "the look tool's refusals, made by the real HTTP server.",
 'platform/test/forge/look/setups_test.exs': "the look setups built against real git and a real database.",
 'platform/test/forge/look/runner_test.exs': "the look runner's steps run as the tool runs them.",
 'platform/test/forge/git/reader_test.exs': "one real `git cat-file --batch` process answering many reads.",
 'platform/test/forge_web/git_lfs_http_test.exs': "git-lfs clients and raw requests against the platform's real HTTP endpoint.",
 'platform/test/forge_web/git_lfs_hook_test.exs': "the real `pre-receive` hook refusing pushes, under real git and git-lfs.",
 'platform/test/forge_web/git_lfs_mirror_test.exs': "a real mirror push of git and git-lfs objects over HTTP.",
 'platform/test/forge_web/git_http_test.exs': "stock git clients against the platform's smart-HTTP endpoint and its real hooks.",
 'platform/test/mix/tasks/forge_admit_test.exs': "a Mix task run as an operator runs it, with real repositories behind it.",
 'platform/test/mix/tasks/forge_git_token_test.exs': "a Mix task run as an operator runs it, minting a token real git can use.",
 'platform/test/mix/tasks/forge_worker_retire_test.exs': "a Mix task run as an operator runs it.",
 'platform/test/mix/tasks/forge_worker_list_test.exs': "a Mix task run as an operator runs it.",
 'platform/test/mix/tasks/forge_worker_new_test.exs': "a Mix task run as an operator runs it.",
 'platform/test/mix/tasks/forge_project_mirror_test.exs': "a Mix task run as an operator runs it, with a real repository whose configuration it writes.",
 'platform/test/mix/tasks/forge_transition_test.exs': "a Mix task run as an operator runs it.",
}
USE = re.compile(r'^\s*use [\w.]+, tier: :e2e', re.M)
done = 0
for rel, reason in R.items():
    f = root / rel
    text = f.read_text()
    if re.search(r'\*\*Why end to end\.\*\*', text):
        continue
    # the first module declared e2e
    m = USE.search(text)
    if not m:
        print('no e2e use:', rel); continue
    head = text[:m.start()]
    mods = list(re.finditer(r'^defmodule ([\w.]+) do\n', head, re.M))
    if not mods:
        print('no module:', rel); continue
    start = mods[-1]
    body_from = start.end()
    para = f"**Why end to end.** {reason[0].upper() + reason[1:]}"
    md = re.search(r'^(\s*)@moduledoc """\n', text[body_from:m.start()], re.M)
    if md:
        at = body_from + md.end()
        close = text.index('"""', at)
        before = text[at:close]
        indent = md.group(1)
        new = before.rstrip('\n') + '\n\n' + indent + para + '\n' + indent
        text = text[:at] + new + text[close:]
    else:
        text = text[:body_from] + '  @moduledoc """\n  ' + para + '\n  """\n\n' + text[body_from:]
    f.write_text(text)
    done += 1
print('written', done)
