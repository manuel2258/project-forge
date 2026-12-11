defmodule ForgeCore.Workflow.OsTest do
  @moduledoc """
  `os` on a state, a command and under `defaults` (`docs/design/workflow-grammar-v1.md` § Operating
  system, `docs/design/worker-windows.md`): what the parser reads, which values it refuses and
  where, how it resolves nearest-first, and the two things a job that resolves to Windows cannot
  have — an `env`, which is Nix, and Codex.
  """

  use ForgeTest.Case, tier: :unit

  alias ForgeCore.Workflow
  alias ForgeCore.Workflow.{Command, Defaults, Parser, State}

  @base """
  version: 1
  initial: implementing
  commands:
    build: { run: .forge/commands/build.sh, timeout: 10m }
    parity: { run: .forge/commands/parity.ps1, timeout: 10m }
  states:
    implementing:
      prompt: agents/implement.md
      produces: [implementation.md, changeset]
      may_invoke: { build: { max: 3 } }
      budget: { turns: 10, tokens: 200k }
    checking:
      invoke: [build, parity]
      exit: { "0": done, "*": failed }
    review_ready: {}
  transitions:
    - { from: implementing, to: checking }
    - { from: checking, to: review_ready }
    - { from: checking, to: implementing, when: failed, max: 2 }
  limits: { ticket_tokens: 1M }
  """

  defp base_map do
    {:ok, map} = YamlElixir.read_from_string(@base)
    map
  end

  defp put_state(map, state, key, value), do: put_in(map, ["states", state, key], value)
  defp put_command(map, command, key, value), do: put_in(map, ["commands", command, key], value)

  defp errors(map) do
    case Parser.from_map(map) do
      {:ok, _workflow} -> []
      {:error, errors} -> Enum.map(errors, &{&1.path, &1.message})
    end
  end

  defp parsed!(map) do
    assert {:ok, workflow} = Parser.from_map(map)
    workflow
  end

  @os_message "`os` must be `linux` or `windows`"
  @env_message "an `env` cannot be used with `os: windows`, which has no Nix"

  describe "what the parser reads" do
    test "a workflow naming no operating system anywhere reads as Linux everywhere" do
      workflow = parsed!(base_map())

      assert workflow.defaults == nil
      assert workflow.states["implementing"].os == nil
      assert workflow.commands["build"].os == nil
      assert Workflow.os(workflow, "implementing") == :linux
      assert Workflow.os(workflow, "checking") == :linux
      assert Workflow.command_os(workflow, "build", "checking") == :linux
    end

    test "each of a state, a command and the defaults may name one, as an atom" do
      map =
        base_map()
        |> put_state("implementing", "os", "windows")
        |> put_command("parity", "os", "windows")
        |> put_command("build", "os", "linux")
        |> Map.put("defaults", %{"os" => "linux"})

      workflow = parsed!(map)

      assert %State{os: :windows} = workflow.states["implementing"]
      assert %Command{os: :windows} = workflow.commands["parity"]
      assert %Command{os: :linux} = workflow.commands["build"]
      assert %Defaults{os: :linux} = workflow.defaults
    end

    # The words are the person's own, and the path is the repository's `path: message` form.
    test "any other value is refused at the key's own place, with those words" do
      for bad <- ["macos", "Windows", "WINDOWS", "", 1, true, ["windows"]] do
        assert errors(put_state(base_map(), "implementing", "os", bad)) ==
                 [{"states.implementing.os", @os_message}],
               inspect(bad)

        assert errors(put_command(base_map(), "build", "os", bad)) ==
                 [{"commands.build.os", @os_message}],
               inspect(bad)

        assert errors(Map.put(base_map(), "defaults", %{"os" => bad})) ==
                 [{"defaults.os", @os_message}],
               inspect(bad)
      end
    end

    # A human state runs no job on any machine, so naming one for it names it for nothing: the
    # same refusal and the same words as `resources` there.
    test "a human state may not name one" do
      assert errors(put_state(base_map(), "review_ready", "os", "windows")) ==
               [{"states.review_ready.os", "not allowed on a human state (no prompt)"}]
    end

    test "a command state may, and it is what its commands fall back to" do
      workflow = parsed!(put_state(base_map(), "checking", "os", "windows"))

      assert Workflow.os(workflow, "checking") == :windows
      assert Workflow.command_os(workflow, "build", "checking") == :windows
    end

    # `from_pinned/1` is what every stored pin is read with, and no pin written before the key
    # existed has it.
    test "a pin from before the key reads as Linux, and one that has it keeps it" do
      assert {:ok, old} = Parser.from_pinned(base_map())
      assert Workflow.os(old, "implementing") == :linux
      assert Workflow.command_os(old, "parity", "checking") == :linux

      pinned = put_state(base_map(), "implementing", "os", "windows")
      assert {:ok, new} = Parser.from_pinned(pinned)
      assert Workflow.os(new, "implementing") == :windows
    end

    # A rule added to the validator binds the next admission and never a stored pin
    # (`Parser.from_pinned/1`): a Windows state with an `env`, which the validator refuses, is
    # still read.
    test "a pin is not validated, so one a later rule would refuse is still read" do
      pinned =
        base_map()
        |> put_state("implementing", "os", "windows")
        |> put_state("implementing", "env", "default")

      assert {:ok, workflow} = Parser.from_pinned(pinned)
      assert Workflow.os(workflow, "implementing") == :windows
      assert [{"states.implementing", @env_message}] == errors(pinned)
    end
  end

  describe "Workflow.os/2 resolves nearest-first" do
    defp os_of(state, defaults) do
      map =
        base_map()
        |> then(&if(state, do: put_state(&1, "implementing", "os", state), else: &1))
        |> then(&if(defaults, do: Map.put(&1, "defaults", %{"os" => defaults}), else: &1))

      Workflow.os(parsed!(map), "implementing")
    end

    test "the state's, then the defaults', then Linux" do
      assert os_of("windows", "linux") == :windows
      assert os_of("linux", "windows") == :linux
      assert os_of(nil, "windows") == :windows
      assert os_of(nil, "linux") == :linux
      assert os_of("windows", nil) == :windows
      assert os_of(nil, nil) == :linux
    end

    test "a state that does not exist resolves as one declaring nothing" do
      workflow = parsed!(Map.put(base_map(), "defaults", %{"os" => "windows"}))
      assert Workflow.os(workflow, "vanished") == :windows
      assert Workflow.os(parsed!(base_map()), "vanished") == :linux
    end
  end

  describe "Workflow.command_os/3 resolves the command, then its state, then the defaults" do
    defp command_os_of(command, state, defaults) do
      map =
        base_map()
        |> then(&if(command, do: put_command(&1, "parity", "os", command), else: &1))
        |> then(&if(state, do: put_state(&1, "checking", "os", state), else: &1))
        |> then(&if(defaults, do: Map.put(&1, "defaults", %{"os" => defaults}), else: &1))

      Workflow.command_os(parsed!(map), "parity", "checking")
    end

    test "every order of the three" do
      # The command's own wins over both.
      assert command_os_of("linux", "windows", "windows") == :linux
      assert command_os_of("windows", "linux", "linux") == :windows
      # Then the invoking state's, over the defaults.
      assert command_os_of(nil, "windows", "linux") == :windows
      assert command_os_of(nil, "linux", "windows") == :linux
      # Then the defaults.
      assert command_os_of(nil, nil, "windows") == :windows
      assert command_os_of(nil, nil, "linux") == :linux
      # And Linux when nothing names one.
      assert command_os_of(nil, nil, nil) == :linux
    end

    test "an invoking state that does not exist, or a command that does not, is skipped" do
      workflow =
        parsed!(
          base_map()
          |> put_state("checking", "os", "windows")
          |> Map.put("defaults", %{"os" => "windows"})
        )

      assert Workflow.command_os(workflow, "parity", "vanished") == :windows
      assert Workflow.command_os(workflow, "vanished", "checking") == :windows
      assert Workflow.command_os(parsed!(base_map()), "vanished", "vanished") == :linux
    end
  end

  describe "a Windows job has no `env`" do
    test "a state that says so is refused at the state" do
      map =
        base_map()
        |> put_state("implementing", "os", "windows")
        |> put_state("implementing", "env", "default")

      assert errors(map) == [{"states.implementing", @env_message}]
    end

    # The rule is judged where the system is *resolved*, so naming it in `defaults` cannot hide
    # an `env` from it.
    test "and so is one that resolves to Windows through the defaults" do
      map =
        base_map()
        |> Map.put("defaults", %{"os" => "windows"})
        |> put_state("implementing", "env", "default")

      assert errors(map) == [{"states.implementing", @env_message}]
    end

    test "a state that names Linux against Windows defaults may keep its `env`" do
      map =
        base_map()
        |> Map.put("defaults", %{"os" => "windows"})
        |> put_state("implementing", "os", "linux")
        |> put_state("implementing", "env", "default")

      assert errors(map) == []
    end

    test "a Linux state keeps its `env`" do
      assert errors(put_state(base_map(), "implementing", "env", "default")) == []
    end

    test "a command that says so is refused at the command, in the person's words" do
      map =
        base_map()
        |> put_command("parity", "os", "windows")
        |> put_command("parity", "env", "default")

      assert errors(map) == [{"commands.parity", @env_message}]
    end

    test "a command that is Windows because its invoking state is says which state" do
      map =
        base_map()
        |> put_state("checking", "os", "windows")
        |> put_command("build", "env", "default")

      assert errors(map) ==
               [
                 {"commands.build",
                  @env_message <> " (it runs on Windows when `checking` invokes it)"}
               ]
    end

    # `may_invoke` is the other way an agent state reaches a command.
    test "an agent state's `may_invoke` makes it Windows the same way" do
      map =
        base_map()
        |> put_state("implementing", "os", "windows")
        |> put_command("build", "env", "default")

      assert errors(map) ==
               [
                 {"commands.build",
                  @env_message <> " (it runs on Windows when `implementing` invokes it)"}
               ]
    end

    test "every state that makes it Windows is named, and one that does not is not" do
      map =
        base_map()
        |> put_state("checking", "os", "windows")
        |> put_state("implementing", "os", "windows")
        |> put_command("build", "env", "default")

      assert errors(map) ==
               [
                 {"commands.build",
                  @env_message <> " (it runs on Windows when `checking` invokes it)"},
                 {"commands.build",
                  @env_message <> " (it runs on Windows when `implementing` invokes it)"}
               ]

      only_one =
        base_map()
        |> put_state("implementing", "os", "windows")
        |> put_command("build", "env", "default")
        |> put_command("parity", "env", "default")

      assert [{"commands.build", message}] = errors(only_one)
      refute message =~ "checking"
    end

    test "a command that names Linux keeps its `env` under a Windows state" do
      map =
        base_map()
        |> put_state("checking", "os", "windows")
        |> put_command("build", "os", "linux")
        |> put_command("build", "env", "default")

      assert errors(map) == []
    end

    test "a command that names Windows is refused once, not once per invoker" do
      map =
        base_map()
        |> put_state("checking", "os", "windows")
        |> put_command("build", "os", "windows")
        |> put_command("build", "env", "default")

      assert errors(map) == [{"commands.build", @env_message}]
    end

    test "a command with an `env` that nothing makes Windows is not refused" do
      assert errors(put_command(base_map(), "build", "env", "default")) == []

      # Defaults say Windows, and nothing invokes the command: there is no run to be Windows.
      map =
        base_map()
        |> Map.put("defaults", %{"os" => "windows"})
        |> put_command("build", "env", "default")
        |> update_in(["states", "implementing"], &Map.delete(&1, "may_invoke"))
        |> put_state("checking", "invoke", ["parity"])

      assert errors(map) == []
    end
  end

  describe "Codex does not run on Windows" do
    test "a state naming it that resolves to Windows is refused at its harness" do
      map =
        base_map()
        |> put_state("implementing", "os", "windows")
        |> put_state("implementing", "harness", "codex")

      assert [{"states.implementing.harness", message}] = errors(map)
      assert message =~ "codex does not run on Windows"
    end

    test "through the defaults too" do
      map =
        base_map()
        |> Map.put("defaults", %{"os" => "windows"})
        |> put_state("implementing", "harness", "codex")

      assert [{"states.implementing.harness", _message}] = errors(map)
    end

    test "Claude Code on Windows, and Codex on Linux, are fine" do
      claude =
        base_map()
        |> put_state("implementing", "os", "windows")
        |> put_state("implementing", "harness", "claude_code")

      codex = put_state(base_map(), "implementing", "harness", "codex")

      assert errors(claude) == []
      assert errors(codex) == []
    end
  end
end
