defmodule CheckExitTest do
  @moduledoc """
  The exit status of `bin/check`, which is the gate's verdict and which `.forge/common.yml` routes:
  1 sends a ticket back to `implementing`, 2 retries `checking` because the machine could not run.
  Before ticket 121 a failing test in `core`, `worker` or the platform's cheaper tiers, a Credo
  *design* issue and a shellcheck that could not read a file all exited 2 (Mix, Credo and shellcheck's
  own number for a failure), and a browser that would not start exited 1: both backwards.

  The subject is the script's own exit decision, so what runs is `bin/check` itself, copied into a
  throwaway tree with the three projects' test files, with every tool it calls — `mix`, `shellcheck`,
  `shfmt`, `zig`, `psql` — a stub on `PATH`. The `mix` stub is the one part that is a model, of the
  two things `bin/check`'s verdict depends on: Mix exits with its `--exit-status` (2 when none is
  given) for a failing test, and the platform's e2e partitions exit with the kit's 2
  (`ForgeTest.Machine`) when only the machine failed. What the real Mix and formatter do is held by
  `ForgeTest.MachineSuiteTest`, which runs them.

  **Why end to end.** The subject is a bash script that runs programs and decides its own exit
  status; nothing in the BEAM stands in for a shell, a `PATH` and the files it counts, and a model of
  the script would test the model.
  """

  use ForgeTest.Case, tier: :e2e

  # Each case runs a whole `bin/check` over stubs, which on a machine busy with other suites takes
  # longer than ExUnit's 60 s: a timeout here would be the flake this ticket is about.
  @moduletag timeout: 300_000

  @root Path.expand("../..", __DIR__)

  # Each stub is driven by `STUB_*` variables: `STUB_TEST` is a list of `key=verdict`, where the
  # key is `<project>:<tiers>` (`core:unit`, `worker:unit+integration`) or `platform:e2e:<partition>`,
  # and the verdict is `fail` (what Mix exits with for a failing test), `machine` (the kit's 2) or a
  # status. An unlisted key passes.
  @mix """
  #!/usr/bin/env bash
  printf '%s: %s\\n' "$(basename "$PWD")" "$*" >> "$STUB_LOG"
  project="$(basename "$PWD")"
  verdict() {
    local key="$1" word
    for word in $STUB_TEST; do
      if [ "${word%%=*}" = "$key" ]; then
        case "${word#*=}" in
          fail) exit "$exit_status" ;;
          machine) exit 2 ;;
          *) exit "${word#*=}" ;;
        esac
      fi
    done
    exit 0
  }
  case "$1" in
    check.static) exit "${STUB_STATIC:-0}" ;;
    test.coverage) exit "${STUB_COVERAGE:-0}" ;;
    test)
      exit_status=2
      tiers=()
      export_name=""
      args=("$@")
      for ((i = 0; i < ${#args[@]}; i++)); do
        case "${args[$i]}" in
          --exit-status) exit_status="${args[$((i + 1))]}" ;;
          --export-coverage) export_name="${args[$((i + 1))]}" ;;
          tier:*) tiers+=("${args[$i]#tier:}") ;;
        esac
      done
      mkdir -p cover
      if [ -n "${MIX_TEST_PARTITION:-}" ]; then
        : > "cover/$MIX_TEST_PARTITION.coverdata"
        verdict "$project:e2e:$MIX_TEST_PARTITION"
      fi
      : > "cover/${export_name:-e2e}.coverdata"
      key="$project:$(IFS=+; echo "${tiers[*]}")"
      verdict "$key"
      ;;
    *) exit 0 ;;
  esac
  """

  @tool """
  #!/usr/bin/env bash
  exit "$(printenv "STUB_$(basename "$0" | tr a-z A-Z)" || echo 0)"
  """

  setup do
    base = Path.join(System.tmp_dir!(), "check-exit-#{System.unique_integer([:positive])}")
    tree = Path.join(base, "tree")
    stubs = Path.join(base, "stubs")
    File.mkdir_p!(stubs)

    for file <- [
          "bin/check"
          | Path.wildcard(Path.join(@root, "bin/lib/*.sh"))
            |> Enum.map(&Path.relative_to(&1, @root))
        ] do
      File.mkdir_p!(Path.dirname(Path.join(tree, file)))
      File.cp!(Path.join(@root, file), Path.join(tree, file))
    end

    # One test file in each tier of each project, which is all `forge_tier_files` looks for.
    for project <- ~w(core worker platform), tier <- ~w(unit integration e2e) do
      dir = Path.join([tree, project, "test"])
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "#{tier}_test.exs"), "use ForgeTest.Case, tier: :#{tier}\n")
    end

    File.mkdir_p!(Path.join(tree, "worker/native"))
    File.write!(Path.join(tree, "worker/native/forge_job.c"), "")

    File.write!(Path.join(stubs, "mix"), @mix)

    for tool <- ~w(shellcheck shfmt zig psql initdb pg_ctl),
        do: File.write!(Path.join(stubs, tool), @tool)

    for file <- File.ls!(stubs), do: File.chmod!(Path.join(stubs, file), 0o755)

    on_exit(fn -> File.rm_rf!(base) end)
    %{tree: tree, stubs: stubs, log: Path.join(base, "asked")}
  end

  describe "a gate that finds nothing wrong" do
    test "exits 0", context do
      assert %{status: 0} = check(context)
    end

    test "asks every `mix test` to exit 1 for a failing test", context do
      %{asked: asked} = check(context)
      tests = Enum.filter(asked, &(&1 =~ ": test "))

      assert length(tests) == 8
      assert Enum.all?(tests, &(&1 =~ "--exit-status 1")), inspect(tests)
    end
  end

  describe "a real failure is the change's: exit 1" do
    for {name, env} <- [
          {"a failing core unit test", %{"STUB_TEST" => "core:unit=fail"}},
          {"a failing worker unit or integration test",
           %{"STUB_TEST" => "worker:unit+integration=fail"}},
          {"a failing platform unit or integration test",
           %{"STUB_TEST" => "platform:unit+integration=fail"}},
          {"a failing core e2e test", %{"STUB_TEST" => "core:e2e=fail"}},
          {"a failing worker e2e test", %{"STUB_TEST" => "worker:e2e=fail"}},
          {"a failing platform e2e test", %{"STUB_TEST" => "platform:e2e:2=fail"}},
          {"static, which Credo exits 2 for on a design issue", %{"STUB_STATIC" => "2"}},
          {"shellcheck, which exits 2 for a file it cannot read", %{"STUB_SHELLCHECK" => "2"}},
          {"the coverage floor, which Mix exits 3 for", %{"STUB_COVERAGE" => "3"}}
        ] do
      test name, context do
        assert %{status: 1} = check(context, unquote(Macro.escape(env)))
      end
    end
  end

  describe "a browser that would not start" do
    test "is the machine's, exit 2, when it is all that failed in any partition", context do
      assert %{status: 2, out: out} = check(context, %{"STUB_TEST" => "platform:e2e:3=machine"})
      assert out =~ "this is the machine, not the change"
    end

    test "in every partition is still the machine's", context do
      env = %{
        "STUB_TEST" => "platform:e2e:1=machine platform:e2e:2=machine platform:e2e:3=machine"
      }

      assert %{status: 2} = check(context, env)
    end

    test "with a real failure in another partition is the change's, whichever partition",
         context do
      for real <- 1..3 do
        machine = rem(real, 3) + 1
        env = %{"STUB_TEST" => "platform:e2e:#{machine}=machine platform:e2e:#{real}=fail"}
        assert %{status: 1, out: out} = check(context, env)
        refute out =~ "this is the machine, not the change"
      end
    end

    test "with a killed partition is the change's", context do
      env = %{"STUB_TEST" => "platform:e2e:1=machine platform:e2e:2=255"}
      assert %{status: 1} = check(context, env)
    end

    test "does not excuse a 2 from any step but the platform's e2e", context do
      for key <- ["core:unit", "worker:e2e", "platform:unit+integration"] do
        assert %{status: 1} = check(context, %{"STUB_TEST" => "#{key}=machine"}), key
      end
    end
  end

  describe "a postgres of the gate's own" do
    test "that would not start leaves no cluster behind", context do
      # `psql` failing is "nothing to log in to", so the gate makes one; `initdb` passes and `pg_ctl`
      # does not, which is a server that never came up (or came up too late for `-w`).
      tmp = Path.join(Path.dirname(context.tree), "tmp")
      File.mkdir_p!(tmp)
      env = %{"STUB_PSQL" => "1", "STUB_PG_CTL" => "1", "TMPDIR" => tmp}

      assert %{status: 1, out: out} = check(context, env)
      assert out =~ "==> postgres"
      assert File.ls!(tmp) == []
    end
  end

  test "a command that was killed keeps its status", context do
    assert %{status: 137} = check(context, %{"STUB_TEST" => "core:unit=137"})
  end

  defp check(context, env \\ %{}) do
    File.rm(context.log)

    base = %{
      "PATH" => context.stubs <> ":" <> System.get_env("PATH"),
      "STUB_LOG" => context.log,
      "STUB_TEST" => "",
      "MIX_HOME" => nil,
      "HEX_HOME" => nil
    }

    {out, status} =
      System.cmd("bash", [Path.join(context.tree, "bin/check")],
        cd: context.tree,
        env: Map.to_list(Map.merge(base, env)),
        stderr_to_stdout: true
      )

    asked =
      case File.read(context.log) do
        {:ok, log} -> String.split(log, "\n", trim: true)
        {:error, :enoent} -> []
      end

    %{out: out, status: status, asked: asked}
  end
end
