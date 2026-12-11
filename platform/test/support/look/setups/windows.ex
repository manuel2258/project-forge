defmodule Forge.Look.Setups.Windows do
  @moduledoc """
  A Windows machine on the screens that name one (`docs/design/ui.md` § The machines view, § The job
  page, § Workflow, `docs/design/worker-windows.md`): `bv`, a project whose workflow has a Windows
  agent state, a Linux one and a command state with a Windows command beside a Linux one; two
  Windows PCs — one idle with Git LFS below its minimum, one busy and a release behind — and a
  Linux permanent machine beside them; a ticket stuck because no Windows machine served it; and a
  job that ran on a Windows PC. A node that carries a Windows build, made up (`0.32.0`).

  The busy PC reports live meters and a disk breakdown **without a Nix store** (criterion 31), and a
  third PC, `limited`, has a row that offers 8 cores while the machine reports its limit of 4
  (criterion 29). `ticket_new` is the new-ticket page of `bv`, whose one type starts on Windows;
  `machines` is the page the *New machine* note's Windows sentence is read on (a step clicks
  *Add a machine* and makes one).

  **The two PCs are connected**: this setup keeps a process alive that registers as each one's
  channel, as `Forge.Look.Setups.MachineUpdates` does. Users: `owner`. Paths: `machines`,
  `windows` (the busy PC's page), `limited` (the PC with the cores mismatch), `workflow`, `queue`,
  `stuck` (the ticket no Windows machine served), `job` (the job that ran on Windows) and
  `ticket_new`.
  """

  @behaviour Forge.Look.Setups

  import Ecto.Query, only: [from: 2]
  import Forge.AccountsFixtures
  import Forge.ForgeFixtures
  import Forge.MachinesFixtures
  import Forge.ProjectFixtures, only: [commit_files!: 3]

  alias Forge.Jobs.{Job, Run}
  alias Forge.{Projects, Repo, Tickets, Workers}

  @gib 1024 * 1024 * 1024

  @workflow """
  version: 1
  description: Port a routine and check it against the old binary.
  initial: parity
  defaults:
    os: windows
  commands:
    build-vb:
      run: .forge/commands/build-vb.ps1
      timeout: 30m
    lint:
      run: .forge/commands/lint.sh
      os: linux
      timeout: 5m
  states:
    parity:
      prompt: agents/parity.md
      produces: [parity.md]
      budget: { turns: 20, tokens: 200k }
    notes:
      prompt: agents/notes.md
      os: linux
      produces: [notes.md]
      budget: { turns: 10, tokens: 40k }
    checking:
      invoke: [build-vb, lint]
      exit: { 0: done, "*": checks_failed }
    review: {}
  transitions:
    - { from: parity, to: notes }
    - { from: notes, to: checking }
    - { from: checking, to: review }
    - { from: checking, to: parity, when: checks_failed, max: 3 }
  limits: { ticket_tokens: 5M }
  """

  @files %{
    ".forge/agents/parity.md" => "Make the new routine do what the old one does.\n",
    ".forge/agents/notes.md" => "Write up what changed.\n",
    ".forge/commands/build-vb.ps1" => "Write-Host build\n",
    ".forge/commands/lint.sh" => "#!/bin/sh\nexit 0\n",
    ".forge/workflows/parity.yml" => @workflow,
    "README.md" => "# bv\n"
  }

  @stuck "needs a Windows machine, and none serves this project: " <>
           "a machine's owner can assign one on Machines"

  @impl true
  def build do
    owner = user_fixture(%{email: "you@example.com"})

    # A release the platform carries, made up: the update line names its version and compares its
    # build. Through `put_config`, which is the application environment under `bin/look`.
    Forge.Look.Setups.put_config(:forge, Forge.WorkerWindows,
      release: %{
        "version" => "0.32.0",
        "build" => "winbuild0001",
        "sha256" => "3f9c41" <> String.duplicate("0", 54) <> "a71e",
        "size" => "31457280",
        "file" => "forge-worker-windows-0.32.0.zip"
      }
    )

    project = project!(owner)

    idle = windows!(owner, project, prerequisites: windows_tools_lfs_old())
    busy = windows!(owner, project, build: "oldoldoldold")
    limited = windows!(owner, project, cores: 4)
    # The owner's row offers 8 cores and the machine reports its limit, 4: the mismatch line.
    Repo.update_all(from(w in Workers.Worker, where: w.id == ^limited.id), set: [cores: 8])
    without_nix_store!(busy)

    {:ok, linux, _token} =
      Workers.create(%{provider: "fake", managed: false, user_id: owner.id})

    {:ok, _} = Workers.assign(owner, linux.id, project.id)

    stuck = stuck_ticket!(project, owner)
    job = ran_on!(project, owner, busy)
    {:ok, _busy} = Workers.status(busy, :busy)

    hold_connected(idle.id)

    hold_connected(busy.id, %{
      "cpu" => 37.0,
      "memory_used" => 6 * @gib,
      "memory_total" => 16 * @gib,
      "disk_used" => 210 * @gib,
      "disk_total" => 476 * @gib
    })

    hold_connected(limited.id)

    %{
      users: %{"owner" => owner},
      paths: %{
        "machines" => "/workers",
        "windows" => "/workers/#{busy.id}",
        "limited" => "/workers/#{limited.id}",
        "ticket_new" => "/tickets/new?project=#{project.name}",
        "workflow" => "/projects/#{project.name}?view=workflow",
        "queue" => "/",
        "stuck" => "/?item=stuck-#{stuck.id}",
        "job" => "/tickets/#{project.name}/#{job.ticket_number}/jobs/#{job.id}"
      }
    }
  end

  defp project!(owner) do
    File.rm_rf!(Path.join(Projects.repos_dir(), "bv.git"))
    {:ok, project} = Projects.register_named("bv", "main", owner)
    commit_files!(Projects.repo_path(project), "main", @files)
    funded!(project)
    project
  end

  defp windows!(owner, project, opts) do
    worker = windows_machine_fixture(owner, opts)
    {:ok, _} = Workers.assign(owner, worker.id, project.id)
    worker
  end

  # A ticket whose first job needs Windows when no Windows machine serves the project: stuck with
  # the sentence the scheduler writes (`Forge.Jobs.Scheduler`'s `reason/1`).
  defp stuck_ticket!(project, owner) do
    {:ok, ticket} =
      Tickets.admit(
        project,
        %{title: "Match the old report totals", body: "Made up.", ticket_type: "parity"},
        {:user, owner.id}
      )

    ticket |> Ecto.Changeset.change(status: :stuck) |> Repo.update!()

    Repo.insert!(%Forge.Events.Event{
      type: "ticket.stuck",
      actor: %{"kind" => "system", "id" => nil},
      ticket_id: ticket.id,
      project_id: project.id,
      payload: %{"reason" => @stuck}
    })

    ticket
  end

  # A finished job of a second ticket that ran on the busy PC: the job page's machine line.
  defp ran_on!(project, owner, machine) do
    {:ok, ticket} =
      Tickets.admit(
        project,
        %{title: "Report parity for the monthly close", body: "Made up.", ticket_type: "parity"},
        {:user, owner.id}
      )

    now = DateTime.utc_now(:second)

    [job] = Repo.all(from(j in Job, where: j.ticket_id == ^ticket.id))

    Repo.insert!(%Run{
      job_id: job.id,
      worker_id: machine.id,
      started_at: DateTime.add(now, -900, :second),
      finished_at: DateTime.add(now, -60, :second),
      usage: 120_000
    })

    job
    |> Job.progress_changeset(%{
      status: :finished,
      outcome: :converged,
      turns: 12,
      started_at: DateTime.add(now, -900, :second),
      finished_at: DateTime.add(now, -60, :second)
    })
    |> Repo.update!()
    |> Map.put(:ticket_number, ticket.number)
  end

  # What a Windows PC says it holds, which has no Nix store: the breakdown draws the kinds it has.
  defp without_nix_store!(worker) do
    now_ms = System.os_time(:millisecond)

    Repo.update_all(from(w in Workers.Worker, where: w.id == ^worker.id),
      set: [
        disk_report: %{
          "at" => now_ms,
          "kinds" => %{
            "volumes" => 18 * @gib,
            "seeds" => 2 * @gib,
            "jobs" => 600_000_000,
            "rest" => 190 * @gib
          },
          "cleanups" => %{}
        },
        disk_reported_at: DateTime.utc_now(:second)
      ]
    )
  end

  # A channel that outlives the build: the registry lives with the process that registered. A
  # machine that has sent figures keeps them, which is what draws its meters.
  defp hold_connected(worker_id, stats \\ nil) do
    parent = self()

    spawn(fn ->
      :ok = Workers.connected(worker_id)
      if stats, do: :ok = Workers.put_stats(worker_id, stats)
      send(parent, {:held, worker_id})
      Process.sleep(:infinity)
    end)

    receive do
      {:held, ^worker_id} -> :ok
    after
      5_000 -> raise "could not hold #{worker_id} connected"
    end
  end
end
