defmodule Forge.Server do
  @moduledoc """
  What the platform's long-lived servers (`Forge.Jobs.Scheduler`, `Forge.MergeQueue.Runner`,
  `Forge.Push.Watch`, `Forge.Schedules.Runner`, `Forge.Push.Digest`) share, so that a test can run
  **its own** beside every other test (`docs/design/testing.md` § No global state).

  In a release each is started by the application with no options: registered under its module's
  name, as it always was. A test starts one with `name: nil` (nothing is registered) and
  `callers: [test_pid]`, which the server keeps as its `$callers`: the SQL sandbox, the guard and
  `ForgeTest.Owner` then treat what it does as the test's. The functions that talk to the server
  find it through `resolve/1`, which in a test is the process that test started
  (`ForgeTest.Config` scope `module`) and otherwise the registered name.
  """

  @doc "`GenServer.start_link/3` for `module`: `name:` defaults to the module's name, and `nil` registers nothing."
  @spec start_link(module(), keyword()) :: GenServer.on_start()
  def start_link(module, opts) do
    gen =
      case Keyword.get(opts, :name, module) do
        nil -> []
        name -> [name: name]
      end

    GenServer.start_link(module, opts, gen)
  end

  @doc "Called first in `init/1`: the process belongs to the test that started it, when one did."
  @spec adopt(keyword()) :: :ok
  def adopt(opts) do
    if callers = opts[:callers], do: Process.put(:"$callers", callers)
    :ok
  end

  @doc "The server to talk to: the calling test's own, or the one registered under the module's name."
  @spec resolve(module()) :: GenServer.server()
  def resolve(module), do: Forge.Config.get_env(module, module)
end
