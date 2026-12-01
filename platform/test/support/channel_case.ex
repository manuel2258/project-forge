defmodule ForgeWeb.ChannelCase do
  @moduledoc """
  Tests that need a channel: the worker socket is the only one the platform has that is not
  LiveView's. Sets up the SQL sandbox the way `Forge.DataCase` does, since a channel talks to
  the database on every message.
  """

  defmacro __using__(opts) do
    ForgeTest.Tier.using(
      opts,
      __CALLER__,
      [:integration, :e2e],
      quote do
        import Phoenix.ChannelTest

        @endpoint ForgeWeb.Endpoint

        import ForgeWeb.ChannelCase
        import Forge.TestServers

        setup tags do
          Forge.TestDirs.own()
          Forge.DataCase.setup_sandbox(tags)
          :ok
        end
      end
    )
  end
end
