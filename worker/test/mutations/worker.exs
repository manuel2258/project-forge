# The campaign over the worker's guards that ticket 95 touched or moved (`FORGE_MUTATION=worker`, or a
# `test/mutation.flag` holding it; `docs/design/testing.md` § Mutation runner). One entry per guard:
# a comparison, a refusal, an order, a redaction. Each must be killed by the tests it names.
[
  %{
    id: "harness-keeps-the-workers-environment",
    file: "lib/forge_worker/job/proc.ex",
    find: ~S|exec /usr/bin/env -i "$@" <"$prompt" 2>"$stderr"|,
    replace: ~S|exec /usr/bin/env "$@" <"$prompt" 2>"$stderr"|,
    tests: ["test/forge_worker/job/proc_port_contract_test.exs"]
  },
  %{
    id: "checkout-lets-skip-smudge-through",
    file: "lib/forge_worker/checkout/git.ex",
    find: ~s|{"GIT_LFS_SKIP_SMUDGE", nil},|,
    replace: ~s|{"GIT_TERMINAL_PROMPT", "0"},|,
    tests: ["test/forge_worker/job/workspace_lfs_test.exs"]
  },
  %{
    id: "spawn-env-wins-over-the-call",
    file: "lib/forge_worker/config.ex",
    find: "Enum.uniq_by(env ++ spawn_env(), &elem(&1, 0))",
    replace: "Enum.uniq_by(spawn_env() ++ env, &elem(&1, 0))",
    tests: [
      "test/forge_worker/spawn_env_test.exs",
      "test/forge_worker/job/workspace_lfs_test.exs"
    ]
  },
  %{
    id: "port-env-not-charlists",
    file: "lib/forge_worker/config.ex",
    find: "for({k, v} <- vars, do: {String.to_charlist(k), String.to_charlist(v)})",
    replace: "for({k, v} <- vars, do: {k, v})",
    tests: ["test/forge_worker/spawn_env_test.exs"]
  },
  %{
    id: "mount-ignores-the-workers-path",
    file: "lib/forge_worker/archive/mount.ex",
    find: ~S|path when is_binary(path) <- ForgeWorker.Config.system_env("PATH"),|,
    replace: ~S|path when is_binary(path) <- nil,|,
    tests: ["test/forge_worker/archive/mount_e2e_test.exs"]
  },
  %{
    id: "grant-reads-the-vms-platform-url",
    file: "lib/forge_worker/config.ex",
    find: "          Map.get(vars, env)",
    replace: "          System.get_env(env)",
    tests: ["test/forge_worker/archive_test.exs"]
  },
  %{
    id: "volume-snapshots-a-plain-directory",
    file: "test/support/volume_memory.ex",
    find: "not volume?(source) ->\n        {:error, {:not_a_volume, source}}",
    replace: "false ->\n        {:error, {:not_a_volume, source}}",
    tests: ["test/forge_worker/volume/memory_contract_test.exs"]
  },
  %{
    id: "volume-creates-over-a-path-that-exists",
    file: "test/support/volume_memory.ex",
    find: "if File.exists?(path) do\n      {:error, {:exists, path}}",
    replace: "if false do\n      {:error, {:exists, path}}",
    tests: ["test/forge_worker/volume/memory_contract_test.exs"]
  },
  %{
    id: "volume-deletes-a-plain-directory",
    file: "test/support/volume_memory.ex",
    find: "not volume?(path) ->\n        raise Unsupported, path: path",
    replace: "false ->\n        raise Unsupported, path: path",
    tests: [
      "test/forge_worker/volume/memory_test.exs",
      "test/forge_worker/job/command_copy_test.exs"
    ]
  },
  %{
    id: "volume-snapshot-loses-a-directorys-mode",
    file: "test/support/volume_memory.ex",
    find: "File.chmod!(dest, Bitwise.band(stat.mode, 0o7777))",
    replace: "dest",
    tests: ["test/forge_worker/volume/memory_contract_test.exs"]
  },
  %{
    id: "volume-snapshot-follows-links",
    file: "test/support/volume_memory.ex",
    find: "File.ln_s!(File.read_link!(source), dest)",
    replace: "File.cp!(source, dest)",
    tests: ["test/forge_worker/volume/memory_contract_test.exs"]
  },
  %{
    id: "volume-forgets-a-renamed-inode",
    file: "test/support/volume_memory.ex",
    find: "{:ok, %{inode: inode}} -> Agent.get(register(), &MapSet.member?(&1, inode))",
    replace:
      "{:ok, %{inode: inode}} -> Agent.get(register(), &MapSet.member?(&1, inode)) and false",
    tests: ["test/forge_worker/volume/memory_contract_test.exs"]
  },
  %{
    id: "proc-memory-ignores-the-prompt-file",
    file: "test/support/proc_memory.ex",
    find: "{:file, path} -> {File.read!(path), true}",
    replace: "{:file, _path} -> {\"\", true}",
    tests: ["test/forge_worker/job/proc_memory_contract_test.exs"]
  },
  %{
    id: "proc-memory-pipe-is-already-closed",
    file: "test/support/proc_memory.ex",
    find: ":pipe -> {\"\", false}",
    replace: ":pipe -> {\"\", true}",
    tests: ["test/forge_worker/job/proc_memory_contract_test.exs"]
  },
  %{
    id: "proc-memory-keeps-the-codex-login-in-the-environment",
    file: "test/support/proc_memory.ex",
    find: "env |> Map.delete(\"FORGE_CODEX_AUTH\") |> Map.put(\"CODEX_HOME\", home)",
    replace: "env |> Map.put(\"CODEX_HOME\", home)",
    tests: ["test/forge_worker/job/runner_codex_test.exs"]
  },
  %{
    id: "proc-memory-writes-the-codex-login-readable",
    file: "test/support/proc_memory.ex",
    find: "File.chmod!(path, 0o600)",
    replace: "File.chmod!(path, 0o644)",
    tests: ["test/forge_worker/job/runner_codex_test.exs"]
  },
  %{
    id: "fake-claude-keeps-the-prompts-last-newline",
    file: "test/support/fake_claude.ex",
    find: "prompt = String.trim_trailing(read_all(), \"\\n\")",
    replace: "prompt = read_all()",
    tests: ["test/forge_worker/job/runner_test.exs"]
  },
  %{
    id: "codex-ignores-the-version-it-is-given",
    file: "lib/forge_worker/harness/codex.ex",
    find: "Keyword.get_lazy(opts, :codex_version, fn -> version(executable(opts)) end)",
    replace: "version(executable(opts))",
    tests: ["test/forge_worker/job/runner_codex_test.exs"]
  },
  %{
    id: "proc-memory-overwrites-the-log",
    file: "test/support/stand_in.ex",
    find: "defp put_out(%{output: {:log, path}}, text), do: File.write!(path, text, [:append])",
    replace: "defp put_out(%{output: {:log, path}}, text), do: File.write!(path, text)",
    tests: ["test/forge_worker/job/proc_memory_contract_test.exs"]
  },
  %{
    id: "proc-memory-term-gives-no-status",
    file: "test/support/stand_in.ex",
    find: "do: exit({:status, 143})",
    replace: "do: exit({:status, 0})",
    tests: ["test/forge_worker/job/proc_memory_contract_test.exs"]
  },
  %{
    id: "proc-memory-ignoring-term-ends-on-term",
    file: "test/support/stand_in.ex",
    find: "unless state().ignore_term, do: exit({:status, 143})",
    replace: "exit({:status, 143})",
    tests: ["test/forge_worker/job/proc_memory_test.exs"]
  },
  %{
    id: "proc-memory-kill-gives-no-status",
    file: "test/support/proc_memory.ex",
    find: ":killed} ->\n        137",
    replace: ":killed} ->\n        0",
    tests: ["test/forge_worker/job/proc_memory_contract_test.exs"]
  },
  %{
    id: "harness-on-a-pipe-keeps-the-workers-environment",
    file: "lib/forge_worker/job/proc.ex",
    find: ~S|/usr/bin/env -i "$@" 2>"$stderr"; status=$?;|,
    replace: ~S|/usr/bin/env "$@" 2>"$stderr"; status=$?;|,
    tests: ["test/forge_worker/job/proc_port_contract_test.exs"]
  },
  %{
    id: "proc-port-keeps-the-workers-environment",
    file: "lib/forge_worker/job/proc.ex",
    find: ~S|exec /usr/bin/env -i "$@" </dev/null|,
    replace: ~S|exec /usr/bin/env "$@" </dev/null|,
    tests: [
      "test/forge_worker/job/proc_port_contract_test.exs",
      "test/forge_worker/job/command_test.exs"
    ]
  },
  %{
    id: "proc-port-does-not-load-the-secrets",
    file: "lib/forge_worker/job/proc.ex",
    find: "Exec.load_secrets(executable, args, launch[:secrets_file])",
    replace: "{executable, args}",
    tests: ["test/forge_worker/job/proc_port_contract_test.exs"]
  },
  %{
    id: "command-kills-where-it-should-ask-first",
    file: "lib/forge_worker/job/command.ex",
    find: "Proc.impl().signal(port, \"TERM\")",
    replace: "Proc.impl().signal(port, \"KILL\")",
    tests: ["test/forge_worker/job/command_outcome_test.exs"]
  },
  %{
    id: "command-never-signals-the-force-kill",
    file: "lib/forge_worker/job/command.ex",
    find: "Proc.impl().signal(port, \"KILL\")",
    replace: "Proc.impl().signal(port, \"TERM\")",
    tests: ["test/forge_worker/job/command_outcome_test.exs"]
  },
  %{
    id: "command-forgets-a-head-it-was-given",
    file: "lib/forge_worker/job/command.ex",
    find:
      "if head = Keyword.get(opts, :head), do: File.write!(log_path(job_dir), head <> \"\\n\")",
    replace: "_ = Keyword.get(opts, :head)",
    tests: ["test/forge_worker/job/command_outcome_test.exs"]
  },
  %{
    id: "checkout-memory-pushes-over-a-moved-branch",
    file: "test/support/checkout_memory.ex",
    find: "if remote == lease or remote == head do",
    replace: "if true do",
    tests: ["test/forge_worker/checkout/memory_contract_test.exs"]
  },
  %{
    id: "checkout-memory-adopts-anyones-push",
    file: "test/support/checkout_memory.ex",
    find: "remote != lease and ancestor?(remote, local.head) and",
    replace: "remote != lease and",
    tests: ["test/forge_worker/checkout/memory_contract_test.exs"]
  },
  %{
    id: "checkout-memory-keeps-the-strays",
    file: "test/support/checkout_memory.ex",
    find: "    if clean? do",
    replace: "    if false do",
    tests: ["test/forge_worker/checkout/memory_contract_test.exs"]
  },
  %{
    id: "checkout-memory-commits-what-is-ignored",
    file: "test/support/checkout_memory.ex",
    find: "Map.has_key?(tracked, path) or not ignored?(dir, path),",
    replace: "true,",
    tests: ["test/forge_worker/checkout/memory_contract_test.exs"]
  },
  %{
    id: "checkout-memory-squashes-nothing-into-a-commit",
    file: "test/support/checkout_memory.ex",
    find: "    write!(dir, %{local | head: base})\n    {:ok, false}",
    replace: "    write!(dir, %{local | head: base})\n    {:ok, true}",
    tests: ["test/forge_worker/checkout/memory_contract_test.exs"]
  },
  %{
    id: "checkout-memory-keeps-work-under-any-name",
    file: "test/support/checkout_memory.ex",
    find: "if is_binary(job_id) and Regex.match?(~r/\\A[0-9A-Za-z-]+\\z/, job_id) do",
    replace: "if is_binary(job_id) do",
    tests: ["test/forge_worker/checkout/memory_contract_test.exs"]
  },
  %{
    id: "checkout-git-pushes-with-force",
    file: "lib/forge_worker/checkout/git.ex",
    find: ~S|"--force-with-lease=refs/heads/#{branch}:#{lease}"|,
    replace: ~S|"--force"|,
    tests: ["test/forge_worker/checkout/git_contract_test.exs"]
  },
  %{
    id: "checkout-git-leaves-the-strays",
    file: "lib/forge_worker/checkout/git.ex",
    find: ~S|defp maybe_clean(dir, true, opts), do: git(dir, ["clean", "--quiet", "-fd"], opts)|,
    replace: ~S|defp maybe_clean(_dir, true, _opts), do: {:ok, ""}|,
    tests: ["test/forge_worker/checkout/git_contract_test.exs"]
  },
  %{
    id: "checkout-defaults-to-the-fake",
    file: "lib/forge_worker/checkout.ex",
    find: "ForgeWorker.Config.seam(:checkout, ForgeWorker.Checkout.Git)",
    replace: "ForgeWorker.Config.seam(:checkout, ForgeWorker.Checkout.Memory)",
    tests: ["test/forge_worker/seam_defaults_test.exs"]
  },
  %{
    id: "proc-defaults-to-the-fake",
    file: "lib/forge_worker/job/proc.ex",
    find: "ForgeWorker.Config.seam(:proc, ForgeWorker.Job.Proc.Port)",
    replace: "ForgeWorker.Config.seam(:proc, ForgeWorker.Job.Proc.Memory)",
    tests: ["test/forge_worker/seam_defaults_test.exs"]
  },
  %{
    id: "volume-defaults-to-the-fake",
    file: "lib/forge_worker/volume.ex",
    find: "ForgeWorker.Config.get_env(:volume, ForgeWorker.Volume.Copy)",
    replace: "ForgeWorker.Config.get_env(:volume, ForgeWorker.Volume.Memory)",
    tests: ["test/forge_worker/seam_defaults_test.exs"]
  },
  %{
    id: "checkout-memory-remote-of-a-junk-directory",
    file: "test/support/checkout_memory.ex",
    find: "with {:ok, local} <- read(dir), do: write!(dir, %{local | url: url})",
    replace: "write!(dir, %{read!(dir) | url: url})",
    tests: [
      "test/forge_worker/checkout/memory_test.exs",
      "test/forge_worker/job/workspace_volumes_test.exs"
    ]
  },
  %{
    id: "store-download-needs-a-200",
    file: "lib/forge_worker/store.ex",
    find: ~S|{:ok, %{status: 200}} -> :ok|,
    replace: ~S|{:ok, %{}} -> :ok|,
    tests: ["test/forge_worker/store_test.exs"]
  },
  %{
    id: "archive-server-mutations-are-erofs",
    file: "lib/forge_worker/archive/server.ex",
    find: ~S|defp dispatch({:mutating, _type}, state), do: error({:error, :erofs}, state)|,
    replace: ~S|defp dispatch({:mutating, _type}, state), do: error({:error, :enoent}, state)|,
    tests: ["test/forge_worker/archive/server_test.exs"]
  },
  %{
    id: "memory-budget-never-negative",
    file: "lib/forge_worker/config.ex",
    find: ~S|nil -> max(total_memory() - reserve(), 0)|,
    replace: ~S|nil -> total_memory() - reserve()|,
    tests: ["test/forge_worker/config_test.exs"]
  },
  %{
    id: "stats-cpu-counter-going-backwards",
    file: "lib/forge_worker/stats.ex",
    find: ~S|max(busy - busy_was, 0)|,
    replace: ~S|busy - busy_was|,
    tests: ["test/forge_worker/stats_test.exs"]
  },
  %{
    id: "dir-invocation-needs-a-command-name",
    file: "lib/forge_worker/job/dir.ex",
    find:
      ~S|defp invocation(%{"command" => command} = entry) when is_binary(command) and command != "" do|,
    replace: ~S|defp invocation(%{"command" => command} = entry) when is_binary(command) do|,
    tests: ["test/forge_worker/job/dir_test.exs"]
  },
  %{
    id: "slice-job-user-keeps-no-groups",
    file: "lib/forge_worker/slice.ex",
    find: ~S|"--reuid=" <> user, "--regid=" <> gid, "--clear-groups", "--"|,
    replace: ~S|"--reuid=" <> user, "--regid=" <> gid, "--"|,
    tests: ["test/forge_worker/slice_test.exs"]
  },
  %{
    id: "workspace-command-warm-start-off",
    file: "lib/forge_worker/job/workspace.ex",
    find: "with true <- CommandCopy.warm_start?(assignment),",
    replace: "with true <- true,",
    tests: ["test/forge_worker/job/workspace_command_test.exs"]
  },
  %{
    id: "workspace-command-discards-a-leftover",
    file: "lib/forge_worker/job/workspace.ex",
    find: "if File.exists?(dir), do: Volume.impl().delete(dir)",
    replace: "if false, do: Volume.impl().delete(dir)",
    tests: ["test/forge_worker/job/workspace_command_test.exs"]
  },
  %{
    id: "command-copy-keeps-the-later-epoch",
    file: "lib/forge_worker/job/command_copy.ex",
    find: "when is_integer(epoch) and epoch > key.epoch <-",
    replace: "when is_integer(epoch) and epoch >= key.epoch <-",
    tests: ["test/forge_worker/job/command_copy_test.exs"]
  },
  %{
    id: "command-copy-key-needs-a-uuid",
    file: "lib/forge_worker/job/command_copy.ex",
    find: "true <- Regex.match?(@uuid, ticket) do",
    replace: "true <- is_binary(ticket) do",
    tests: [
      "test/forge_worker/job/command_copy_test.exs",
      "test/forge_worker/job/workspace_command_test.exs"
    ]
  },
  %{
    id: "claude-usage-keeps-its-parent",
    file: "lib/forge_worker/harness/claude_code.ex",
    find: "parent_tool_use_id: parent,\n            tokens: %{",
    replace: "parent_tool_use_id: nil,\n            tokens: %{",
    tests: ["test/forge_worker/harness/claude_code_test.exs"]
  }
]
