defmodule ForgeWorker.Checkout.GitWindowsTest do
  @moduledoc """
  What the checkout tells git on a Windows machine (`docs/design/worker-windows.md` § The profile, and what a job is given,
  criterion 18 of ticket 101): Git for Windows' installer sets `core.autocrlf=true` for the user,
  and a checkout that obeyed it would hand a job files whose line endings are not the ones
  committed. `Checkout.Git` pins `core.autocrlf=false` (and `core.longpaths`, `core.quotepath`) on
  every call there, with `-c`, so the user's global config cannot undo it.

  **Why end to end.** It is real git reading a real global config that has to be outvoted: the
  test gives git a global config with `autocrlf = true` (through `GIT_CONFIG_GLOBAL`, set on the
  one process git is run as, never on the suite's environment) and compares the bytes of what a real
  clone wrote.

  **What the bytes cannot tell apart.** On Windows the checkout says `autocrlf false` twice: as a `-c`
  pin on every call and in the checkout's own config (`git.ex`, the line after the clone). Either alone
  outvotes the user's global setting, so removing only the `-c` pin changes no byte (a mutation run
  showed it), and the test that watches the arguments of every call is what holds it (and the
  other two pins, which no byte shows); removing only the local setting is held by the test of the
  checkout's config.
  """

  use ForgeTest.Case, tier: :e2e

  alias ForgeWorker.Checkout
  alias ForgeWorker.CheckoutFixtures, as: Remote

  @files %{
    "lf.txt" => "one\ntwo\n",
    "crlf.txt" => "one\r\ntwo\r\n",
    "Ärger/Übersicht.vb" => "x\r\n"
  }

  setup do
    config = Path.join(ForgeTest.Case.tmp_dir(), "global.gitconfig")
    File.write!(config, "[core]\n\tautocrlf = true\n")

    # Git run through `env`, so the global config is this file for it and for nothing else.
    as = fn "git", args ->
      {"env", ["GIT_CONFIG_GLOBAL=" <> config, "GIT_CONFIG_NOSYSTEM=1", "git" | args]}
    end

    {:ok, url: Remote.remote(@files), as: as}
  end

  # A first `ensure` clones as the worker itself, whatever `as` says, so the user's global config is
  # reached by the refresh that follows: the tracked files are removed and the refresh's reset writes
  # them again, which is where `core.autocrlf` would convert them.
  defp checkout!(c, name) do
    dir = Path.join(ForgeTest.Case.tmp_dir(), name)
    opts = [dir: dir, url: c.url, branch: "ticket/1", as: c.as]

    :ok = Checkout.ensure(opts)
    for file <- Map.keys(@files), do: File.rm!(Path.join(dir, file))
    :ok = Checkout.ensure(opts)
    dir
  end

  test "on a machine that is not Windows git obeys the user's autocrlf, which is the control",
       c do
    dir = checkout!(c, "linux")

    # With the pin absent the user's `autocrlf = true` converts: if it did not, this test would
    # say nothing about the one below.
    assert File.read!(Path.join(dir, "lf.txt")) == "one\r\ntwo\r\n"
  end

  test "on Windows the pin outvotes the user's autocrlf, and every byte is as committed", c do
    ForgeTest.Config.put(:forge_worker, :host_os, :windows)

    dir = checkout!(c, "windows")

    for {name, bytes} <- @files do
      assert File.read!(Path.join(dir, name)) == bytes, name
    end
  end

  test "the checkout's own config says autocrlf false, so the agent's commits are not converted",
       c do
    ForgeTest.Config.put(:forge_worker, :host_os, :windows)

    dir = checkout!(c, "own-config")

    {out, 0} = System.cmd("git", ["config", "--local", "--get", "core.autocrlf"], cd: dir)
    assert String.trim(out) == "false"
  end

  test "every call git is given carries the three pins on Windows, and none elsewhere", c do
    test = self()

    # The seam through which the checkout starts git, seeing each call's arguments and passing it on.
    spy = fn "git", args ->
      send(test, {:git, args})
      c.as.("git", args)
    end

    run = fn name ->
      dir = Path.join(ForgeTest.Case.tmp_dir(), name)
      opts = [dir: dir, url: c.url, branch: "ticket/1", as: spy]
      :ok = Checkout.ensure(opts)
      :ok = Checkout.ensure(opts)
    end

    run.("linux-calls")
    calls = drain_calls()
    assert calls != []
    refute Enum.any?(calls, &("core.longpaths=true" in &1))

    ForgeTest.Config.put(:forge_worker, :host_os, :windows)
    run.("windows-calls")
    calls = drain_calls()

    assert calls != []

    for call <- calls,
        setting <- ["core.autocrlf=false", "core.longpaths=true", "core.quotepath=false"] do
      assert setting in call,
             "#{inspect(setting)} missing from git #{inspect(Enum.take(call, 40))}"
    end
  end

  defp drain_calls(acc \\ []) do
    receive do
      {:git, args} -> drain_calls([args | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "host_pins/0 is the three settings on Windows and nothing on Linux" do
    assert Checkout.Git.host_pins() == []

    ForgeTest.Config.put(:forge_worker, :host_os, :windows)

    assert Checkout.Git.host_pins() == [
             "-c",
             "core.autocrlf=false",
             "-c",
             "core.longpaths=true",
             "-c",
             "core.quotepath=false"
           ]
  end
end
