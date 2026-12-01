defmodule Forge.TempFile.Reaper do
  @moduledoc """
  Removes the files `Forge.TempFile.random_file/1` made for a process once that process is gone.
  One server for the node; it keeps a monitor for each process that holds a file.
  """

  use GenServer

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts), do: {:ok, %{by_pid: %{}, by_ref: %{}}}

  @impl true
  def handle_cast({:track, pid, path}, state) do
    case state.by_pid do
      %{^pid => {ref, paths}} ->
        {:noreply, put_in(state.by_pid[pid], {ref, MapSet.put(paths, path)})}

      _first ->
        ref = Process.monitor(pid)

        {:noreply,
         %{
           state
           | by_pid: Map.put(state.by_pid, pid, {ref, MapSet.new([path])}),
             by_ref: Map.put(state.by_ref, ref, pid)
         }}
    end
  end

  def handle_cast({:forget, path}, state) do
    by_pid =
      Map.new(state.by_pid, fn {pid, {ref, paths}} -> {pid, {ref, MapSet.delete(paths, path)}} end)

    {:noreply, %{state | by_pid: by_pid}}
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    {pid, by_ref} = Map.pop(state.by_ref, ref)
    {{_ref, paths}, by_pid} = Map.pop(state.by_pid, pid, {nil, MapSet.new()})
    Enum.each(paths, &File.rm/1)
    {:noreply, %{state | by_pid: by_pid, by_ref: by_ref}}
  end
end
