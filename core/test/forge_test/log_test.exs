defmodule ForgeTest.LogTest do
  @moduledoc """
  The primary filter that lets one process's low-level lines through (`ForgeTest.Log`): the filter's
  rule on events, and `watch/0` reaching the metadata a line carries. Whether the logger as a whole
  drops what the filter says to is the platform's own two log tests (`Forge.CredentialsLogTest`,
  `ForgeWeb.HealthLogTest`), which see a `[debug]` line from a watched process.
  """

  use ForgeTest.Case, tier: :unit

  alias ForgeTest.Log

  defp event(level, meta \\ %{}), do: %{level: level, msg: {:string, "x"}, meta: meta}

  test "a warning or worse always passes, and a lower line passes only from a watched process" do
    for level <- [:warning, :error, :critical, :alert, :emergency] do
      assert Log.filter(event(level), []) == event(level)
    end

    for level <- [:debug, :info, :notice] do
      assert Log.filter(event(level), []) == :stop
      assert Log.filter(event(level, %{forge_test_debug: false}), []) == :stop
      assert Log.filter(event(level, %{other: true}), []) == :stop
      watched = event(level, %{forge_test_debug: true})
      assert Log.filter(watched, []) == watched
    end
  end

  test "watching puts the flag in the calling process's metadata, and in no one else's" do
    refute Keyword.has_key?(Logger.metadata(), :forge_test_debug)
    Log.watch()
    assert Logger.metadata()[:forge_test_debug] == true

    other = Task.async(fn -> Logger.metadata()[:forge_test_debug] end)
    assert Task.await(other) == nil
  end

  test "installing twice is not an error" do
    assert Log.install() == :ok
    assert Log.install() == :ok
  end
end
