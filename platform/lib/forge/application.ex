defmodule Forge.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  require Logger

  @impl true
  def start(_type, _args) do
    # A billing configuration that cannot work is refused here, not met by the scheduler's first
    # pass as a machine that is never destroyed (`Forge.Workers.check_billing!/0`). No test can see
    # this call go: the application starts once, before any test runs; the check itself is tested.
    Forge.Workers.check_billing!()
    Forge.Workers.check_slices!()

    # The unreachable sweep counts from here at the earliest, so a machine is not overdue for the
    # minutes the platform itself was down (`docs/design/worker-channel.md` § A platform
    # restart). Only where jobs run, which is where the sweep runs. No test sees this call either;
    # `Forge.Workers.booted!/1` is tested through the sweep.
    if Forge.Jobs.config(:run_jobs, true), do: Forge.Workers.booted!()

    # The first file of a language to be drawn pays for compiling its parser from WebAssembly;
    # this moves that off the first request for the languages most of this platform's projects
    # are written in (`ForgeWeb.Highlight`). In the background and never matched on: a warm-up
    # cannot stop a boot, and a parser it did not reach is compiled on first use anyway.
    Lumis.Languages.async_load(~w(elixir heex markdown markdown_inline comment))

    children =
      [
        ForgeWeb.Telemetry,
        Forge.Repo,
        {DNSCluster, query: Application.get_env(:forge, :dns_cluster_query) || :ignore},
        {Phoenix.PubSub, name: Forge.PubSub},
        {Task.Supervisor, name: Forge.TaskSupervisor},
        Forge.TempFile.Reaper,
        # Where a connected worker's channel process registers itself, so the platform has
        # somewhere to look when it wants to speak to a machine.
        {Registry, keys: :unique, name: Forge.Workers.Registry},
        # The merge queue's task for each project registers here, so a new runner can tell a live
        # task's `merging` row from one that was left (`Forge.MergeQueue.Runner`).
        {Registry, keys: :unique, name: Forge.MergeQueue.Registry},
        # Before anything is served: a node whose `SECRET_KEY_BASE` opens none of the credentials
        # it holds refuses to start, rather than starting broken in five places at once.
        Forge.Credentials.KeyCheck,
        # Which of a person's page's batches were applied already, across a reconnect, which is a
        # new LiveView process (`Forge.Pages.Batches`).
        Forge.Pages.Batches,
        # Where a download of a command copy waits for the machine's POST (`Forge.Explore`).
        {Registry, keys: :unique, name: Forge.Explore.Streams},
        # The live lines of the commands that are running, held in memory and stored as nothing
        # (`Forge.Jobs.Lines`).
        Forge.Jobs.Lines,
        # Start to serve requests, typically the last entry
        ForgeWeb.Endpoint
      ] ++ scheduler() ++ digest()

    # See https://elixir.hexdocs.pm/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: Forge.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  # The daily digest goes out from the node that runs jobs, and only when push is configured; so
  # does the push for whatever starts waiting on a person.
  defp digest do
    if Forge.Jobs.config(:run_jobs, true) and Forge.Push.enabled?() do
      [
        {Forge.Push.Digest,
         hour_utc: Application.get_env(:forge, Forge.Push, [])[:digest_hour_utc] || 9},
        Forge.Push.Watch
      ]
    else
      []
    end
  end

  # The scheduler runs jobs on this node; off in tests, which drive jobs explicitly.
  #
  # Recovery is a task beside it rather than part of its `init/1`, and once per boot rather than
  # once per restart. In the scheduler it meant a crash in one scheduling pass recovered the
  # whole node: every running conversation went dormant because one job raised. A task runs when
  # the tree comes up and then finishes, which is what "on boot" means. That it runs after the
  # endpoint is up, while machines may already be rejoining, is harmless: it touches only jobs on
  # rows no machine can join (`Forge.Jobs.recover/0`).
  defp scheduler do
    if Forge.Jobs.config(:run_jobs, true),
      do: [
        {Task, &recover/0},
        Forge.Jobs.Scheduler,
        Forge.MergeQueue.Runner,
        Forge.ImageBuilds.Runner,
        Forge.Attachments.Sweeper,
        Forge.Pages.Bursts,
        Forge.Events.Retention.Sweeper,
        Forge.Queue.Snoozes.Sweeper,
        Forge.Git.Lfs.Sweeper,
        Forge.Schedules.Runner
      ],
      else: []
  end

  defp recover do
    case Forge.Jobs.recover() do
      0 -> :ok
      count -> Logger.info("recovered #{count} interrupted job(s) from a previous run")
    end

    # After the jobs: a ticket left in an update step by a crash between its git work and its record
    # runs the step again, which finds the branch current (`Forge.Engine.recover_updates/0`).
    case Forge.Engine.recover_updates() do
      0 ->
        :ok

      count ->
        Logger.info("entered #{count} update step(s) a previous run may have been interrupted in")
    end
  end

  @impl true
  def config_change(changed, _new, removed) do
    ForgeWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
