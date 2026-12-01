defmodule Forge.Config do
  @moduledoc """
  Where the platform reads its settings from the application environment.

  `Forge.Config.get_env(scope, default)` is `Application.get_env(:forge, scope, default)` in a
  release, and in `:test` it asks `ForgeTest.Config` first, so that a test sets what it needs for
  **its own processes** and not for the node (`docs/design/testing.md` § No global state): the store's
  directory, the jobs' directories, a limit, a provider. A unit test, with nothing set, gets the
  default and never the environment.

  The overlay's module is named in `config/test.exs` (`config :forge, :test_overlay, ForgeTest.Config`)
  and read with `Application.compile_env/2`, so a release compiles the plain read and does not have
  the module at all.
  """

  @overlay Application.compile_env(:forge, :test_overlay)

  # A cache that production keeps in `:persistent_term` because it is the node's (the answer the
  # registry gave a minute ago, the node's boot time). In `:test` each test keeps its own, in the
  # overlay, and a process no test owns keeps it in `:persistent_term` as a release does.
  if @overlay do
    @doc "What the node remembered under `key` (`:persistent_term` in a release, the test's own in `:test`)."
    def remembered(key, default \\ nil) do
      case @overlay.get_cache(key) do
        {:ok, value} -> value
        :unset -> default
        :global -> :persistent_term.get({__MODULE__, key}, default)
      end
    end

    @doc "Remembers `value` under `key`."
    def remember(key, value) do
      if @overlay.put_cache(key, value) == :global,
        do: :persistent_term.put({__MODULE__, key}, value)

      :ok
    end

    @doc "Forgets what was remembered under `key`."
    def forget(key) do
      if @overlay.erase_cache(key) == :global, do: :persistent_term.erase({__MODULE__, key})
      :ok
    end
  else
    @doc "What the node remembered under `key` (`:persistent_term` in a release, the test's own in `:test`)."
    def remembered(key, default \\ nil), do: :persistent_term.get({__MODULE__, key}, default)

    @doc "Remembers `value` under `key`."
    def remember(key, value) do
      :persistent_term.put({__MODULE__, key}, value)
      :ok
    end

    @doc "Forgets what was remembered under `key`."
    def forget(key) do
      :persistent_term.erase({__MODULE__, key})
      :ok
    end
  end

  if @overlay do
    @doc "One scope of `:forge`'s application environment, as `Application.get_env/3` gives it."
    def get_env(scope, default \\ nil) do
      case @overlay.lookup(:forge, scope) do
        {:ok, value} -> value
        :default -> default
        :global -> Application.get_env(:forge, scope, default)
      end
    end
  else
    @doc "One scope of `:forge`'s application environment, as `Application.get_env/3` gives it."
    def get_env(scope, default \\ nil), do: Application.get_env(:forge, scope, default)
  end
end
