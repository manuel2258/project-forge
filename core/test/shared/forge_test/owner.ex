defmodule ForgeTest.Owner do
  @moduledoc """
  The registry of tests that are running, and the answer to "which test did this process come from".

  A test module's template registers the test process (`register/2`) when the test starts and
  removes it when the test ends. Everything else is found through the process dictionary: a
  process a test starts, or a process a started process starts, carries `$callers` (a `Task`, a
  LiveView, anything started with a caller) or `$ancestors` (every OTP process), and `owner/1`
  walks both. `allow/2` is for the process neither list reaches: a request handled by the
  endpoint's own acceptor.

  It is test support: `docs/design/testing.md` § The guard.
  """

  @table :forge_test_owners

  @type info :: %{
          pid: pid(),
          id: pos_integer(),
          tier: :unit | :integration | :e2e,
          module: module(),
          test: atom() | nil,
          legacy: boolean(),
          declared: :unit | :integration | :e2e,
          probe: boolean(),
          dirs: [String.t()]
        }

  @doc "Creates the table, owned by the caller (`ForgeTest.Guard`, which lives as long as the run)."
  def start do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
      :ets.insert(@table, {:root, resolve(System.tmp_dir!())})
      :ets.insert(@table, {:legacy, ForgeTest.Tier.read_legacy()})
    end

    :ok
  end

  @doc """
  Registers `pid` as a running test and returns its info.

  `fields` are `:tier`, `:module`, `:test` and `:legacy`. The temporary directory is not created: it
  is named here (`tmp_dir/1`) and made by whoever first needs it.
  """
  @spec register(pid(), keyword()) :: info()
  def register(pid, fields) do
    id = System.unique_integer([:positive])

    info = %{
      pid: pid,
      id: id,
      tier: Keyword.fetch!(fields, :tier),
      module: Keyword.fetch!(fields, :module),
      test: Keyword.get(fields, :test),
      legacy: Keyword.get(fields, :legacy, false),
      declared: Keyword.get(fields, :declared, Keyword.fetch!(fields, :tier)),
      probe: Keyword.get(fields, :probe, false),
      dirs: []
    }

    :ets.insert(@table, {{:test, pid}, info})
    info
  end

  @doc "Forgets a test and every process `allow/2` tied to it."
  @spec unregister(pid()) :: :ok
  def unregister(pid) do
    :ets.delete(@table, {:test, pid})
    :ets.match_delete(@table, {{:allow, :_}, pid})
    :ets.match_delete(@table, {{:cache, :_}, pid})
    :ets.delete(@table, {:watched, pid})
    :ok
  end

  @doc "Ties `pid` to the test `owner`, for a process whose `$callers` and `$ancestors` do not."
  @spec allow(pid(), pid()) :: :ok
  def allow(owner, pid) do
    :ets.insert(@table, {{:allow, pid}, owner})
    ForgeTest.Guard.follow(pid, owner)
    :ok
  end

  @doc """
  Adds a directory (made by `ExUnit`'s `:tmp_dir`, say) to the ones the test may use.
  """
  @spec add_dir(pid(), String.t()) :: :ok
  def add_dir(test, dir) do
    case :ets.lookup(@table, {:test, test}) do
      [{key, info}] -> :ets.insert(@table, {key, %{info | dirs: [Path.expand(dir) | info.dirs]}})
      [] -> :ok
    end

    :ok
  end

  @doc "The info of the running test `pid` is, or came from; `nil` for a process no test owns."
  @spec info(pid()) :: info() | nil
  def info(pid) when is_pid(pid) do
    # The application starts, and reads its settings, before `test_helper.exs` has started the
    # guard that owns the table: nothing is a test's yet.
    if :ets.whereis(@table) == :undefined, do: nil, else: info_in_table(pid)
  end

  defp info_in_table(pid) do
    # A process that opens a port and exits is gone before the tracer looks, so what an earlier
    # event of the same process taught is kept: the cache answers for it while its test lives.
    case :ets.lookup(@table, {:cache, pid}) do
      [{_, test}] -> cached(pid, test)
      [] -> learn(pid, lookup(pid, 0))
    end
  end

  defp cached(pid, test) do
    case :ets.lookup(@table, {:test, test}) do
      [{_, info}] -> info
      [] -> learn(pid, lookup(pid, 0))
    end
  end

  defp learn(_pid, nil), do: nil

  defp learn(pid, info) do
    if info.pid != pid, do: :ets.insert(@table, {{:cache, pid}, info.pid})
    info
  end

  @doc "The test process `pid` belongs to, or `nil`."
  @spec owner(pid()) :: pid() | nil
  def owner(pid) do
    case info(pid) do
      nil -> nil
      info -> info.pid
    end
  end

  @doc "Every test registered now."
  @spec all() :: [info()]
  def all, do: for({{:test, _}, info} <- :ets.tab2list(@table), do: info)

  @doc """
  The directory a test may make its files in: one name per test, under the system's temporary
  directory. The guard allows exactly this path and what is under it, and nothing else outside
  the code.
  """
  @spec tmp_dir(info()) :: String.t()
  def tmp_dir(%{id: id}), do: Path.join(root(), "forge-test-#{id}")

  @doc "The project's legacy module list as read at start, or `nil` before there is a table."
  @spec legacy() :: [String.t()] | nil
  def legacy do
    case :ets.whereis(@table) do
      :undefined -> nil
      _ -> :ets.lookup_element(@table, :legacy, 2, nil)
    end
  end

  @doc "The temporary root, resolved once at `start/0`: the operation follows symlinks, so the check must too."
  @spec root() :: String.t()
  def root, do: :ets.lookup_element(@table, :root, 2)

  @doc """
  Resolves the symlinks in the part of `path` that exists, and keeps the rest as written.

  The file system follows links, so a lexical comparison of a path with a directory is decorative
  (`CLAUDE.md` § Rules): `/tmp/x/link/../..` and `/tmp/x/link` are different places.
  """
  @spec resolve(String.t()) :: String.t()
  def resolve(path) do
    path |> Path.expand() |> resolve_expanded()
  end

  # The directory part is answered from a cache (`resolve_dir/1`), and only the last name is asked of
  # the file system: a guard that resolves every component of every path it is told about spends a
  # dozen system calls per event, and the tracer, which is one process, falls behind the tests.
  # A directory answered once is answered the same for the rest of the run: a symlink a test
  # makes in a directory already asked about is not seen. The e2e tier, where git follows links, does
  # not use this check.
  defp resolve_expanded("/"), do: "/"

  defp resolve_expanded(path) do
    dir = resolve_dir(Path.dirname(path))
    full = Path.join(dir, Path.basename(path))

    case :file.read_link_all(full) do
      {:ok, target} -> target |> to_string() |> Path.expand(dir) |> resolve_expanded()
      _ -> full
    end
  end

  defp resolve_dir("/"), do: "/"

  defp resolve_dir(dir) do
    case :ets.lookup(@table, {:resolved, dir}) do
      [{_, resolved}] ->
        resolved

      [] ->
        resolved = resolve_expanded(dir)
        :ets.insert(@table, {{:resolved, dir}, resolved})
        resolved
    end
  end

  # A process dictionary read is the only way to see another process's `$callers`.
  defp lookup(_pid, depth) when depth > 32, do: nil

  defp lookup(pid, depth) do
    case :ets.lookup(@table, {:test, pid}) do
      [{_, info}] ->
        info

      [] ->
        case :ets.lookup(@table, {:allow, pid}) do
          [{_, owner}] -> lookup(owner, depth + 1)
          [] -> through_dictionary(pid, depth)
        end
    end
  end

  defp through_dictionary(pid, depth) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dict} -> through_parents(pid, parents(dict), depth)
      nil -> nil
    end
  end

  defp parents(dict) do
    List.wrap(dict[:"$callers"]) ++ for(p <- List.wrap(dict[:"$ancestors"]), is_pid(p), do: p)
  end

  defp through_parents(pid, parents, depth) do
    Enum.find_value(parents, fn parent -> parent != pid && lookup(parent, depth + 1) end)
  end
end
