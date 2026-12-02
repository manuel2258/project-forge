defmodule ForgeWorker.LinkTest.CrashingHarness do
  @moduledoc """
  A driver that raises while the runner builds the command — the moment before the credential is
  opened, and the one crash whose report would print whatever form the credential was carried in.
  """

  @behaviour ForgeWorker.Harness

  @impl true
  def capabilities, do: %{resume: true, streaming_input: true}

  @impl true
  def command(_spec, _job_dir, _opts) do
    send(ForgeTest.Config.get_env(:forge_worker, :crashing_harness_test), {:crashing, self()})
    raise("this driver cannot build a command")
  end

  @impl true
  def parse_line(_line), do: []

  @impl true
  def encode_message(text), do: [text, "\n"]

  @impl true
  def encode_interrupt(id), do: [id, "\n"]

  @impl true
  def driver, do: "claude_code"

  @impl true
  def probe(_opts),
    do: %{driver: "claude_code", name: "Crashing", version: nil, aliases: [], efforts: []}
end

defmodule ForgeWorker.LinkTest.RaisingHarness do
  @moduledoc """
  A driver whose probe blows up instead of answering. `ClaudeCode.probe/1` swallows its own
  failures — a missing binary, an unreachable API — so it is the one thing that cannot reach
  the rescue in `Link.harness_offer/0`, which is what the rescue is for.
  """

  @behaviour ForgeWorker.Harness

  @impl true
  def capabilities, do: %{resume: true, streaming_input: true}

  @impl true
  def command(_spec, _job_dir, _opts), do: {"/bin/true", [], []}

  @impl true
  def parse_line(_line), do: []

  @impl true
  def encode_message(text), do: [text, "\n"]

  @impl true
  def encode_interrupt(id), do: [id, "\n"]

  @impl true
  def driver, do: "raising"

  @impl true
  def probe(_opts), do: raise("this driver cannot describe itself")
end

defmodule ForgeWorker.LinkTest.RecordingSlice do
  @moduledoc """
  `Slice.Direct`, plus a note to the test of what it was asked to confine.

  The interesting part of that note is how the environment was split. A plain value becomes
  `--setenv=NAME=VALUE` on the `systemd-run` command line and an assignment in the wrapper
  shell's own argv; a secret is in neither, nor anywhere else the slice is told, only in the file
  the process loads itself. That split is the difference between a push credential no other user
  can see and one any of them can read out of `/proc/*/cmdline` or the unit's properties —
  `docs/design/secrets.md` § Delivery.
  """

  @behaviour ForgeWorker.Slice

  @impl ForgeWorker.Slice
  def prepare(opts) do
    if test = ForgeTest.Config.get_env(:forge_worker, :slice_reporter),
      do: send(test, {:slice, opts})

    ForgeWorker.Slice.Direct.prepare(opts)
  end

  @impl ForgeWorker.Slice
  defdelegate wrap(executable, args, context), to: ForgeWorker.Slice.Direct

  @impl ForgeWorker.Slice
  defdelegate cleanup(context), to: ForgeWorker.Slice.Direct

  @impl ForgeWorker.Slice
  defdelegate enter(job_id), to: ForgeWorker.Slice.Direct

  @impl ForgeWorker.Slice
  defdelegate own(owner, paths), to: ForgeWorker.Slice.Direct

  @impl ForgeWorker.Slice
  defdelegate run_as(owner, executable, args), to: ForgeWorker.Slice.Direct

  @impl ForgeWorker.Slice
  defdelegate leave(owner, paths), to: ForgeWorker.Slice.Direct

  @impl ForgeWorker.Slice
  defdelegate memory(context), to: ForgeWorker.Slice.Direct

  @impl ForgeWorker.Slice
  defdelegate ended(context, output), to: ForgeWorker.Slice.Direct

  @impl ForgeWorker.Slice
  defdelegate probe(), to: ForgeWorker.Slice.Direct
end

defmodule ForgeWorker.LinkTest.UserSlice do
  @moduledoc """
  `Slice.Direct`, telling the test what happened to the job's user and in what order: made,
  handed the tree, a git command run as it, and gone — with, at that last, whether the ticket's
  template had already been kept, which is what must not happen while the user still owns it.
  """

  @behaviour ForgeWorker.Slice

  @impl ForgeWorker.Slice
  defdelegate prepare(opts), to: ForgeWorker.Slice.Direct

  @impl ForgeWorker.Slice
  defdelegate wrap(executable, args, context), to: ForgeWorker.Slice.Direct

  @impl ForgeWorker.Slice
  defdelegate cleanup(context), to: ForgeWorker.Slice.Direct

  @impl ForgeWorker.Slice
  def enter(job_id) do
    tell({:enter, job_id})
    {:ok, %{job_id: job_id}}
  end

  @impl ForgeWorker.Slice
  def own(_owner, paths) do
    tell({:own, paths})
    :ok
  end

  @impl ForgeWorker.Slice
  def run_as(_owner, executable, args) do
    tell({:as, git_command(args)})
    {executable, args}
  end

  # Whether the ticket's template — which the test names, since only it knows where — was already
  # there when the user went.
  @impl ForgeWorker.Slice
  def leave(_owner, paths) do
    kept =
      case ForgeTest.Config.get_env(:forge_worker, :template_probe) do
        nil -> nil
        template -> File.exists?(template)
      end

    tell({:leave, paths, kept})
    :ok
  end

  defp tell(message) do
    if test = ForgeTest.Config.get_env(:forge_worker, :slice_reporter),
      do: send(test, {:user, message})
  end

  defp git_command(["-c", _setting | rest]), do: git_command(rest)
  defp git_command([command | _rest]), do: command
  @impl ForgeWorker.Slice
  defdelegate memory(context), to: ForgeWorker.Slice.Direct

  @impl ForgeWorker.Slice
  defdelegate ended(context, output), to: ForgeWorker.Slice.Direct

  @impl ForgeWorker.Slice
  defdelegate probe(), to: ForgeWorker.Slice.Direct
end
