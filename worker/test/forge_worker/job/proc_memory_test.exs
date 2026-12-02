defmodule ForgeWorker.Job.ProcMemoryTest do
  @moduledoc """
  What `ForgeWorker.Job.Proc.Memory` refuses to stand in for, and the programs it is given: its own,
  not the contract's. A test that needs what it refuses stays end to end.
  """

  use ForgeTest.Case, tier: :unit

  alias ForgeWorker.Job.Proc.Memory
  alias ForgeWorker.Programs

  defp launch(text, extra \\ %{}) do
    dir = ForgeTest.Case.tmp_dir()
    script = Path.join(dir, "script")
    File.write!(script, text)

    Map.merge(
      %{executable: script, args: [], env: [], cwd: dir, log: Path.join(dir, "log")},
      extra
    )
  end

  test "a `nix develop` environment, a start marker and a slice that wraps are refused" do
    text = Programs.script([])

    assert_raise Memory.Unsupported, ~r/nix develop/, fn ->
      Memory.start(launch(text, %{nix_env: "default"}))
    end

    assert_raise Memory.Unsupported, ~r/start marker/, fn ->
      Memory.start(launch(text, %{marker: "/m"}))
    end

    assert_raise Memory.Unsupported, ~r/slice/, fn ->
      Memory.start(launch(text, %{slice: ForgeWorker.Slice.Systemd, slice_context: %{}}))
    end

    # The identity wrap is what `Slice.Direct` does, and is no refusal.
    handle = Memory.start(launch(text, %{slice: ForgeWorker.Slice.Direct, slice_context: %{}}))
    assert_receive {^handle, {:exit_status, 0}}
  end

  test "a script that is not one of `ForgeWorker.Programs` is refused" do
    assert_raise Memory.Unsupported, ~r/not a `ForgeWorker.Programs` one/, fn ->
      Memory.start(launch("#!/bin/sh\necho hello\n"))
    end
  end

  test "a secrets file in another format is refused, not guessed at" do
    dir = ForgeTest.Case.tmp_dir()
    file = Path.join(dir, "secrets.env")
    File.write!(file, "NAME=unquoted\n")

    assert_raise Memory.Unsupported, ~r/secrets file/, fn ->
      handle = Memory.start(launch(Programs.script([]), %{secrets_file: file}))
      assert_receive {^handle, {:exit_status, _}}
    end
  end

  test "the steps a script carries are the ones it was made from, and a text that is not one has none" do
    steps = [{:echo, "a"}, :wait, {:exit, 2}]
    assert Programs.steps(Programs.script(steps)) == {:ok, steps}
    assert Programs.steps("#!/bin/sh\nexit 0\n") == :error
    assert Programs.steps("# forge-steps: not base64!!\n") == :error
  end

  test "a variable is expanded as sh expands it inside quotes, and an unset one is empty" do
    env = %{"A" => "1", "AB" => "2"}
    assert Programs.expand("$A $AB $C|$A-x", env) == "1 2 |1-x"
  end

  # The contract cannot send TERM before KILL to the real program, which may not have set its trap yet
  # (a real `sh` takes a moment to start); the stand-in is in the test's own BEAM and keeps what it was
  # sent in order, so the TERM is delivered before anything asked afterwards. Each ask is answered by the
  # program's own process, behind the TERM in its mailbox: a program that ended on TERM cannot answer,
  # so the first ask raises however the scheduler runs the two.
  test "a program that ignores TERM is still there after it, and only KILL ends it" do
    handle = Memory.start(launch(Programs.script([:wait_ignoring_term])))

    Memory.signal(handle, "TERM")
    assert Memory.signals(handle) == ["TERM"]
    assert Memory.signals(handle) == ["TERM"]

    Memory.signal(handle, "KILL")

    assert_receive {^handle, {:exit_status, status}}
    assert status == 137
  end
end
