defmodule ForgeWorker.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  require Logger

  @impl true
  def start(_type, _args) do
    # A Windows machine finds and judges its tools and sets its core limit before the link is up,
    # so that the first `ready` says what it found (`docs/design/worker-windows.md` § Prerequisites and their minimums).
    # Nothing on a Linux machine.
    ForgeWorker.Prerequisites.start()

    children =
      [
        # One runner per running job; started by the link, gone when the job ends.
        {DynamicSupervisor, name: ForgeWorker.Job.Supervisor, strategy: :one_for_one},
        # A conversation is reached by its job id for as long as it is running, because unlike
        # a job it is spoken to while it runs.
        {Registry, keys: :unique, name: ForgeWorker.Job.Registry},
        {Task.Supervisor, name: ForgeWorker.TaskSupervisor},
        # A person looking into a ticket's command copy: one task per request, with no cap
        # (`ForgeWorker.Explore`, criterion 8 of ticket 84), and the timer that lets go of a copy
        # nobody is looking at any more.
        {Task.Supervisor, name: ForgeWorker.Explore.Tasks},
        ForgeWorker.Explore.Holds,
        # Whether this machine can still run anything: asks PID 1 once a minute, hears from a run
        # whose `systemd-run` could not, and is what the link asks before it takes work.
        ForgeWorker.Health,
        # What fills the disk and what each cleanup freed, measured at intervals; started before
        # the link, which it reports to (`docs/design/worker-tier.md` § The disk report).
        ForgeWorker.Disk,
        # A permanent machine bringing itself up to the platform's release: started before the
        # link, which tells it what the platform says and which it tells to pause.
        ForgeWorker.Update
      ] ++ link()

    # A worker that was killed left its jobs' attached-files folders mounted; nothing may walk a job
    # directory under one. And for one release: a 9p mount of the retired archive, which a machine
    # updated in place can still hold from the release before (`Attachments.Mount.unmount_nine_p/2`).
    jobs_root = Path.join(ForgeWorker.Config.root(), "jobs")
    ForgeWorker.Attachments.Mount.unmount_nine_p(jobs_root)
    ForgeWorker.Attachments.sweep(jobs_root)

    # See https://hexdocs.pm/elixir/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: ForgeWorker.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # A machine that has not been told who it is and where the platform is has nothing to dial.
  # That is the case in tests and in a shell on a half-built image, and it is not an error:
  # the release starts, says so, and waits to be configured.
  defp link do
    cond do
      not Application.get_env(:forge_worker, :connect, true) -> []
      ForgeWorker.Config.configured?() -> [ForgeWorker.Link]
      true -> log_unconfigured()
    end
  end

  defp log_unconfigured do
    Logger.warning(
      "no platform configured: set FORGE_WORKER_ID, FORGE_WORKER_TOKEN and FORGE_PLATFORM_URL"
    )

    []
  end
end
