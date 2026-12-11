defmodule ForgeWorker.RecordingBind do
  @moduledoc """
  A `ForgeWorker.Attachments.Mount` for the folder of attached files that binds nothing and tells
  the test that asked what it was asked — for the folders under the root that test registered with
  `watch/2`, and for no others, which are `Mount.Copy`'s: a copy. **Routed by a root and not by the
  application environment**: the tests that use it are `async`, so a mount one test wrote there was
  taken from another's runner mid-job, and every test's job directory is under a root of its own,
  which is all the routing there needs (`docs/design/attachments.md` § The folder).

  Messages: `{:bound, source, folder}`, `{:refreshed, source, folder}` and `{:unbound, folder}`.
  `watch/2` options: `bind:` what `bind_ro/2` answers (`:ok`), `refresh:` what `refresh/2` answers
  (`:ok`) and `shows:` what `shows?/2` answers — by default whether the folder is bound now, which
  is tracked here (`bound?/1`): a bind that was made and not released since, as the kernel's mount
  table would say.
  """

  @behaviour ForgeWorker.Attachments.Mount

  alias ForgeWorker.Attachments.Mount.Copy

  @table __MODULE__

  @doc "Starts the table, once, in a process that outlives the file that asked."
  def start do
    if :ets.whereis(@table) == :undefined do
      parent = self()

      spawn(fn ->
        :ets.new(@table, [:named_table, :public, :set])
        send(parent, :started)

        receive do
          :stop -> :ok
        end
      end)

      receive do
        :started -> :ok
      end
    end

    :ok
  end

  @doc "The calling test hears of every bind, refresh and unbind under `root` until it ends."
  def watch(root, opts \\ []) do
    :ets.insert(@table, {root, self(), opts})
    ExUnit.Callbacks.on_exit(fn -> :ets.delete(@table, root) end)
    :ok
  end

  @doc "Whether `dir` is bound now: `bind_ro/2` answered `:ok` for it and `unmount/1` has not since."
  def bound?(dir), do: :ets.member(@table, {:bound, dir})

  @doc "Sends `message` to the test that watches the root `dir` is under, if any."
  def tell(dir, message) do
    case lookup(dir) do
      nil -> :ok
      {pid, _opts} -> send(pid, message)
    end

    :ok
  end

  @impl true
  def bind_ro(source, dir) do
    case lookup(dir) do
      nil ->
        Copy.bind_ro(source, dir)

      {pid, opts} ->
        send(pid, {:bound, source, dir})

        case Keyword.get(opts, :bind, :ok) do
          :ok ->
            :ets.insert(@table, {{:bound, dir}})
            :ok

          error ->
            error
        end
    end
  end

  @impl true
  def refresh(source, dir) do
    case lookup(dir) do
      nil ->
        Copy.refresh(source, dir)

      {pid, opts} ->
        send(pid, {:refreshed, source, dir})
        Keyword.get(opts, :refresh, :ok)
    end
  end

  @impl true
  def shows?(source, dir) do
    case lookup(dir) do
      nil -> Copy.shows?(source, dir)
      {_pid, opts} -> Keyword.get_lazy(opts, :shows, fn -> bound?(dir) end)
    end
  end

  @impl true
  def unmount(dir) do
    case lookup(dir) do
      nil ->
        Copy.unmount(dir)

      {pid, _opts} ->
        send(pid, {:unbound, dir})
        :ets.delete(@table, {:bound, dir})
        :ok
    end
  end

  defp lookup(dir) do
    Enum.find_value(:ets.tab2list(@table), fn
      {root, pid, opts} -> if String.starts_with?(dir, root <> "/"), do: {pid, opts}
      {{:bound, _dir}} -> nil
    end)
  end
end
