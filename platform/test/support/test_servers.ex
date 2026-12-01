defmodule Forge.TestServers do
  @moduledoc """
  Starts one of the platform's long-lived servers (`Forge.Server`) for a test.

  A test that is held to its tier gets **its own**: not registered under the module's name, kept
  as its `$callers` so that the database sandbox, the guard and `ForgeTest.Owner` count it as the
  test's, and found by the functions that talk to it (`Forge.Jobs.Scheduler.tick/0`) through the
  overlay. A module still on the legacy list gets the named one it always had.
  """

  @doc "Starts `module` under the test's supervisor and returns its pid."
  @spec start_server!(module(), keyword()) :: pid()
  def start_server!(module, opts \\ []) do
    case ForgeTest.Owner.info(self()) do
      %{legacy: false} ->
        opts = Keyword.merge(opts, name: nil, callers: [self()])
        pid = ExUnit.Callbacks.start_supervised!({module, opts})
        ForgeTest.Config.put(:forge, module, pid)
        pid

      _legacy_or_unowned ->
        ExUnit.Callbacks.start_supervised!({module, opts})
    end
  end
end
