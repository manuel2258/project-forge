defmodule Forge.Git.Memory.Store do
  @moduledoc """
  What `Forge.Git.Memory` keeps: one state per repository path, in an ETS table that every process
  reads and one process writes (`docs/design/testing.md` § Seams).

  **Keyed by the repository's path, and not by the test that made it.** A path is unique to a test
  (it is under the test's own directory, `Forge.TestDirs`), so a question from a LiveView, a task or
  any process no test started finds the same repository, and `Forge.Git` can route by the path
  alone. Writes go through the server so that a compare-and-swap (`move_branch/4`, a push with a
  lease) is atomic between processes; reads are the table's.

  Started once by `test_helper.exs` (`start/0`). A test's repositories are dropped when it ends
  (`drop_under/1`, from the case templates).
  """

  use GenServer

  @table :forge_git_memory

  @doc "Starts the server unless it is running. Called from `test_helper.exs`."
  @spec start() :: :ok
  def start do
    case GenServer.start(__MODULE__, nil, name: __MODULE__) do
      {:ok, _pid} -> :ok
      {:error, {:already_started, _pid}} -> :ok
    end
  end

  @doc "The state of the repository at `path`, or nil."
  @spec get(String.t()) :: map() | nil
  def get(path) do
    case :ets.whereis(@table) do
      :undefined ->
        nil

      _table ->
        case :ets.lookup(@table, path) do
          [{^path, state}] -> state
          [] -> nil
        end
    end
  end

  @doc "Whether the repository at `path` is in memory."
  @spec member?(String.t()) :: boolean()
  def member?(path) do
    case :ets.whereis(@table) do
      :undefined -> false
      _table -> :ets.member(@table, path)
    end
  end

  @doc "Puts `state` at `path`."
  @spec put(String.t(), map()) :: :ok
  def put(path, state), do: GenServer.call(__MODULE__, {:put, path, state})

  @doc """
  Runs `fun` on the state at `path` inside the server, so that nothing else writes between its
  read and its write. `fun` returns `{reply, new_state}`; the reply is returned, and an exception
  in `fun` is raised in the caller and leaves the state as it was.
  """
  @spec update(String.t(), (map() | nil -> {term(), map()})) :: term()
  def update(path, fun) do
    case GenServer.call(__MODULE__, {:update, path, fun}) do
      {:ok, reply} -> reply
      {:raise, exception, stacktrace} -> reraise exception, stacktrace
    end
  end

  @doc "Removes the repository at `path`."
  @spec drop(String.t()) :: :ok
  def drop(path), do: GenServer.call(__MODULE__, {:drop, path})

  @doc "Removes every repository whose path is `dir` or inside it."
  @spec drop_under(String.t()) :: :ok
  def drop_under(dir), do: GenServer.call(__MODULE__, {:drop_under, dir})

  @impl true
  def init(nil) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, nil}
  end

  @impl true
  def handle_call({:put, path, state}, _from, nil) do
    :ets.insert(@table, {path, state})
    {:reply, :ok, nil}
  end

  def handle_call({:update, path, fun}, _from, nil) do
    reply =
      try do
        {reply, state} = fun.(get(path))
        :ets.insert(@table, {path, state})
        {:ok, reply}
      rescue
        exception -> {:raise, exception, __STACKTRACE__}
      end

    {:reply, reply, nil}
  end

  def handle_call({:drop, path}, _from, nil) do
    :ets.delete(@table, path)
    {:reply, :ok, nil}
  end

  def handle_call({:drop_under, dir}, _from, nil) do
    prefix = String.trim_trailing(dir, "/") <> "/"

    for {path, _state} <- :ets.tab2list(@table),
        path == dir or String.starts_with?(path, prefix),
        do: :ets.delete(@table, path)

    {:reply, :ok, nil}
  end
end
