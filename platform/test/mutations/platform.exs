# The campaign over what ticket 95 changed in the platform's test support and in `Forge.Git.spawn_cmd/3`
# (`FORGE_MUTATION=platform`, or a `test/mutation.flag` holding it; `docs/design/testing.md` § Mutation runner).
[
  %{
    id: "spawn-env-wins-over-the-call",
    file: "lib/forge/git/cli.ex",
    find: "Enum.uniq_by(env ++ inherited, &elem(&1, 0))",
    replace: "Enum.uniq_by(inherited ++ env, &elem(&1, 0))",
    tests: ["test/forge/git_spawn_env_test.exs"]
  },
  %{
    id: "spawn-env-not-read",
    file: "lib/forge/git/cli.ex",
    find: "case Forge.Config.get_env(:spawn_env, []) do",
    replace: "case [] do",
    tests: ["test/forge/git_spawn_env_test.exs"]
  },
  %{
    id: "hook-has-no-global-git-config",
    file: "test/support/test_owner_plug.ex",
    find: "] ++ global_config(owner, dir)",
    replace: "]",
    tests: ["test/forge_web/git_lfs_mirror_test.exs"]
  },
  %{
    id: "fixture-push-without-the-test-git-env",
    file: "test/support/fixtures/git_fixtures.ex",
    find: ~S|env: Forge.Config.get_env(:git_env, []) ++ [{"FORGE_INTERNAL", "1"}],|,
    replace: ~S|env: [{"FORGE_INTERNAL", "1"}],|,
    tests: ["test/forge_web/git_lfs_mirror_test.exs"]
  },
  %{
    id: "a-task-is-its-own-owner",
    file: "test/support/test_owner_plug.ex",
    find: "%{pid: pid} -> pid",
    replace: "%{pid: _pid} -> self()",
    tests: ["test/forge_web/git_lfs_hook_test.exs"]
  },
  %{
    id: "supervisor-walk-finds-nothing",
    file: "../core/test/shared/forge_test/guard.ex",
    find: "if match?(%DynamicSupervisor{}, :sys.get_state(pid)) do",
    replace: "if false do",
    tests: ["test/forge/followed_test.exs"]
  },
  %{
    id: "no-supervisor-followed",
    file: "test/support/followed.ex",
    find: "def supervisors, do: [Forge.TaskSupervisor]",
    replace: "def supervisors, do: []",
    tests: ["test/forge/followed_test.exs"]
  },
  %{
    id: "look-guard-ignores-the-owner",
    file: "test/support/look/guard.ex",
    find: "Forge.TestOwnerPlug.call(conn, [])",
    replace: ":ok",
    tests: ["test/forge/look/guard_test.exs"]
  },
  %{
    id: "log-test-never-watches",
    file: "../core/test/shared/forge_test/log.ex",
    find: "Logger.metadata([{@key, true}])",
    replace: ":ok",
    tests: ["test/forge/credentials_test.exs", "test/forge_web/health_test.exs"]
  }
]
