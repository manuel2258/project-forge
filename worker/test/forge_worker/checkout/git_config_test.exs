defmodule ForgeWorker.Checkout.GitConfigTest do
  @moduledoc """
  What the checkout writes into its own `.git/config` for the agent's own git, and that no program
  is ever started with an empty argument (`docs/design/worker-windows.md` § What Windows does to an
  argument and to a file, the first real run of ticket 101's build): Windows drops an `""` from a
  command line, so `git config credential.helper ""` reached git as `git config credential.helper`
  and every checkout over https failed. The empty entries (the credential helper's reset,
  `lfs.fetchinclude`, `lfs.fetchexclude`) are written as a line of text instead, and the suite holds
  both the result and the rule from Linux, on both hosts.

  **Why end to end.** The result is what real git reads back out of a file the checkout wrote, and a
  mock of `git config` would agree with whatever was written. The credential helper is only written
  for an http(s) URL, so the clone is of a local path and the refresh that follows is given the
  platform's address: the fetch goes to the `origin` the clone set, and git never dials the platform.
  """

  use ForgeTest.Case, tier: :e2e

  alias ForgeWorker.Checkout
  alias ForgeWorker.CheckoutFixtures, as: Remote

  @url "http://platform.example:4000/git/p.git"

  setup do
    test = self()

    # The seam through which the checkout starts a program, seeing each call and passing it on.
    as = fn program, args ->
      send(test, {:ran, program, args})
      {program, args}
    end

    {:ok, remote: Remote.remote(%{"a.txt" => "one\n"}), as: as}
  end

  defp opts(c, dir, url), do: [dir: dir, url: url, branch: "ticket/1", as: c.as]

  # Cloned from the local path, then refreshed with the platform's address, which writes the helper.
  defp checkout!(c, name) do
    dir = Path.join(ForgeTest.Case.tmp_dir(), name)
    :ok = Checkout.ensure(opts(c, dir, c.remote))
    :ok = Checkout.ensure(opts(c, dir, @url))
    dir
  end

  defp values(dir, key) do
    {out, 0} = System.cmd("git", ["config", "--local", "--get-all", key], cd: dir)
    out |> String.split("\n") |> Enum.drop(-1)
  end

  defp config(dir), do: File.read!(Path.join([dir, ".git", "config"]))

  defp drain(acc \\ []) do
    receive do
      {:ran, program, args} -> drain([{program, args} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  for host <- [:linux, :windows] do
    describe "on #{host}" do
      setup do
        ForgeTest.Config.put(:forge_worker, :host_os, unquote(host))
        :ok
      end

      test "the agent's config resets the helper list, then names the platform's helper", c do
        dir = checkout!(c, "reset")

        assert values(dir, "credential.helper") == ["", Checkout.helper(@url)]
        assert values(dir, "lfs.fetchinclude") == [""]
        assert values(dir, "lfs.fetchexclude") == [""]
      end

      test "a refresh that finds them as they should be writes nothing", c do
        dir = checkout!(c, "again")
        before = config(dir)

        :ok = Checkout.ensure(opts(c, dir, @url))
        :ok = Checkout.ensure(opts(c, dir, @url))

        assert config(dir) == before
      end

      test "entries from before are replaced, once each", c do
        dir = Path.join(ForgeTest.Case.tmp_dir(), "stale")
        :ok = Checkout.ensure(opts(c, dir, c.remote))

        for {key, value} <- [
              {"credential.helper", "manager"},
              {"credential.helper", "store"},
              {"lfs.fetchinclude", "*.bin"},
              {"lfs.fetchexclude", "big/*"}
            ] do
          {_out, 0} = System.cmd("git", ["config", "--local", "--add", key, value], cd: dir)
        end

        :ok = Checkout.ensure(opts(c, dir, @url))

        assert values(dir, "credential.helper") == ["", Checkout.helper(@url)]
        assert values(dir, "lfs.fetchinclude") == [""]
        assert values(dir, "lfs.fetchexclude") == [""]
      end

      test "no program is started with an empty argument, at the refresh", c do
        checkout!(c, "calls")
        calls = drain()

        assert calls != []

        for {program, args} <- calls do
          refute "" in args, "#{program} #{inspect(Enum.take(args, 30))}"
        end

        # The settings reached git as one piece each, which is how Windows keeps them.
        assert Enum.any?(calls, fn {_program, args} -> "credential.helper=" in args end)
        assert Enum.any?(calls, fn {_program, args} -> "lfs.fetchinclude=" in args end)
      end
    end
  end

  test "on Linux the empty line is written by sh, run as the job's user", c do
    # The clone is the worker's own and is not seen through `as`; what is missing at the refresh is.
    dir = Path.join(ForgeTest.Case.tmp_dir(), "sh")
    :ok = Checkout.ensure(opts(c, dir, c.remote))

    for key <- ["lfs.fetchinclude", "lfs.fetchexclude"] do
      {_out, 0} = System.cmd("git", ["config", "--local", "--unset-all", key], cd: dir)
    end

    drain()
    :ok = Checkout.ensure(opts(c, dir, @url))

    sh = for {"sh", args} <- drain(), do: args
    assert length(sh) == 3

    for args <- sh do
      assert ["-c", script, "sh", _section, _name] = args
      # The script holds no part of the key: it arrives as arguments.
      refute script =~ "helper"
      refute script =~ "lfs"
    end
  end

  test "on Windows the worker writes the line itself, and no shell is started", c do
    ForgeTest.Config.put(:forge_worker, :host_os, :windows)
    checkout!(c, "no-sh")

    assert for({"sh", _args} <- drain(), do: :sh) == []
  end

  test "an empty argument is raised, on any host, before a program is started", c do
    dir = Path.join(ForgeTest.Case.tmp_dir(), "raised")

    error = assert_raise ArgumentError, fn -> Checkout.ensure(opts(c, dir, "")) end

    assert error.message =~ "empty argument"
    assert drain() == []
    refute File.exists?(dir)
  end
end
