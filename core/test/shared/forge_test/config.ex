defmodule ForgeTest.Config do
  @moduledoc """
  Settings a test sets for its own processes, in place of the application environment
  (`docs/design/testing.md` § No global state).

  Production code that reads an application setting does it through one function per project
  (`Forge.Config.get_env/2` in the platform; the worker has none yet), which in `:test` asks this
  module first. A test that needs a different directory, limit or provider calls `put/3`, and the
  processes of
  **that test** (found through `$callers` and `$ancestors`, `ForgeTest.Owner`) read its value
  while every other test, running at the same moment, reads its own or the default.

  | A reader | finds | in |
  |---|---|---|
  | the test or a process it started | the test's value | any tier |
  | the same, nothing set | the application's value | integration, e2e |
  | the same, nothing set | **nothing: the code's default** | unit (a unit test reads no environment) |
  | a process no test owns | the application's value | — |

  **A module still on the legacy list** (it runs sync, and may be read by processes no test owns)
  gets the value in the application environment as well, and gets the old value back when its test
  ends, which is exactly what it did before: `Application.put_env` and an `on_exit` that restores
  it. Taking a module off the list is what turns the application environment off for it.

  It does nothing in a release: the hook that calls it is compiled only where
  `config :forge, :test_overlay, ForgeTest.Config` says so (`config/test.exs`).
  """

  alias ForgeTest.Owner

  @table :forge_test_owners

  @doc """
  Sets `scope` of `app` for the calling test. **Called from a process no test owns (an `on_exit`
  callback) it does nothing**: the value a test restores there is the one it read through the
  overlay, its own, and writing that to the application environment would leave the next test the
  directories of a test that is over. What the test set goes with the test (`finish/1`).
  """
  @spec put(atom(), term(), term()) :: :ok
  def put(app, scope, value) do
    case Owner.info(self()) do
      nil ->
        :ok

      info ->
        :ets.insert(@table, {{:config, info.pid, app, scope}, value})
        if info.legacy, do: write_through(info, app, scope, value)
        :ok
    end
  end

  @doc """
  Keeps `value` under `key` for the calling test, where production code would keep it in
  `:persistent_term` (a cache that is global by design): `:ok`, or `:global` when no test owns the
  caller, in which case the caller writes `:persistent_term` as it always did.
  """
  @spec put_cache(term(), term()) :: :ok | :global
  def put_cache(key, value) do
    case Owner.info(self()) do
      info when info == nil or info.legacy ->
        :global

      info ->
        :ets.insert(@table, {{:config, info.pid, :cache, key}, value})
        :ok
    end
  end

  @doc "The test's value under `key`: `{:ok, value}`, `:unset` for its owner with nothing kept, `:global` for a caller no test owns."
  @spec get_cache(term()) :: {:ok, term()} | :unset | :global
  def get_cache(key) do
    case Owner.info(self()) do
      info when info == nil or info.legacy ->
        :global

      info ->
        case :ets.lookup(@table, {:config, info.pid, :cache, key}) do
          [{_, value}] -> {:ok, value}
          [] -> :unset
        end
    end
  end

  @doc "Forgets the test's value under `key`; `:global` for a caller no test owns."
  @spec erase_cache(term()) :: :ok | :global
  def erase_cache(key) do
    case Owner.info(self()) do
      info when info == nil or info.legacy ->
        :global

      info ->
        :ets.delete(@table, {:config, info.pid, :cache, key})
        :ok
    end
  end

  @doc "Forgets the calling test's value for `scope`, so the readers see the application's again."
  @spec delete(atom(), term()) :: :ok
  def delete(app, scope) do
    case Owner.info(self()) do
      nil ->
        :ok

      info ->
        :ets.delete(@table, {:config, info.pid, app, scope})
        if info.legacy, do: write_through(info, app, scope, :__delete__)
        :ok
    end
  end

  @doc """
  What the calling test would read for `scope`: its own value, or the application's. For a test that
  builds on what is there (`Keyword.put(get_env(:forge, Scope), :dir, dir)`).
  """
  @spec get_env(atom(), term(), term()) :: term()
  def get_env(app, scope, default \\ nil) do
    case lookup(app, scope) do
      {:ok, value} -> value
      # A unit test reads no environment (`docs/design/testing.md` § The guard): nothing set is the default.
      :default -> default
      :global -> Application.get_env(app, scope, default)
    end
  end

  @doc """
  The overlay's answer for the calling process, which is what the production hook asks:
  `{:ok, value}`, `:default` (a unit test, nothing set: use the code's default) or `:global`.
  """
  @spec lookup(atom(), term()) :: {:ok, term()} | :default | :global
  def lookup(app, scope) do
    case Owner.info(self()) do
      nil -> :global
      info -> lookup_for(info, app, scope)
    end
  end

  defp lookup_for(info, app, scope) do
    case :ets.lookup(@table, {:config, info.pid, app, scope}) do
      [{_, value}] -> {:ok, value}
      [] -> if info.tier == :unit and not info.probe, do: :default, else: :global
    end
  end

  @doc false
  # Called when a test ends: gives the application environment back what a legacy module changed.
  def finish(info) do
    for {{:config_was, pid, app, scope} = key, previous} <-
          :ets.match_object(@table, {{:config_was, info.pid, :_, :_}, :_}) do
      case previous do
        :__unset__ -> Application.delete_env(app, scope)
        value -> Application.put_env(app, scope, value)
      end

      :ets.delete(@table, key)
      pid
    end

    :ets.match_delete(@table, {{:config, info.pid, :_, :_}, :_})
    :ok
  end

  # What a sync module always did, remembered so that it can be undone: the first value there was
  # is the one to give back, whatever the test set in between.
  defp write_through(info, app, scope, value) do
    key = {:config_was, info.pid, app, scope}

    if :ets.lookup(@table, key) == [] do
      previous =
        case Application.fetch_env(app, scope) do
          {:ok, v} -> v
          :error -> :__unset__
        end

      :ets.insert(@table, {key, previous})
    end

    if value == :__delete__,
      do: Application.delete_env(app, scope),
      else: Application.put_env(app, scope, value)
  end
end
