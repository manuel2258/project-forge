defmodule Forge.WorkersOsTest do
  @moduledoc """
  The operating system as a dimension of the gate (`docs/design/provisioning.md` § The gate,
  `docs/design/worker-windows.md`): a machine says what it runs at its join and its tools at
  `ready`; a job is placed only on a machine of its own operating system, never on a Windows
  machine whose tools fail, and no template ever makes a machine for Windows. And what follows from
  a job that has none: the ticket's stuck reason, or the sentence it waits under.
  """

  use Forge.DataCase, tier: :integration

  import Forge.AccountsFixtures
  import Forge.ForgeFixtures
  import Forge.ImageBuildsFixtures, only: [put_release: 0]
  import Forge.MachinesFixtures

  alias Forge.{Engine, FakeWorker, Jobs, Provider, Provisioning, Repo, Tickets, Workers}
  alias Forge.Jobs.Scheduler
  alias Forge.Workers.{Updates, Worker}

  setup do
    Provider.Fake.watch()
    on_exit(fn -> Provider.Fake.allow() end)
    put_windows_release()

    owner = user_fixture()
    project = project_fixture()
    join!(project, owner)
    %{owner: owner, project: project}
  end

  defp demand(project, os, opts \\ []) do
    %{
      kind: Keyword.get(opts, :kind, :workflow),
      memory: 1_000,
      cores: 1,
      project_id: project.id,
      os: os,
      harness: Keyword.get(opts, :harness)
    }
  end

  # A Windows machine serving `project`, connected as this test process.
  defp windows_pc(owner, project, opts \\ []) do
    worker = windows_machine_fixture(owner, opts)
    :ok = Workers.connected(worker.id)
    serve!(worker, project)
    Workers.get!(worker.id)
  end

  # A Linux machine serving `project`, connected as this test process.
  defp linux(project) do
    worker = FakeWorker.connect(project: project)
    Workers.get!(worker.id)
  end

  describe "placement" do
    test "a windows job reaches a Windows machine and never a Linux one", %{
      owner: owner,
      project: project
    } do
      linux = linux(project)
      assert Workers.assignable(demand(project, :windows)) == nil

      windows = windows_pc(owner, project)
      assert %{id: id} = Workers.assignable(demand(project, :windows))
      assert id == windows.id
      refute id == linux.id
    end

    test "a linux job reaches a Linux machine and never a Windows one", %{
      owner: owner,
      project: project
    } do
      windows_pc(owner, project)
      assert Workers.assignable(demand(project, :linux)) == nil
      assert Workers.assignable(demand(project, nil)) == nil

      linux = linux(project)
      assert %{id: id} = Workers.assignable(demand(project, :linux))
      assert id == linux.id
    end

    test "a machine that never said what it runs is Linux", %{project: project} do
      {:ok, worker, _token} = Workers.create(%{provider: "fake", managed: false})
      {:ok, worker} = Workers.ready(worker, %{"memory_budget" => 8_000, "cores" => 4})
      :ok = Workers.connected(worker.id)
      serve!(worker, project)

      assert Workers.get!(worker.id).os == :linux
      assert Workers.assignable(demand(project, :linux)).id == worker.id
      assert Workers.assignable(demand(project, :windows)) == nil
    end

    test "a Windows machine whose tools fail takes nothing, and is a queue, not a wall", %{
      owner: owner,
      project: project
    } do
      windows = windows_pc(owner, project, prerequisites: windows_tools_lfs_old())

      refute Workers.prerequisites_ok?(windows)
      assert Workers.assignable(demand(project, :windows)) == nil
      assert {:error, :at_capacity} = Workers.provide(demand(project, :windows))
    end

    test "its tools mended, it takes the job", %{owner: owner, project: project} do
      windows = windows_pc(owner, project, prerequisites: windows_tools_lfs_old())
      assert Workers.assignable(demand(project, :windows)) == nil

      {:ok, _} = Workers.ready(windows, %{"prerequisites" => windows_tools()})

      assert Workers.prerequisites_ok?(Workers.get!(windows.id))
      assert Workers.assignable(demand(project, :windows)).id == windows.id
    end

    test "a Linux machine's tools are not read, whatever its row holds", %{project: project} do
      linux = linux(project)
      {:ok, linux} = Workers.update(linux, %{prerequisites: windows_tools_lfs_old()})

      assert Workers.prerequisites_ok?(linux)
      assert Workers.assignable(demand(project, :linux)).id == linux.id
    end

    test "a booting machine of the platform's is never one for a windows job", %{
      owner: owner,
      project: project
    } do
      {:ok, template} =
        Provisioning.create_template(owner, %{
          name: "t-#{System.unique_integer([:positive])}",
          provider: "fake",
          memory: 8_000,
          cores: 4,
          max_workers: 2
        })

      {:ok, _} = Provisioning.assign(owner, template.id, project.id)

      {:ok, creating, _token} =
        Workers.create(
          Map.merge(Provisioning.Template.worker_attrs(template), %{
            provider: "fake",
            managed: true
          })
        )

      assert creating.status == :creating
      assert {:creating, %{id: id}} = Workers.provide(demand(project, :linux, kind: :workflow))
      assert id == creating.id

      # And it is not a machine a Windows job waits for: it is none that could take it.
      assert {:error, {:no_windows, :none}} = Workers.provide(demand(project, :windows))
    end
  end

  describe "no template makes a machine for Windows" do
    setup %{owner: owner, project: project} do
      {:ok, template} =
        Provisioning.create_template(owner, %{
          name: "t-#{System.unique_integer([:positive])}",
          provider: "fake",
          memory: 64_000_000_000,
          cores: 32,
          max_workers: 4
        })

      {:ok, _} = Provisioning.assign(owner, template.id, project.id)
      %{template: template}
    end

    test "a windows job with no Windows machine is refused, and nothing is made", %{
      project: project,
      template: template
    } do
      before = length(Workers.list())

      assert {:error, {:no_windows, :none}} = Workers.provide(demand(project, :windows))
      assert {:error, {:no_windows, :none}} = Workers.create_machine(demand(project, :windows))
      assert length(Workers.list()) == before
      assert Provisioning.for_demand(project.id, demand(project, :windows)) == nil
      refute Provisioning.could_ever_hold?(project.id, demand(project, :windows))

      # The same template does make a machine for the same job on Linux.
      assert Provisioning.for_demand(project.id, demand(project, :linux)).id == template.id
    end

    test "a Windows machine that exists but is busy is a queue", %{
      owner: owner,
      project: project
    } do
      windows_pc(owner, project)
      assert {:error, :at_capacity} = Workers.create_machine(demand(project, :windows))
    end

    test "Codex on Windows is its own refusal", %{owner: owner, project: project} do
      worker = windows_pc(owner, project)

      assert {:error, {:no_windows, :codex}} =
               Workers.provide(demand(project, :windows, harness: "codex"))

      assert Workers.assignable(demand(project, :windows, harness: "claude_code")).id ==
               worker.id
    end

    test "a Windows machine that takes other kinds of job is its own refusal, naming that", %{
      owner: owner,
      project: project
    } do
      worker = windows_pc(owner, project)
      {:ok, _} = Workers.update(worker, %{accepts: ["chat"]})

      assert {:error, {:no_windows, :kind}} = Workers.provide(demand(project, :windows))

      assert Scheduler.reason_text({:no_windows, :kind}) =~ "what they accept on Machines"
    end

    test "a Windows machine on an older worker is its own refusal, naming that", %{
      owner: owner,
      project: project
    } do
      windows_pc(owner, project)
      older = project |> demand(:windows) |> Map.put(:protocol, 999)

      assert {:error, {:no_windows, :protocol}} = Workers.provide(older)
      assert Scheduler.reason_text({:no_windows, :protocol}) =~ "update it by hand"
    end

    # The order is the one `windows_refusal/1` says tells its owner the most: Codex, then the kind,
    # then the worker's version, then the size. A machine that fails two says the first.
    test "a machine that fails more than one condition says the first of them", %{
      owner: owner,
      project: project
    } do
      worker = windows_pc(owner, project, memory: 500, cores: 1)
      {:ok, _} = Workers.update(worker, %{accepts: ["chat"]})

      everything = project |> demand(:windows, harness: "codex") |> Map.put(:protocol, 999)

      assert {:error, {:no_windows, :codex}} = Workers.provide(everything)

      no_codex = Map.put(everything, :harness, "claude_code")
      assert {:error, {:no_windows, :kind}} = Workers.provide(no_codex)

      {:ok, _} = Workers.update(worker, %{accepts: []})
      assert {:error, {:no_windows, :protocol}} = Workers.provide(no_codex)
    end

    test "a Windows machine too small for it is its own refusal", %{
      owner: owner,
      project: project
    } do
      windows_pc(owner, project, memory: 500, cores: 1)

      assert {:error, {:no_windows, :too_small}} = Workers.provide(demand(project, :windows))
    end
  end

  describe "a machine's join" do
    test "records Windows, and Linux when it says so or nothing", %{owner: owner} do
      worker = machine_fixture(owner, %{managed: false})
      current = ForgeCore.WorkerProtocol.current()

      assert :ok = Workers.admit(worker.id, %{"protocol" => current, "os" => "windows"})
      assert Workers.get!(worker.id).os == :windows

      assert :ok = Workers.admit(worker.id, %{"protocol" => current, "os" => "linux"})
      assert Workers.get!(worker.id).os == :linux

      Workers.admit(worker.id, %{"protocol" => current, "os" => "windows"})
      assert :ok = Workers.admit(worker.id, %{"protocol" => current})
      assert Workers.get!(worker.id).os == :linux
    end

    test "a word nobody knows is refused, and the row keeps what it had", %{owner: owner} do
      worker = machine_fixture(owner, %{managed: false})
      current = ForgeCore.WorkerProtocol.current()

      assert {:error, {:os, "plan9"}} =
               Workers.admit(worker.id, %{"protocol" => current, "os" => "plan9"})

      assert {:error, {:os, 7}} = Workers.admit(worker.id, %{"protocol" => current, "os" => 7})
      assert Workers.get!(worker.id).os == :linux

      assert [%{message: message} | _] =
               worker.id
               |> Forge.Workers.Log.for_worker()
               |> Enum.filter(&(&1.type == "join.refused"))

      assert message =~ "operating system"
    end
  end

  describe "ready's prerequisites" do
    test "are kept as text, whatever the machine sent", %{owner: owner} do
      worker = windows_machine_fixture(owner)

      {:ok, worker} =
        Workers.ready(worker, %{
          "prerequisites" => [
            %{
              "name" => "git lfs",
              "version" => "3.1.4",
              "minimum" => "3.4",
              "problem" => "old",
              "detail" => %{"not" => "text"},
              "extra" => "dropped"
            },
            %{"name" => "bash", "problem" => "exploded"}
          ]
        })

      assert [lfs, bash] = worker.prerequisites

      assert lfs == %{
               "name" => "git lfs",
               "version" => "3.1.4",
               "minimum" => "3.4",
               "problem" => "old",
               "detail" => nil
             }

      assert bash["problem"] == nil
    end

    test "a report of thousands of entries keeps the first sixteen", %{owner: owner} do
      worker = windows_machine_fixture(owner)
      entries = for n <- 1..40, do: %{"name" => "tool #{n}", "problem" => nil}

      {:ok, worker} = Workers.ready(worker, %{"prerequisites" => entries})

      assert length(worker.prerequisites) == 16
      assert List.last(worker.prerequisites)["name"] == "tool 16"
    end

    test "a report that is not a list of named entries leaves what the row had", %{owner: owner} do
      worker = windows_machine_fixture(owner, prerequisites: windows_tools_lfs_old())

      for report <- ["nope", [%{"version" => "1"}], [1]] do
        {:ok, worker} = Workers.ready(worker, %{"prerequisites" => report})
        assert Enum.any?(worker.prerequisites, &(&1["problem"] == "old"))
      end
    end

    test "a Linux ready carries none, and the row has an empty list", %{project: project} do
      assert linux(project).prerequisites == []
    end
  end

  describe "what a Windows job waits under" do
    test "busy, not connected, or waiting on tools, for one machine and for several", %{
      owner: owner,
      project: project
    } do
      one = windows_pc(owner, project)
      assert {1, :busy} = Workers.windows_wait(demand(project, :windows))

      Registry.unregister(Forge.Workers.Registry, one.id)
      assert {1, :not_connected} = Workers.windows_wait(demand(project, :windows))

      :ok = Workers.connected(one.id)
      {:ok, _} = Workers.ready(one, %{"prerequisites" => windows_tools_lfs_old()})
      assert {1, :tools} = Workers.windows_wait(demand(project, :windows))

      second = windows_pc(owner, project)
      assert {2, :busy} = Workers.windows_wait(demand(project, :windows))
      assert second.id != one.id
    end
  end

  describe "the scheduler" do
    setup %{project: project} do
      ticket = ticket_fixture(%{project: project, state: "checking"})

      command =
        job_fixture(%{
          ticket: ticket,
          kind: :command,
          state: "checking",
          os: :windows,
          spec: %{"command" => %{"name" => "build"}}
        })

      start_server!(Scheduler)
      %{ticket: ticket, command: command}
    end

    test "sticks the ticket, naming the fix, when no Windows machine serves the project", %{
      ticket: ticket,
      command: command
    } do
      assert Scheduler.tick() == 0

      stuck = Tickets.get!(ticket.id)
      assert stuck.status == :stuck

      assert Engine.why_stuck(stuck) ==
               "needs a Windows machine, and none serves this project: " <>
                 "a machine's owner can assign one on Machines"

      assert Jobs.get!(command.id).status == :pending

      # In the queue with the same words, which is where a person reads it.
      assert [%{kind: :stuck, detail: %{reason: reason}}] =
               Enum.filter(Forge.Queue.items(), &(&1.ticket && &1.ticket.id == ticket.id))

      assert reason =~ "needs a Windows machine, and none serves this project"
    end

    test "names the fix when the Windows machine serving the project is too small for it", %{
      owner: owner,
      project: project,
      ticket: ticket
    } do
      windows_pc(owner, project, memory: 500, cores: 1)

      assert Scheduler.tick() == 0

      assert Engine.why_stuck(Tickets.get!(ticket.id)) ==
               "needs a Windows machine big enough for it, and the one serving this project " <>
                 "offers less: its owner can change what it offers on Machines"
    end

    test "says the Windows machine is busy, and waits", %{
      owner: owner,
      project: project,
      ticket: ticket,
      command: command
    } do
      busy = windows_pc(owner, project)
      job_fixture(%{status: :running, worker_id: busy.id, memory_max: 16 * 1024 * 1024 * 1024})

      assert Scheduler.tick() == 0

      assert Tickets.get!(ticket.id).status == :active

      assert %{payload: %{"text" => text}} = Jobs.current_wait(Jobs.get!(command.id))

      assert text == "Waiting for a Windows machine: the one serving this project is busy."
    end

    # A job that has waited longer than the reservation threshold (ten minutes) holds the machines
    # that could take it; what it says must still be what is true of a Windows job, and not the
    # sentence about room and a queue that a PC switched off all night does not have.
    test "keeps saying why after the reservation threshold, and still holds the machine", %{
      owner: owner,
      project: project,
      command: command
    } do
      machine = windows_pc(owner, project)
      job_fixture(%{status: :running, worker_id: machine.id, memory_max: 16 * 1024 * 1024 * 1024})
      Registry.unregister(Forge.Workers.Registry, machine.id)

      {:ok, _} =
        command
        |> Ecto.Changeset.change(updated_at: DateTime.add(DateTime.utc_now(), -11 * 60, :second))
        |> Forge.Repo.update()

      Scheduler.tick()

      assert %{payload: %{"reason" => "windows_not_connected", "text" => text}} =
               Jobs.current_wait(Jobs.get!(command.id))

      assert text ==
               "Waiting for a Windows machine: the one serving this project is not connected."
    end

    test "says when the machine is not connected, and when its tools must be fixed", %{
      owner: owner,
      project: project,
      command: command
    } do
      machine = windows_pc(owner, project)
      job_fixture(%{status: :running, worker_id: machine.id, memory_max: 16 * 1024 * 1024 * 1024})
      Registry.unregister(Forge.Workers.Registry, machine.id)

      Scheduler.tick()

      assert %{
               payload: %{
                 "text" =>
                   "Waiting for a Windows machine: the one serving this project is not connected."
               }
             } = Jobs.current_wait(Jobs.get!(command.id))

      :ok = Workers.connected(machine.id)
      {:ok, _} = Workers.ready(machine, %{"prerequisites" => windows_tools_lfs_old()})

      Scheduler.tick()

      assert %{
               payload: %{
                 "text" =>
                   "Waiting for a Windows machine: the one serving this project takes no job " <>
                     "until its tools are fixed."
               }
             } = Jobs.current_wait(Jobs.get!(command.id))
    end
  end

  describe "a chat step that needs Windows" do
    # A chat has no ticket of its own to stick (or one whose other jobs place well): it stays
    # pending and says, in the words its ticket would have been stuck with, what it waits for.
    test "waits instead of sticking, and says why", %{project: project} do
      # Funded, or the chat waits for a credential first and says that.
      funded!(project)
      chat = chat_fixture(%{project: project})
      chat |> Ecto.Changeset.change(os: :windows) |> Repo.update!()
      start_server!(Scheduler)

      assert Scheduler.tick() == 0

      assert Jobs.get!(chat.id).status == :pending

      assert %{payload: %{"text" => text}} = Jobs.current_wait(Jobs.get!(chat.id))

      assert text ==
               "Waiting: needs a Windows machine, and none serves this project: " <>
                 "a machine's owner can assign one on Machines."
    end
  end

  describe "a Windows machine is never sent an update" do
    test "wanted and target are nil, and Update now has nothing to do", %{owner: owner} do
      put_release()
      worker = windows_machine_fixture(owner)
      {:ok, worker} = Workers.update(worker, %{build: "oldoldoldold"})
      :ok = Workers.connected(worker.id)

      assert Updates.wanted(worker) == nil
      assert Updates.target(%{worker | auto_update: true}) == nil
      refute Updates.update_now?(worker, true)
      assert {:error, :nothing_to_do} = Updates.update_now(owner, worker.id)
      refute_received {:update, _}
    end

    test "the switch is refused, and writes nothing", %{owner: owner} do
      worker = windows_machine_fixture(owner)

      assert {:error, :windows} = Updates.set_automatic(owner, worker.id, false)
      assert %Worker{auto_update: true} = Repo.get!(Worker, worker.id)
    end

    test "a Linux permanent machine is still sent one", %{owner: owner} do
      put_release()

      {:ok, worker, _token} =
        Workers.create(%{provider: "fake", managed: false, user_id: owner.id})

      {:ok, worker} =
        Workers.update(worker, %{
          protocol: ForgeCore.WorkerProtocol.current(),
          build: "oldoldoldold"
        })

      assert %{"build" => "abcdef123456"} = Updates.wanted(worker)
    end
  end
end
