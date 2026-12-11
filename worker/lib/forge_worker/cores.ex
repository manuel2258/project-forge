defmodule ForgeWorker.Cores do
  @moduledoc """
  The core limit of a Windows machine: the owner's `FORGE_CORES` is the most the worker, every job
  and every program they start use together (`docs/design/worker-windows.md` § The core limit,
  criterion 13 of ticket 101).

  **Two halves, one number.** The worker's own process is pinned to the first N logical processors
  when it starts (`apply/1`: `forge-job.exe affinity <pid> N`), and every job's Job Object is
  pinned to the same first N (`ForgeWorker.Job.Proc.Windows` passes `--cores N`), so a tool that
  sizes itself by the processor count — MSBuild, `dotnet`, a test runner — sees N. The same N is
  what `ForgeWorker.Config.cores/0` reports as the machine's cores, which is what the platform
  schedules by. Pinning every job to the *same* first N rather than dividing them is deliberate: N
  is a budget for the whole worker, and what the jobs beside each other share is the scheduler's.
  Programs outside the tree (SQL Server's services) are not covered.

  **A limit that could not be set is a prerequisite that failed** (`ForgeWorker.Prerequisites`): the
  machine then takes no job, and its row says *the core limit could not be set* and why, rather than
  reporting a number it does not keep. No `FORGE_CORES` is no limit, and no entry.
  """

  alias ForgeWorker.{Config, Host}

  @doc """
  Applies the limit, and says what happened as prerequisite entries: `[]` when there is none to
  set (a Linux machine, no `FORGE_CORES`), else one `core limit` entry — set, or failed with a
  detail. Options for a test: `:run` (`fn exe, args -> {output, status} | :error end`) and
  `:logical` (the machine's processor count).
  """
  @spec apply(keyword()) :: [map()]
  def apply(opts \\ []) do
    with true <- Host.windows?(), raw when not is_nil(raw) <- Config.cores_setting() do
      [limit(raw |> to_string() |> String.trim(), opts)]
    else
      _none -> []
    end
  end

  defp limit(raw, opts) do
    logical = Keyword.get_lazy(opts, :logical, fn -> :erlang.system_info(:logical_processors) end)
    run = Keyword.get(opts, :run, &run/2)

    case Config.core_limit() do
      {:ok, n} when is_integer(logical) and n > logical ->
        failed(raw, "#{n} is above the machine's #{logical} logical processors")

      {:ok, n} ->
        case run.(Host.job_exe(), ["affinity", os_pid(), Integer.to_string(n)]) do
          {_out, 0} -> entry(raw, nil)
          {out, status} -> failed(raw, "forge-job affinity exited #{status}: #{String.trim(out)}")
          :error -> failed(raw, "#{Host.job_exe()} could not be started")
        end

      _unset_or_not_a_count ->
        failed(raw, "FORGE_CORES must be a whole number above zero")
    end
  end

  defp os_pid, do: System.pid()

  defp failed(raw, detail), do: entry(raw, detail)

  defp entry(raw, nil),
    do: %{"name" => "core limit", "version" => raw, "minimum" => nil, "problem" => nil}

  defp entry(raw, detail) do
    %{
      "name" => "core limit",
      "version" => raw,
      "minimum" => nil,
      "problem" => "failed",
      "detail" => String.slice(detail, 0, 120)
    }
  end

  defp run(exe, args) do
    System.cmd(exe, args, stderr_to_stdout: true)
  rescue
    _error in ErlangError -> :error
  end
end
