defmodule ForgeWorker.Disk.Canned do
  @moduledoc """
  A `du` that answers `bytes` for everything it is asked to measure (`ForgeWorker.Disk`'s `run`,
  chosen for a test with `install/1`), for a test whose subject is what the worker does with a size
  and not the measuring: that a copy is kept, swept, held. **It models nothing**: a figure that must
  be what `du` says of real files (a kept copy's folders adding up to its total) is an end-to-end
  test of `Disk` (`ForgeWorker.DiskTest`), which runs the real one. It answers in `du`'s own
  formats, so the code that reads them is exercised.

  Where the list `du` is given is written is the test's own directory (`:tmp_root`).
  """

  @doc "The runner: `du -s … path` answers one line, `du --files0-from=list` one record per name."
  @spec run(non_neg_integer()) :: (String.t(), [String.t()], keyword() -> {String.t(), 0})
  def run(bytes) do
    fn "du", args, _opts ->
      case Enum.find(args, &String.starts_with?(&1, "--files0-from=")) do
        nil ->
          {"#{bytes}\t#{List.last(args)}\n", 0}

        "--files0-from=" <> list ->
          names = list |> File.read!() |> String.split(<<0>>, trim: true)
          {Enum.map_join(names, "", &"#{bytes}\t#{&1}\0"), 0}
      end
    end
  end

  @doc "Makes `run/1` the measuring in force for the calling test, and its own directory the temporary one."
  @spec install(non_neg_integer()) :: :ok
  def install(bytes \\ 4096) do
    ForgeTest.Config.put(:forge_worker, :disk_run, run(bytes))
    ForgeTest.Config.put(:forge_worker, :tmp_root, ForgeTest.Case.tmp_dir())
  end
end
