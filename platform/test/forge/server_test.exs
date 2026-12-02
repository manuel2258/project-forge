defmodule Forge.ServerTest do
  @moduledoc """
  How a caller finds one of the platform's long-lived servers (`Forge.Server.resolve/1`,
  `Forge.Config.server/1`): the test's own when it started one, the module's name otherwise, and
  never the module's *configuration*, which lives under the same key of the application environment.
  Integration, because only there is the application environment read at all.
  """

  use Forge.Case, tier: :integration

  test "with no server of its own a test is sent to the module's registered name" do
    assert Forge.Server.resolve(Forge.Jobs.Scheduler) == Forge.Jobs.Scheduler
  end

  test "a module's configuration is not mistaken for its server" do
    # `config :forge, Forge.Jobs.Scheduler, …` is how a scheduler is configured; read under the
    # module's own name it came back as a keyword list and `GenServer.call/2` was handed that.
    ForgeTest.Config.put(:forge, Forge.Jobs.Scheduler, interval: 10)

    assert Forge.Server.resolve(Forge.Jobs.Scheduler) == Forge.Jobs.Scheduler
  end

  test "the server a test started for itself is the one resolved, for that test only" do
    own = spawn_link(fn -> receive(do: (:never -> :ok)) end)
    Forge.Config.put_server(Forge.Jobs.Scheduler, own)

    assert Forge.Server.resolve(Forge.Jobs.Scheduler) == own

    other = Task.async(fn -> Forge.Server.resolve(Forge.Jobs.Scheduler) end)
    assert Task.await(other) == own, "a process the test started sees its server"
    assert Forge.Server.resolve(Forge.Push.Watch) == Forge.Push.Watch
  end
end
