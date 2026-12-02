# The campaign over the kit's own guards (ticket 95): each entry removes one thing the guard or the
# case template refuses, and the child suite of `ForgeTest.ChildSuiteTest` must notice.
# Run it with `FORGE_MUTATION=kit` (or `kit#<id>,<id>` for some), or a `test/mutation.flag` holding the
# same, which is how a forge command asks (`ForgeTest.Mutation.selection/2`).
[
  %{
    id: "register-not-traced",
    file: "test/shared/forge_test/guard.ex",
    find: "    {:erlang, :register, 2},\n",
    replace: "",
    tests: ["test/forge_test/child_suite_test.exs"]
  },
  %{
    id: "global-register-not-traced",
    file: "test/shared/forge_test/guard.ex",
    find: "    {:global, :register_name, 2},\n    {:global, :register_name, 3},\n",
    replace: "",
    tests: ["test/forge_test/child_suite_test.exs"]
  },
  %{
    id: "global-re-register-not-traced",
    file: "test/shared/forge_test/guard.ex",
    find: "    {:global, :re_register_name, 2},\n    {:global, :re_register_name, 3},\n",
    replace: "",
    tests: ["test/forge_test/child_suite_test.exs"]
  },
  %{
    id: "followed-supervisor-not-traced",
    file: "test/shared/forge_test/guard.ex",
    find: "for name <- names, pid = Process.whereis(name), do: trace(pid, [writes, reads])",
    replace: "for name <- names, pid = Process.whereis(name), do: {name, pid}",
    tests: ["test/forge_test/child_suite_test.exs"]
  },
  %{
    id: "project-app-nil-takes-core-tiers",
    file: "test/shared/forge_test/case.ex",
    find: "do: Mix.Project.config()[:app]",
    replace: "do: Mix.Project.config()[:app], else: :forge_core",
    tests: ["test/forge_test/child_suite_test.exs"]
  },
  %{
    id: "owner-directory-without-the-os-pid",
    file: "test/shared/forge_test/owner.ex",
    find: ~S|"forge-test-#{System.pid()}-#{id}"|,
    replace: ~S|"forge-test-#{id}"|,
    tests: ["test/forge_test/owner_test.exs"]
  },
  %{
    id: "push-refutation-refused-everywhere",
    file: "test/shared/forge_test/source_check.ex",
    find: "{lower? and refuse?, @refute_push,",
    replace: "{lower?, @refute_push,",
    tests: ["test/forge_test/source_check_test.exs"]
  },
  %{
    id: "marker-not-refused",
    file: "test/shared/forge_test/source_check.ex",
    find: "Regex.match?(@marker, line),",
    replace: "false and Regex.match?(@marker, line),",
    tests: ["test/forge_test/source_check_test.exs"]
  },
  %{
    id: "log-filter-ignores-the-watch-flag",
    file: "test/shared/forge_test/log.ex",
    find: "or Map.get(meta, @key) == true",
    replace: "or false",
    tests: ["test/forge_test/log_test.exs"]
  }
]
