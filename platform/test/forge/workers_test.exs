defmodule Forge.WorkersTest do
  @moduledoc """
  Worker rows, tokens, the memory gate and the lifecycle: created when a job needs one,
  destroyed when nothing has for long enough.
  """

  use Forge.DataCase, tier: :integration

  import Forge.ForgeFixtures

  alias Forge.{Provider, Provisioning, Workers}

  setup do
    Provider.Fake.watch()
    previous = ForgeTest.Config.get_env(:forge, Workers, [])

    # `refuse/1` is `persistent_term` and would otherwise outlive the test that set it, making
    # every later create in the run fail for a reason nobody could see from the failing test.
    on_exit(fn ->
      Provider.Fake.allow()
      ForgeTest.Config.put(:forge, Workers, previous)
    end)

    :ok
  end

  # **Every machine comes from a template now**, so a test that wants one assigns a template to
  # a project and asks on that project's behalf. There is no node fallback to lean on
  # (`docs/design/provisioning.md` § Whose account).
  defp assigned(user, project, attrs \\ %{}) do
    {:ok, template} =
      Provisioning.create_template(
        user,
        Enum.into(attrs, %{
          name: "t-#{System.unique_integer([:positive])}",
          provider: "fake",
          memory: 8_000,
          cores: 4,
          max_workers: 1
        })
      )

    {:ok, _} = Provisioning.assign(user, template.id, project.id)
    template
  end

  # The repository under a directory of the test's own, removed when it ends. It was
  # `<tmp>/forge-w-N.git` with N from `unique_integer/1`, which restarts with every run: a later
  # run registering the same N found the repository an earlier one left behind.
  defp project_attrs do
    n = System.unique_integer([:positive])
    %{name: "proj-#{n}", repo_path: Path.join(Forge.GitFixtures.tmp_dir("w"), "p.git")}
  end

  # A project with a template on it, for a test whose subject is not templates at all.
  defp with_template(attrs \\ %{}) do
    user = Forge.AccountsFixtures.user_fixture()
    {:ok, project} = Forge.Projects.register(project_attrs(), user)
    template = assigned(user, project, attrs)
    %{user: user, project: project, template: template}
  end

  defp configure(opts) do
    current = ForgeTest.Config.get_env(:forge, Workers, [])
    ForgeTest.Config.put(:forge, Workers, Keyword.merge(current, opts))
  end

  defp configure_provider(opts) do
    current = ForgeTest.Config.get_env(:forge, Provider, [])
    on_exit(fn -> ForgeTest.Config.put(:forge, Provider, current) end)
    ForgeTest.Config.put(:forge, Provider, Keyword.merge(current, opts))
  end

  describe "tokens" do
    test "are returned once and only their hash is kept" do
      {:ok, worker, token} = Workers.create(%{provider: "fake"})

      refute worker.token_hash == token
      assert {:ok, %{id: id}} = Workers.authenticate(worker.id, token)
      assert id == worker.id
    end

    test "do not open another worker, a destroyed one, or nothing at all" do
      {:ok, worker, token} = Workers.create(%{provider: "fake"})
      {:ok, other, _other_token} = Workers.create(%{provider: "fake"})

      assert :error = Workers.authenticate(other.id, token)
      assert :error = Workers.authenticate(worker.id, "nope")
      assert :error = Workers.authenticate(Ecto.UUID.generate(), token)
      assert :error = Workers.authenticate("not-a-uuid", token)

      {:ok, worker} = Workers.status(worker, :destroyed)
      assert :error = Workers.authenticate(worker.id, token)
    end
  end

  describe "the gate" do
    test "offers a worker only while its slice fits" do
      configure(slice_bytes: 1_000)
      worker = live_worker(%{"memory_budget" => 2_500, "cores" => 8})

      assert %{id: id} = Workers.assignable(demand(memory: 1_000))
      assert id == worker.id
      assert Workers.remaining(Workers.get!(worker.id)) == 2_500
      refute Workers.assignable(demand(memory: 3_000))
    end

    test "ignores a worker nothing can reach" do
      configure(slice_bytes: 1_000)
      {:ok, worker, _token} = Workers.create(%{provider: "fake"})
      {:ok, worker} = Workers.ready(worker, %{"memory_budget" => 8_000, "cores" => 8})
      serve!(worker, gate_project())

      refute Workers.assignable(demand(memory: 1_000))
      :ok = Workers.connected(worker.id)
      assert Workers.assignable(demand(memory: 1_000))
    end

    # The dimension commit 23b6609 exists for. A machine with room in bytes and none in cores
    # would take the job under a memory-only gate, and two four-core commands would both land
    # on four cores.
    test "cores are counted, and a worker out of them is not offered" do
      worker = live_worker(%{"memory_budget" => 8_000_000_000, "cores" => 4})

      assert Workers.assignable(demand(cores: 4))
      refute Workers.assignable(demand(cores: 5))

      running(worker, memory_max: 1_000, cores: 3)

      assert Workers.remaining_cores(Workers.get!(worker.id)) == 1
      assert Workers.assignable(demand(cores: 1))
      refute Workers.assignable(demand(cores: 2))
    end

    # The whole point of `accepts`, and the assertion the design exists for: room is irrelevant
    # when the kind is refused. The real case is a build machine taking only `:command`, which
    # cannot be written until commands are a kind — so it is written here with the kinds that
    # exist, against a machine with sixty-four gigabytes and thirty-two cores going spare.
    test "a worker that does not take this kind is refused however much room it has" do
      live_worker(%{"memory_budget" => 64_000_000_000, "cores" => 32, "accepts" => ["chat"]})

      refute Workers.assignable(demand(kind: :workflow))
      assert Workers.assignable(demand(kind: :chat))
    end

    # A row from before the column, or a release older than the field. Refusing these would idle
    # the fleet on an upgrade — the trap `worker-channel.md` § Open records for the harness.
    test "a worker that has said nothing about kinds takes anything" do
      live_worker(%{"memory_budget" => 8_000_000_000, "cores" => 8})

      assert Workers.assignable(demand(kind: :workflow))
      assert Workers.assignable(demand(kind: :chat))
    end

    # The same trap, and the one that would have bitten hardest: nothing reported cores before
    # this shipped, so reading a nil as zero would have idled every machine in existence. Nil is
    # unknown, not zero.
    test "a worker that has said nothing about cores is not gated on them" do
      live_worker(%{"memory_budget" => 8_000})

      assert Workers.assignable(demand(memory: 1_000, cores: 1))
      assert Workers.assignable(demand(memory: 1_000, cores: 64))
      # Memory still binds: unknown cores is not unknown everything.
      refute Workers.assignable(demand(memory: 9_000, cores: 1))
    end

    # And the asymmetry, stated so nobody "fixes" it into symmetry: a worker with no budget has
    # not reported `ready` at all, and giving it work is the overcommit the tier exists to stop.
    test "a worker that has said nothing about memory gets nothing" do
      {:ok, worker, _token} = Workers.create(%{provider: "fake"})
      {:ok, _worker} = Workers.status(worker, :ready)
      :ok = Workers.connected(worker.id)

      refute Workers.assignable(demand(memory: 1))
    end

    # A kind this platform has never heard of is dropped rather than making the whole list
    # unusable; a list with nothing left in it is "said nothing I understood", not "takes
    # nothing", or a newer worker would strand itself by naming only future kinds.
    test "an unknown kind is dropped from what a worker claims" do
      worker =
        live_worker(%{"memory_budget" => 8_000, "cores" => 2, "accepts" => ["chat", "ray"]})

      assert Workers.get!(worker.id).accepts == [:chat]
      assert Workers.assignable(demand(kind: :chat, memory: 1_000))
      refute Workers.assignable(demand(kind: :workflow, memory: 1_000))

      other =
        live_worker(%{"memory_budget" => 8_000, "cores" => 2, "accepts" => ["ray", "of light"]})

      assert Workers.get!(other.id).accepts == nil
    end

    test "what is promised is summed from the jobs, not counted" do
      configure(slice_bytes: 1_000)
      worker = live_worker(%{"memory_budget" => 10_000, "cores" => 16})

      running(worker, memory_max: 6_000, cores: 1)

      # Counted against the slice this would be 9_000 left, which is the bug the sum replaces.
      assert Workers.remaining(Workers.get!(worker.id)) == 4_000
      assert Workers.assignable(demand(memory: 4_000))
      refute Workers.assignable(demand(memory: 4_001))
    end

    # Affinity, and it must never harden into a requirement: a resumed job whose worker is gone
    # has to land somewhere (`docs/design/provisioning.md` § Affinity on resume).
    test "the worker a job was last on is preferred, and never required" do
      first = live_worker(%{"memory_budget" => 8_000, "cores" => 4})
      second = live_worker(%{"memory_budget" => 8_000, "cores" => 4})

      # `inserted_at` is second-granular, so two rows made in one test tie and "oldest first"
      # picks between them arbitrarily. Aged by hand, because the assertion below is about the
      # preference beating the ordering and needs an ordering to beat.
      age(first)

      # Oldest-first would give the first one; the preference overrides that.
      assert %{id: id} = Workers.assignable(demand(memory: 1_000), second.id)
      assert id == second.id

      # A preference that cannot be met falls through rather than refusing.
      assert %{id: id} = Workers.assignable(demand(memory: 1_000), Ecto.UUID.generate())
      assert id == first.id
    end

    # The row governs (`docs/design/provisioning.md` § What a worker offers). Without this an
    # operator's edit to a permanent worker is undone by the next reconnect, and the field on
    # the page is a lie — which is the whole reason `reported` exists beside the columns.
    test "what the machine says fills a blank row and never overwrites a set one" do
      worker = live_worker(%{"memory_budget" => 8_000, "cores" => 8, "accepts" => ["chat"]})

      # Blank before, filled from the first report.
      assert %{memory_budget: 8_000, cores: 8, accepts: [:chat]} = Workers.get!(worker.id)

      # The operator corrects the row by hand.
      {:ok, _} =
        Workers.update(Workers.get!(worker.id), %{
          memory_budget: 5_000,
          cores: 2,
          accepts: [:workflow]
        })

      # The machine reconnects and says its original piece again.
      {:ok, _} =
        Workers.ready(Workers.get!(worker.id), %{
          "memory_budget" => 8_000,
          "cores" => 8,
          "accepts" => ["chat"]
        })

      reloaded = Workers.get!(worker.id)
      assert reloaded.memory_budget == 5_000
      assert reloaded.cores == 2
      assert reloaded.accepts == [:workflow]

      # And what it actually said is kept, so the disagreement can be shown.
      assert reloaded.reported == %{
               "memory_budget" => 8_000,
               "cores" => 8,
               "accepts" => ["chat"]
             }
    end

    test "a preferred worker that is full is passed over" do
      first = live_worker(%{"memory_budget" => 8_000, "cores" => 4})
      second = live_worker(%{"memory_budget" => 2_000, "cores" => 4})
      age(first)
      running(second, memory_max: 1_500, cores: 1)

      assert %{id: id} = Workers.assignable(demand(memory: 1_000), second.id)
      assert id == first.id
    end
  end

  describe "which projects a machine serves" do
    # The rule `docs/design/identity.md` § Workers exists for: a machine takes a project's jobs
    # only because its owner assigned it there, however much room it has.
    test "a machine not assigned to a project does not take its jobs" do
      live_worker(%{"memory_budget" => 64_000, "cores" => 32})
      {:ok, elsewhere} = register_owned!(project_attrs())

      assert Workers.assignable(demand(memory: 1))
      refute Workers.assignable(demand(memory: 1, project_id: elsewhere.id))
      refute Workers.assignable(demand(memory: 1, project_id: nil))
    end

    # Read at placement, not copied at creation: taking the template out of the project is the
    # owner withdrawing consent, and it has to reach the machines already running.
    test "a machine made from a template serves its template's projects, until unassigned" do
      %{user: user, project: project, template: template} = with_template()

      {:ok, worker, _token} = Workers.create(Provisioning.Template.worker_attrs(template))
      {:ok, _worker} = Workers.ready(worker, %{"memory_budget" => 8_000, "cores" => 4})
      :ok = Workers.connected(worker.id)

      assert %{id: id, user_id: owner} = Workers.assignable(demand(project_id: project.id))
      assert id == worker.id
      assert owner == user.id

      :ok = Provisioning.unassign(user, template.id, project.id)
      refute Workers.assignable(demand(project_id: project.id))
    end

    # A full machine that serves somebody else's project is not somewhere this job can wait,
    # and answering `:at_capacity` would leave its ticket waiting for ever instead of sticking.
    test "a machine serving another project is not a queue for this one" do
      live_worker(%{"memory_budget" => 8_000, "cores" => 4})
      {:ok, elsewhere} = register_owned!(project_attrs())

      assert {:error, :at_capacity} = Workers.create_machine(demand(memory: 8_000))

      assert {:error, {:no_template, :none_assigned}} =
               Workers.create_machine(demand(memory: 8_000, project_id: elsewhere.id))
    end
  end

  describe "which harness a machine runs" do
    @per_job %{"driver" => "claude_code", "credential" => "per_job"}

    # A job carries its credential now, and a release older than that would run it on whatever
    # its own environment held — recorded against a credential it did not spend. So the gate asks
    # (`docs/design/credentials.md` § What a worker offers now).
    test "a machine that does not take a job's credential is given no agent job" do
      live_worker(%{"memory_budget" => 8_000, "cores" => 4})

      refute Workers.assignable(demand(memory: 1) |> Map.put(:harness, "claude_code"))
    end

    test "one that says it does is, and one running another harness is not" do
      live_worker(%{"memory_budget" => 8_000, "cores" => 4, "harness" => @per_job})

      assert Workers.assignable(demand(memory: 1) |> Map.put(:harness, "claude_code"))
      refute Workers.assignable(demand(memory: 1) |> Map.put(:harness, "another"))
    end

    # The old half of the trap in the other direction: a release that reported a harness but not
    # `per_job` is exactly the one that would ignore the assignment's credential.
    test "a harness reported without per_job credentials is not enough" do
      live_worker(%{
        "memory_budget" => 8_000,
        "cores" => 4,
        "harness" => %{"driver" => "claude_code", "login" => "ok"}
      })

      refute Workers.assignable(demand(memory: 1) |> Map.put(:harness, "claude_code"))
    end

    # A job that runs no harness — the kind `commands.md` will add — needs no credential and so
    # does not care which a machine takes.
    test "a demand naming no harness is placed without asking" do
      live_worker(%{"memory_budget" => 8_000, "cores" => 4})

      assert Workers.assignable(demand(memory: 1))
    end

    # And a machine that cannot run the job is no queue for it either, whatever its size.
    test "a machine that would never be given the job is not somewhere to wait for it" do
      old = live_worker(%{"memory_budget" => 8_000, "cores" => 4})
      running(old, memory_max: 8_000, cores: 4)

      assert {:error, {:no_template, :none_assigned}} =
               Workers.create_machine(demand(memory: 1) |> Map.put(:harness, "claude_code"))
    end
  end

  describe "assigning a machine to a project" do
    setup do
      owner = Forge.AccountsFixtures.user_fixture()
      {:ok, project} = Forge.Projects.register(project_attrs(), owner)

      {:ok, worker, _token} =
        Workers.create(%{provider: "fake", managed: false, user_id: owner.id})

      %{owner: owner, project: project, worker: worker}
    end

    test "the owner may, for a project they are in, and it is recorded", context do
      %{owner: owner, project: project, worker: worker} = context

      assert {:ok, _assignment} = Workers.assign(owner, worker.id, project.id)
      assert [%{id: id}] = Workers.projects(worker)
      assert id == project.id

      assert Forge.Repo.exists?(
               Ecto.Query.from(e in Forge.Events.Event,
                 where: e.type == "worker.assigned" and e.project_id == ^project.id
               )
             )

      assert :ok = Workers.unassign(owner, worker.id, project.id)
      assert Workers.projects(worker) == []
    end

    # The half of the rule a hidden form would otherwise be the only thing enforcing: an admin of
    # the project is not the owner of the machine.
    test "somebody else may not, even as an admin of the project", context do
      %{project: project, worker: worker} = context
      admin = member_fixture(project, :admin)

      assert Workers.assign(admin, worker.id, project.id) == {:error, :not_found}
      assert Workers.unassign(admin, worker.id, project.id) == {:error, :not_found}
      assert Workers.projects(worker) == []
    end

    test "the owner may not, for a project they are not in", context do
      %{owner: owner, worker: worker} = context
      {:ok, elsewhere} = register_owned!(project_attrs())

      assert Workers.assign(owner, worker.id, elsewhere.id) == {:error, :not_a_member}
      assert Workers.assign(owner, worker.id, "not-a-uuid") == {:error, :not_a_member}
      assert Workers.projects(worker) == []
    end

    # A machine the platform made reaches projects through its template; a second way would be a
    # machine still serving a project after its template was taken out of it.
    test "a machine the platform made is assigned through its template, not here", context do
      %{owner: owner, project: project} = context
      {:ok, made, _token} = Workers.create(%{provider: "fake", managed: true, user_id: owner.id})

      assert Workers.assign(owner, made.id, project.id) == {:error, :made_by_the_platform}
    end

    test "only the owner sees it, and only the owner sets what it offers", context do
      %{owner: owner, worker: worker} = context
      outsider = Forge.AccountsFixtures.user_fixture()

      assert [%{id: id}] = Workers.list(owner)
      assert id == worker.id
      assert Workers.list(outsider) == []

      assert Workers.set_offer(outsider, worker.id, %{memory_budget: 1, cores: 1}) ==
               {:error, :not_found}

      assert {:ok, %{memory_budget: 4_294_967_296, cores: 2}} =
               Workers.set_offer(owner, worker.id, %{memory_budget: 4_294_967_296, cores: 2})

      {:ok, made, _token} = Workers.create(%{provider: "fake", managed: true, user_id: owner.id})

      assert Workers.set_offer(owner, made.id, %{memory_budget: 1, cores: 1}) ==
               {:error, :made_by_the_platform}
    end
  end

  # The page, `mix forge.worker.new` and `Forge.Release.new_worker/2` are all `mint/2`
  # (`docs/design/identity.md` § Minting a permanent machine), so what it promises is asserted here,
  # and each caller's tests assert what that caller adds.
  describe "minting a permanent machine" do
    setup do
      owner = Forge.AccountsFixtures.user_fixture()
      {:ok, project} = Forge.Projects.register(project_attrs(), owner)
      %{owner: owner, project: project}
    end

    defp env(text) do
      Map.new(String.split(text, "\n"), fn line ->
        [name, value] = String.split(line, "=", parts: 2)
        {name, value}
      end)
    end

    test "is an unmanaged row of the owner's, and its environment is its identity", context do
      %{owner: owner} = context

      assert {:ok, worker, text} = Workers.mint(owner)
      env = env(text)

      refute worker.managed
      assert worker.user_id == owner.id
      assert env["FORGE_WORKER_ID"] == worker.id
      # The token printed is the one the socket will take, not merely one shaped like it.
      assert {:ok, %{id: id}} =
               Workers.authenticate(env["FORGE_WORKER_ID"], env["FORGE_WORKER_TOKEN"])

      assert id == worker.id
      assert Workers.projects(worker) == []
    end

    # What a driver injects into a machine it makes, and nothing else: no agent credential, whatever
    # the node is configured with, and no `FORGE_MANAGED`, which only a driver writes.
    test "is what a driver would have given the machine, and nothing more", context do
      %{owner: owner} = context
      jobs = ForgeTest.Config.get_env(:forge, Forge.Jobs, [])
      on_exit(fn -> ForgeTest.Config.put(:forge, Forge.Jobs, jobs) end)

      ForgeTest.Config.put(
        :forge,
        Forge.Jobs,
        Keyword.merge(jobs,
          platform_url: "http://platform.example:4000",
          harness_opts: [
            model: "claude-opus-5",
            effort: "high",
            credential: {:oauth, "sk-oauth-node"}
          ]
        )
      )

      assert {:ok, _worker, text} = Workers.mint(owner)
      env = env(text)

      assert Map.keys(env) |> Enum.sort() ==
               ~w(FORGE_CLAUDE_EFFORT FORGE_CLAUDE_MODEL FORGE_PLATFORM_URL FORGE_WORKER_ID
                  FORGE_WORKER_TOKEN)

      assert env["FORGE_PLATFORM_URL"] == "http://platform.example:4000"
      assert env["FORGE_CLAUDE_MODEL"] == "claude-opus-5"
      assert env["FORGE_CLAUDE_EFFORT"] == "high"
      refute text =~ "sk-oauth-node"
    end

    # Each dial is minted only where the node has an opinion. A variable set to nothing would read
    # on the machine as "the empty effort", which is not the harness's own default.
    test "a dial the node has no opinion about is not minted at all", context do
      %{owner: owner} = context
      jobs = ForgeTest.Config.get_env(:forge, Forge.Jobs, [])
      on_exit(fn -> ForgeTest.Config.put(:forge, Forge.Jobs, jobs) end)

      ForgeTest.Config.put(
        :forge,
        Forge.Jobs,
        Keyword.merge(jobs, harness_opts: [model: "claude-opus-5"])
      )

      assert {:ok, _worker, text} = Workers.mint(owner)
      env = env(text)

      assert env["FORGE_CLAUDE_MODEL"] == "claude-opus-5"
      refute Map.has_key?(env, "FORGE_CLAUDE_EFFORT")
    end

    # An empty string is not an opinion either: minting `FORGE_CLAUDE_EFFORT=` would make every
    # machine from this node pass `--effort ''` and fail every job on it.
    test "a dial the node names as nothing is not minted either", context do
      %{owner: owner} = context
      jobs = ForgeTest.Config.get_env(:forge, Forge.Jobs, [])
      on_exit(fn -> ForgeTest.Config.put(:forge, Forge.Jobs, jobs) end)

      ForgeTest.Config.put(
        :forge,
        Forge.Jobs,
        Keyword.merge(jobs, harness_opts: [model: "", effort: ""])
      )

      assert {:ok, _worker, text} = Workers.mint(owner)
      env = env(text)

      refute Map.has_key?(env, "FORGE_CLAUDE_MODEL")
      refute Map.has_key?(env, "FORGE_CLAUDE_EFFORT")
    end

    test "into a project its owner is in, it serves that project", context do
      %{owner: owner, project: project} = context

      assert {:ok, worker, _env} = Workers.mint(owner, project.id)
      assert [%{id: id}] = Workers.projects(worker)
      assert id == project.id
    end

    # Checked before the row exists: `assign/3` would refuse it too, but only after there was a
    # row with a token nobody was shown, for its owner to find and retire.
    test "into a project its owner is not in, it is refused and nothing is made", context do
      %{owner: owner} = context
      {:ok, elsewhere} = register_owned!(project_attrs())

      assert Workers.mint(owner, elsewhere.id) == {:error, :not_a_member}
      assert Workers.mint(owner, Ecto.UUID.generate()) == {:error, :not_a_member}
      assert Workers.mint(owner, "not-a-uuid") == {:error, :not_a_member}
      assert Forge.Repo.aggregate(Forge.Workers.Worker, :count) == 0
    end

    # The seed lines are the measurement harness's, and `mix forge.worker.new` adds them: a
    # machine reads neither, and the page would otherwise put a storage token in a browser.
    test "carries no seed, even into a project that has one", context do
      %{owner: owner, project: project} = context
      project = Forge.Repo.update!(Ecto.Changeset.change(project, seed_id: "seed-1"))

      assert {:ok, _worker, text} = Workers.mint(owner, project.id)
      refute text =~ "SEED"
    end

    # Read again, not trusted from the caller: a page holds the user it mounted with. A pending
    # account is refused too — a worker row would hold it against the one deletion it may have.
    test "is refused to an account that may not act, and nothing is made", context do
      %{owner: owner, project: project} = context
      admin = Forge.AccountsFixtures.node_admin_fixture()
      pending = Forge.AccountsFixtures.pending_user_fixture()

      assert Workers.mint(pending) == {:error, :not_approved}

      {:ok, _suspended} = Forge.Accounts.suspend_user(owner, admin)

      # `owner` is the struct from before the suspension, as a mounted page would hold it.
      assert Workers.mint(owner) == {:error, :suspended}
      assert Workers.mint(owner, project.id) == {:error, :suspended}
      assert Forge.Repo.aggregate(Forge.Workers.Worker, :count) == 0
    end
  end

  describe "leaving a project" do
    # Assignment is only allowed to a member; without this the rule held on the way in and not
    # afterwards, and a template kept making machines billed to someone who could no longer see
    # the project they were made for.
    test "takes the leaver's templates, machines and credentials out of it, and nobody else's" do
      admin = Forge.AccountsFixtures.user_fixture()
      {:ok, project} = Forge.Projects.register(project_attrs(), admin)
      leaver = member_fixture(project, :member)

      {:ok, theirs, _token} =
        Workers.create(%{provider: "fake", managed: false, user_id: leaver.id})

      {:ok, _} = Workers.assign(leaver, theirs.id, project.id)
      their_template = assigned(leaver, project)

      their_credential = credential_fixture(leaver)
      {:ok, _} = Forge.Credentials.assign(leaver, their_credential.id, project.id)

      {:ok, mine, _token} = Workers.create(%{provider: "fake", managed: false, user_id: admin.id})
      {:ok, _} = Workers.assign(admin, mine.id, project.id)
      my_template = assigned(admin, project)
      my_credential = credential_fixture(admin)
      {:ok, _} = Forge.Credentials.assign(admin, my_credential.id, project.id)

      assert :ok = Forge.Projects.remove_member(project, leaver, admin)

      assert Workers.projects(theirs) == []
      assert Provisioning.for_projects(their_template) == []
      assert Forge.Credentials.projects(their_credential) == []
      assert [_still] = Workers.projects(mine)
      assert [_still] = Provisioning.for_projects(my_template)
      assert [_still] = Forge.Credentials.projects(my_credential)
    end
  end

  describe "creating a machine from a template" do
    setup do
      user = Forge.AccountsFixtures.user_fixture()
      {:ok, project} = Forge.Projects.register(project_attrs(), user)
      %{user: user, project: project}
    end

    # **This asserted the opposite until the fallback was removed**, and the fallback is what
    # made the node it was written for unusable: a Hetzner template sat unassigned while every
    # pass quietly made a `local` machine that failed `:no_image`, swept it, and did it again.
    # A default that substitutes a different machine for the one you configured is a wrong
    # answer given confidently (`docs/design/provisioning.md` § Whose account).
    test "a project with none assigned makes nothing, and says which wall it hit", %{
      project: project
    } do
      assert {:error, {:no_template, :none_assigned}} =
               Workers.create_machine(demand(project_id: project.id))

      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:provider_create, _opts}
      assert Workers.list() == []
    end

    # A demand with no project cannot name a template either, and that path must not be the one
    # left that can still make a machine out of node configuration.
    test "a demand naming no project makes nothing" do
      assert {:error, {:no_template, :none_assigned}} =
               Workers.create_machine(demand(memory: 1, project_id: nil))

      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:provider_create, _opts}
    end

    # Disabled is invisible to the gate but not to the page, and it is its own answer: *fix
    # your template* rather than *nothing here is big enough*.
    test "a project whose every template is disabled says so", context do
      %{user: user, project: project} = context
      template = assigned(user, project, %{})

      for _ <- 1..Provisioning.failure_limit(),
          do: Provisioning.failed(template.id, "made a machine that never connected")

      assert {:error, {:no_template, :all_disabled}} =
               Workers.create_machine(demand(project_id: project.id))

      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:provider_create, _opts}
      # And it is still listed, or there would be no way to enable it again.
      assert [_listed] = Provisioning.for_project(project.id)
    end

    # Enabling is the way back, and only a person does it.
    test "an enabled template makes machines again", context do
      %{user: user, project: project} = context
      template = assigned(user, project, %{})

      for _ <- 1..Provisioning.failure_limit(), do: Provisioning.failed(template.id, "nope")

      assert {:error, {:no_template, :all_disabled}} =
               Workers.create_machine(demand(project_id: project.id))

      {:ok, _template} = Provisioning.enable(user, template.id)

      assert {:error, :creating} = Workers.create_machine(demand(project_id: project.id))
      assert_receive {:provider_create, _opts}
    end

    # **A machine that exists outranks every template answer**, and removing the node fallback
    # is what made this reachable: `create_default/0` used to answer `:at_capacity` here. A node
    # running the pure permanent model — machines provisioned by hand, no templates at all
    # (`worker-tier.md` § Managed and unmanaged) — would otherwise have every ticket stuck the
    # first time a job had to wait for a busy worker.
    test "a job that a busy machine could take once it is free waits rather than sticking" do
      user = Forge.AccountsFixtures.user_fixture()
      {:ok, project} = Forge.Projects.register(project_attrs(), user)

      {:ok, worker, _token} = Workers.create(%{provider: "fake"})
      {:ok, worker} = Workers.ready(worker, %{"memory_budget" => 8_000, "cores" => 4})
      serve!(worker, project)
      running(Workers.get!(worker.id), memory_max: 8_000, cores: 4)

      # No template at all, and the machine is full: still a queue, because it will not be.
      assert {:error, :at_capacity} = Workers.create_machine(demand(project_id: project.id))
      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:provider_create, _opts}
    end

    # But a machine too small to ever take it is not somewhere to wait.
    test "a job no existing machine could ever take is not made to wait for one" do
      user = Forge.AccountsFixtures.user_fixture()
      {:ok, project} = Forge.Projects.register(project_attrs(), user)

      {:ok, worker, _token} = Workers.create(%{provider: "fake"})
      {:ok, _worker} = Workers.ready(worker, %{"memory_budget" => 8_000, "cores" => 4})

      assert {:error, {:no_template, :none_assigned}} =
               Workers.create_machine(demand(project_id: project.id, memory: 99_000))
    end

    # **Both kinds of failure count, and they are not the same failure.** A create the driver
    # refuses never makes a machine; a machine that is made and never calls home costs money
    # every turn. The second is the one the counter exists for — in the loop it was written
    # for every create succeeded — so a counter watching only refusals would have watched it
    # run for ever.
    test "a refused create counts against the template", context do
      %{user: user, project: project} = context
      template = assigned(user, project, %{})
      Provider.Fake.refuse({:hetzner, "no Hetzner image configured"})
      on_exit(&Provider.Fake.allow/0)

      assert {:error, {:create_failed, _reason}} =
               Workers.create_machine(demand(project_id: project.id))

      assert reloaded(template).failures == 1
      assert reloaded(template).last_error == "no Hetzner image configured"
    end

    test "a machine that never connects counts against the template", context do
      %{user: user, project: project} = context
      configure(worker_timeout_ms: 60_000)
      template = assigned(user, project, %{})

      assert {:error, :creating} = Workers.create_machine(demand(project_id: project.id))
      assert_receive {:provider_create, %{worker_id: worker_id}}
      assert reloaded(template).failures == 0

      age_out(worker_id)
      assert Workers.sweep_unreachable() == 1
      assert reloaded(template).failures == 1
      assert reloaded(template).last_error =~ "never connected"
    end

    # A worker that connected and *later* went away is not the template's failure: the machine
    # worked and something else happened to it. `last_seen_at` is the only thing that separates
    # the two, and without it the count would rise on every ordinary idle destroy.
    test "a machine that worked and then went away does not count", context do
      %{user: user, project: project} = context
      configure(worker_timeout_ms: 60_000)
      template = assigned(user, project, %{})

      assert {:error, :creating} = Workers.create_machine(demand(project_id: project.id))
      assert_receive {:provider_create, %{worker_id: worker_id}}
      {:ok, _worker} = Workers.ready(Workers.get!(worker_id), %{"memory_budget" => 8_000})

      age_out_connected(worker_id)
      assert Workers.sweep_unreachable() == 1
      assert reloaded(template).failures == 0
    end

    test "a machine reaching ready clears what went before", context do
      %{user: user, project: project} = context
      template = assigned(user, project, %{})
      Provisioning.failed(template.id, "nope")

      assert {:error, :creating} = Workers.create_machine(demand(project_id: project.id))
      assert_receive {:provider_create, %{worker_id: worker_id}}
      {:ok, _worker} = Workers.ready(Workers.get!(worker_id), %{"memory_budget" => 8_000})

      assert reloaded(template).failures == 0
    end

    # Past the timeout, the way `sweep_unreachable/0` measures it: from `last_seen_at` when the
    # machine has spoken, and from `inserted_at` when it never has.
    defp age_out(worker_id) do
      long_ago = DateTime.add(DateTime.utc_now(:second), -120)

      Forge.Repo.update_all(
        Ecto.Query.from(w in Forge.Workers.Worker, where: w.id == ^worker_id),
        set: [inserted_at: long_ago, last_seen_at: nil]
      )
    end

    defp age_out_connected(worker_id) do
      long_ago = DateTime.add(DateTime.utc_now(:second), -120)

      Forge.Repo.update_all(
        Ecto.Query.from(w in Forge.Workers.Worker, where: w.id == ^worker_id),
        set: [inserted_at: long_ago, last_seen_at: long_ago]
      )
    end

    defp reloaded(template), do: Forge.Repo.get!(Provisioning.Template, template.id)

    # The copying that makes a template a recipe: the machine is given these values, and does
    # not read through to the row it came from.
    test "a machine is given the template's values, not a reference to them", context do
      %{user: user, project: project} = context
      template = assigned(user, project, %{memory: 9_000, cores: 7, accepts: [:workflow]})

      assert {:error, :creating} = Workers.create_machine(demand(project_id: project.id))
      assert_receive {:provider_create, %{worker_id: worker_id}}

      worker = Workers.get!(worker_id)
      assert worker.template_id == template.id
      assert worker.memory_budget == 9_000
      assert worker.cores == 7
      assert worker.accepts == [:workflow]

      # Editing the template afterwards reaches nothing that exists.
      {:ok, _} = Provisioning.update_template(user, template.id, %{memory: 1, cores: 1})
      assert Workers.get!(worker_id).memory_budget == 9_000
    end

    test "the ceiling is the template's own, not the node's", context do
      %{user: user, project: project} = context
      assigned(user, project, %{max_workers: 1})

      assert {:error, :creating} = Workers.create_machine(demand(project_id: project.id))
      assert_receive {:provider_create, _opts}

      assert {:error, :at_capacity} = Workers.create_machine(demand(project_id: project.id))
      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:provider_create, _opts}
    end

    # The distinction that keeps a job from queueing for ever: nothing assigned can *ever* hold
    # it, which is not the same as everything that could being busy.
    test "a job no template could ever hold is refused differently from a full one", context do
      %{user: user, project: project} = context
      assigned(user, project, %{memory: 4_000, cores: 4, max_workers: 1})

      assert {:error, {:no_template, :none_fit}} =
               Workers.create_machine(demand(project_id: project.id, memory: 99_000))

      assert {:error, :creating} = Workers.create_machine(demand(project_id: project.id))
      assert {:error, :at_capacity} = Workers.create_machine(demand(project_id: project.id))
    end

    # The image a template names has to reach the driver, or naming one is decorative — which
    # is what it was until `opts.image` existed and a node had one image for the whole fleet.
    test "the image the template names reaches the driver", context do
      %{user: user, project: project} = context
      assigned(user, project, %{image: "snapshot-42", size: "cpx32"})

      assert {:error, :creating} = Workers.create_machine(demand(project_id: project.id))
      assert_receive {:provider_create, %{image: "snapshot-42", size: "cpx32"}}
    end

    # Null is passed as null and nothing above the driver substitutes for it: what no image means
    # is the driver's to say — the local one boots its host's image, Hetzner refuses (below).
    test "a template naming none leaves it to the driver", context do
      %{user: user, project: project} = context
      assigned(user, project, %{})

      assert {:error, :creating} = Workers.create_machine(demand(project_id: project.id))
      assert_receive {:provider_create, %{image: nil}}
    end

    # **A Hetzner template saved before it had to name an image.** It is forced in here because
    # `Template.changeset/2` no longer lets one be made. It used to boot whatever
    # `Provider.config(:image)` held — the local driver's qcow2 path — and now it makes nothing,
    # sends nothing, and says why on the template, where the failure counter takes it out of
    # service like any other recipe that cannot work.
    test "a Hetzner template from before the rule makes nothing and says why", context do
      %{user: user, project: project} = context

      configure_provider(
        image: "/nix/store/worker-image/nixos.qcow2",
        request: fn _method, path, _token, _body -> flunk("sent #{path} to Hetzner") end
      )

      {:ok, credential} =
        Provisioning.create_credential(user, %{
          name: "hcloud",
          provider: "hetzner",
          secret: %{"token" => "t"}
        })

      template =
        assigned(user, project, %{
          provider: "hetzner",
          provider_credential_id: credential.id,
          size: "cpx32",
          image: "snapshot-42"
        })

      {1, _} =
        Forge.Repo.update_all(
          Ecto.Query.from(t in Provisioning.Template, where: t.id == ^template.id),
          set: [image: nil, resolved_image: nil]
        )

      assert {:error, {:create_failed, {:hetzner, "the template names no image"}}} =
               Workers.create_machine(demand(project_id: project.id))

      assert reloaded(template).failures == 1
      assert reloaded(template).last_error == "the template names no image"
    end

    test "the credential travels to the driver, decrypted", context do
      %{user: user, project: project} = context

      {:ok, credential} =
        Provisioning.create_credential(user, %{
          name: "acct",
          provider: "fake",
          secret: %{"token" => "hcloud-secret"}
        })

      assigned(user, project, %{provider_credential_id: credential.id, size: "large"})

      assert {:error, :creating} = Workers.create_machine(demand(project_id: project.id))

      assert_receive {:provider_create,
                      %{size: "large", credential: %{"token" => "hcloud-secret"}}}
    end

    # **A row saved before `Template.changeset/2` checked whose credential it held.** It cannot
    # be made through the changeset any more, so it is forced in here — and until the check was
    # repeated at creation, every machine made from it was billed to somebody else's account.
    test "a template holding another user's credential makes nothing and says why", context do
      %{user: user, project: project} = context
      template = assigned(user, project, %{})

      {:ok, theirs} =
        Provisioning.create_credential(Forge.AccountsFixtures.user_fixture(), %{
          name: "theirs",
          provider: "fake",
          secret: %{"token" => "their-money"}
        })

      force_credential(template, theirs)

      assert {:error, {:create_failed, {:credential, message}}} =
               Workers.create_machine(demand(project_id: project.id))

      assert message == "its provider credential belongs to another user"
      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:provider_create, _opts}
      # No row: nothing was made, so there is nothing to hold a slot or to sweep.
      assert Workers.list() == []
      assert reloaded(template).failures == 1
      assert reloaded(template).last_error == message
    end

    # With no row to hold a slot it is refused on every pass rather than once per sweep, which
    # is what takes it out of service in three passes — and the answer after that is the one a
    # disabled template gets, so the ticket sticks with a reason rather than waiting.
    test "and three passes of that take the template out of service", context do
      %{user: user, project: project} = context
      template = assigned(user, project, %{})

      {:ok, theirs} =
        Provisioning.create_credential(Forge.AccountsFixtures.user_fixture(), %{
          name: "theirs",
          provider: "fake",
          secret: %{"token" => "t"}
        })

      force_credential(template, theirs)

      for _ <- 1..Provisioning.failure_limit() do
        assert {:error, {:create_failed, _}} =
                 Workers.create_machine(demand(project_id: project.id))
      end

      assert Provisioning.disabled?(reloaded(template))

      assert {:error, {:no_template, :all_disabled}} =
               Workers.create_machine(demand(project_id: project.id))

      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:provider_create, _opts}
    end

    # The changeset's other half, asked again for the same reason: the owner's own credential
    # for another provider would be handed to a driver that cannot use it.
    test "a template holding a credential for another provider makes nothing", context do
      %{user: user, project: project} = context
      template = assigned(user, project, %{})

      {:ok, hetzner} =
        Provisioning.create_credential(user, %{
          name: "hcloud",
          provider: "hetzner",
          secret: %{"token" => "t"}
        })

      force_credential(template, hetzner)

      assert {:error, {:create_failed, {:credential, message}}} =
               Workers.create_machine(demand(project_id: project.id))

      assert message == "its provider credential is for hetzner, not fake"
      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:provider_create, _opts}
      assert reloaded(template).last_error == message
    end

    defp force_credential(template, credential) do
      {1, _} =
        Forge.Repo.update_all(
          Ecto.Query.from(t in Provisioning.Template, where: t.id == ^template.id),
          set: [provider_credential_id: credential.id]
        )
    end
  end

  describe "when the driver refuses to make a machine" do
    # The bug as found on a running node: no image configured, so `create` refuses before
    # sending anything, the error goes back to the scheduler, and the scheduler reads every
    # error alike as *not right now*. Nothing logged, nothing on a row, nothing on a page — the
    # node made and swept a row every few minutes for ever and looked idle doing it.
    test "the reason is kept on the row that never became a machine" do
      %{project: project} = with_template(%{max_workers: 1})
      Provider.Fake.refuse({:hetzner, "no Hetzner image configured"})

      assert {:error, {:create_failed, _reason}} =
               Workers.create_machine(demand(memory: 1, project_id: project.id))

      assert [worker] = Workers.list()
      assert worker.last_error == "no Hetzner image configured"
      assert worker.provider_id == nil
    end

    # A driver's own words, because "create failed" sends an operator nowhere.
    test "a status and a message from the provider are both kept" do
      %{project: project} = with_template(%{max_workers: 1})
      Provider.Fake.refuse({:hetzner, 400, "server type not available in this location"})

      assert {:error, {:create_failed, _reason}} =
               Workers.create_machine(demand(memory: 1, project_id: project.id))

      assert [worker] = Workers.list()
      assert worker.last_error == "400: server type not available in this location"
    end

    # The row keeps its place against `max_workers`, which is what rate-limits the retry to one
    # attempt per sweep rather than one per scheduling pass. Destroying it here would let a
    # broken template make a row every two seconds for ever.
    test "the row holds its place rather than being destroyed at once" do
      %{project: project} = with_template(%{max_workers: 1})
      Provider.Fake.refuse({:hetzner, "nope"})

      assert {:error, {:create_failed, _reason}} =
               Workers.create_machine(demand(memory: 1, project_id: project.id))

      assert [%{status: :creating}] = Workers.list()

      # And the ceiling holds: no second row while the first is still there.
      assert {:error, :at_capacity} =
               Workers.create_machine(demand(memory: 1, project_id: project.id))

      assert length(Workers.list()) == 1
    end
  end

  describe "which driver speaks for a machine" do
    # The row, not the configuration. A node reconfigured between a machine being made and
    # being destroyed would otherwise hand the id to a driver where it means nothing — or,
    # worse, means somebody else's machine.
    test "a machine is destroyed through the provider that made it" do
      {:ok, worker, _token} = Workers.create(%{provider: "fake"})
      {:ok, worker} = Workers.update(worker, %{provider_id: "fake-1"})

      configure_provider(default: "local")

      assert :ok = Workers.destroy(worker)
      assert_receive {:provider_destroy, "fake-1", _credential}
      assert Workers.get!(worker.id).status == :destroyed
    end

    # A row is marked destroyed even when its driver has gone away, or the row holds a
    # `max_workers` slot for ever and the queue never moves again — the deadlock
    # `worker-tier.md` § What the operator's machine settled records finding the hard way.
    # No driver to ask is not the same as a driver that refused: no number of retries produces
    # one, so retrying for ever is the deadlock rather than an escape from it.
    test "a machine whose provider this node no longer has is still recorded as gone" do
      {:ok, worker, _token} = Workers.create(%{provider: "departed"})
      {:ok, worker} = Workers.update(worker, %{provider_id: "srv-1"})

      assert :ok = Workers.destroy(worker)

      gone = Workers.get!(worker.id)
      assert gone.status == :destroyed
      # And it says why, because the machine may well still be running somewhere.
      assert gone.last_error =~ "departed"
    end

    # **The leak this was found as.** `destroy/1` discarded the driver's answer and marked the
    # row destroyed either way, so a refused destroy read as a success: the machine kept
    # running and billing, `live_count/0` stopped counting it, its `max_workers` slot came
    # free, and the scheduler made a replacement. Three machines leaked on the dev node before
    # anybody looked at the provider's console.
    test "a destroy the driver refuses does not mark the row destroyed" do
      Provider.Fake.refuse_destroy({:fake, "nope"})
      on_exit(&Provider.Fake.allow/0)

      {:ok, worker, _token} = Workers.create(%{provider: "fake"})
      {:ok, worker} = Workers.update(worker, %{provider_id: "fake-1"})

      assert {:error, {:fake, "nope"}} = Workers.destroy(worker)

      kept = Workers.get!(worker.id)
      assert kept.status != :destroyed
      assert kept.last_error =~ "nope"
      # Still counted, which is what stops a replacement being made for a machine that is
      # there: the row is what `max_workers` counts, and a destroyed one is not counted.
      assert Enum.any?(Workers.list(), &(&1.id == worker.id and &1.status != :destroyed))
    end

    # The next sweep tries again, and when the driver says yes the refusal is answered: the row
    # does not go on saying the driver would not.
    test "a destroy that succeeds after a refusal leaves no refusal on the row" do
      Provider.Fake.refuse_destroy({:fake, "nope"})
      on_exit(&Provider.Fake.allow/0)

      {:ok, worker, _token} = Workers.create(%{provider: "fake"})
      {:ok, worker} = Workers.update(worker, %{provider_id: "fake-1"})
      assert {:error, _} = Workers.destroy(worker)

      Provider.Fake.allow()
      assert :ok = Workers.destroy(Workers.get!(worker.id))

      assert %{status: :destroyed, last_error: nil} = Workers.get!(worker.id)
    end

    # The way out, and deliberately a person's: what it writes down is a claim about the world
    # that the platform could not check.
    test "a refused destroy can be forced, and says that it was" do
      Provider.Fake.refuse_destroy({:fake, "nope"})
      on_exit(&Provider.Fake.allow/0)

      {:ok, worker, _token} = Workers.create(%{provider: "fake"})
      {:ok, worker} = Workers.update(worker, %{provider_id: "fake-1"})

      assert :ok = Workers.destroy(worker, force: true)

      forced = Workers.get!(worker.id)
      assert forced.status == :destroyed
      assert forced.last_error =~ "nope"
    end

    # **What the leak was actually made of.** `create` was given the template's credential and
    # `destroy` was not, so on a node whose Hetzner account is a user's the delete was refused
    # before a request was sent. The machine is destroyed in the account that pays for it.
    test "the machine is destroyed with the credential it was made with" do
      {:ok, credential} =
        Provisioning.create_credential(Forge.AccountsFixtures.user_fixture(), %{
          name: "acct-#{System.unique_integer([:positive])}",
          provider: "fake",
          secret: %{"token" => "sekrit"}
        })

      {:ok, worker, _token} = Workers.create(%{provider: "fake"})

      {:ok, worker} =
        Workers.update(worker, %{provider_id: "fake-1", provider_credential_id: credential.id})

      assert :ok = Workers.destroy(worker)
      assert_receive {:provider_destroy, "fake-1", %{"token" => "sekrit"}}
    end
  end

  # `docs/design/provisioning.md` § Whose account: the provider's id reaches the row only when the
  # create answers, and a create cut off by a platform restart — or one that timed out after the
  # provider acted — left a machine billing under a row that said none had been made. Destroying
  # that row asked the provider for nothing.
  describe "a machine whose id never reached its row" do
    setup do
      on_exit(&Provider.Fake.allow/0)
      :ok
    end

    test "is found by the name its driver made it with, and destroyed with the row" do
      {:ok, worker, _token} = Workers.create(%{provider: "fake", unanswered_create: true})
      worker_id = worker.id
      Provider.Fake.holding_made(worker_id, "fake-lost")

      assert :ok = Workers.destroy(worker)

      assert_receive {:provider_find, ^worker_id, _credential}
      assert_receive {:provider_destroy, "fake-lost", _credential}

      gone = Workers.get!(worker_id)
      assert gone.status == :destroyed
      assert gone.provider_id == "fake-lost"
      assert Enum.any?(Workers.Log.for_worker(worker_id), &(&1.type == "machine.found"))
    end

    test "is not there to destroy when the driver holds nothing for the row" do
      {:ok, worker, _token} = Workers.create(%{provider: "fake", unanswered_create: true})

      assert :ok = Workers.destroy(worker)

      assert_receive {:provider_find, _worker_id, _credential}
      refute_received {:provider_destroy, _id, _credential}
      assert Workers.get!(worker.id).status == :destroyed
    end

    # Not "nothing found": destroying the row on a provider that would not answer is the leak.
    test "keeps its row when the provider will not say" do
      Provider.Fake.refuse_find({:fake, "down"})
      {:ok, worker, _token} = Workers.create(%{provider: "fake", unanswered_create: true})

      assert {:error, {:fake, "down"}} = Workers.destroy(worker)

      kept = Workers.get!(worker.id)
      assert kept.status != :destroyed
      assert kept.last_error =~ "down"
    end

    # A permanent machine was never the platform's, so there is nothing of the platform's to find.
    # A refused create made nothing, and asking about it — with the credential the refusal was
    # often about, deleted or unreadable — failed the same way and kept the row for ever.
    test "is not looked for when its create was answered" do
      Provider.Fake.refuse_find({:fake, "no credential to ask with"})
      {:ok, worker, _token} = Workers.create(%{provider: "fake"})

      assert :ok = Workers.destroy(worker)

      refute_received {:provider_find, _worker_id, _credential}
      assert Workers.get!(worker.id).status == :destroyed
    end

    # The mark is what tells the two apart: set before the driver is asked, cleared by its answer
    # whichever way it went, so only a create the platform was stopped in the middle of keeps it.
    test "a create is marked as asked until its driver answers, either way" do
      %{project: project} = with_template(%{max_workers: 2})
      test = self()

      Provider.Fake.during_create(fn opts ->
        send(test, {:asked, opts.worker_id, Workers.get!(opts.worker_id).unanswered_create})
      end)

      # A machine on its way is `{:error, :creating}`: nothing to place on yet.
      assert {:error, :creating} =
               Workers.create_machine(demand(memory: 1, project_id: project.id))

      assert_received {:asked, made, true}
      refute Workers.get!(made).unanswered_create

      Provider.Fake.refuse({:fake, "no image"})

      assert {:error, {:create_failed, _}} =
               Workers.create_machine(demand(memory: 1, project_id: project.id))

      refused = Enum.find(Workers.list(), &(&1.id != made and &1.status == :creating))
      refute refused.unanswered_create
    end

    # The account that made the machine is the one asked about it, as it is for the destroy.
    test "is looked for with the credential it was made with" do
      {:ok, credential} =
        Provisioning.create_credential(Forge.AccountsFixtures.user_fixture(), %{
          name: "acct-#{System.unique_integer([:positive])}",
          provider: "fake",
          secret: %{"token" => "sekrit"}
        })

      {:ok, worker, _token} =
        Workers.create(%{
          provider: "fake",
          unanswered_create: true,
          provider_credential_id: credential.id
        })

      worker_id = worker.id
      Provider.Fake.holding_made(worker_id, "fake-lost")

      assert :ok = Workers.destroy(worker)
      assert_receive {:provider_find, ^worker_id, %{"token" => "sekrit"}}
      assert_receive {:provider_destroy, "fake-lost", %{"token" => "sekrit"}}
    end

    # There is no id to name, so the line says which machine the operator should go and look for.
    test "a lost row retired by force names the machine it may have made" do
      Provider.Fake.refuse_find({:fake, "down"})
      {:ok, worker, _token} = Workers.create(%{provider: "fake", unanswered_create: true})

      assert :ok = Workers.destroy(worker, force: true)

      assert Enum.any?(
               Workers.Log.for_worker(worker.id),
               &(&1.message =~ "would not destroy the machine it may have made for this row:")
             )
    end

    test "is never looked for on a permanent machine" do
      {:ok, worker, _token} = Workers.create(%{provider: "fake", managed: false})
      Provider.Fake.holding_made(worker.id, "fake-theirs")

      assert :ok = Workers.destroy(worker)

      refute_received {:provider_find, _worker_id, _credential}
      refute_received {:provider_destroy, _id, _credential}
    end
  end

  describe "providing a worker" do
    test "creates a machine when there is none, and the job waits for it" do
      # Room for more than one, so that only waiting for the first stops a second.
      %{project: project} = with_template(%{max_workers: 4})

      assert {:creating, %{id: worker_id}} =
               Workers.provide(demand(memory: 1_000, project_id: project.id))

      assert_receive {:provider_create, %{worker_id: ^worker_id, token: token}}
      assert is_binary(token)

      worker = Workers.get!(worker_id)
      assert worker.status == :creating
      assert worker.provider_id == "fake-" <> worker_id

      # Still creating: nothing is offered, the job waits for that one, and no second is made.
      assert {:creating, %{id: ^worker_id}} =
               Workers.provide(demand(memory: 1_000, project_id: project.id))

      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:provider_create, _opts}
    end

    # What the jobs earlier in the pass were pointed at is room a later one cannot count on,
    # so two that fit one booting machine make one, and one that does not fit makes another.
    test "a booting machine holds what fits after the pass's claims, and no more" do
      %{project: project} = with_template(%{max_workers: 4, memory: 8_000, cores: 4})
      want = demand(memory: 3_000, cores: 1, project_id: project.id)

      assert {:creating, %{id: first}} = Workers.provide(want)
      assert_receive {:provider_create, %{worker_id: ^first}}

      assert {:creating, %{id: ^first}} = Workers.provide(want, nil, %{first => {3_000, 1}})
      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:provider_create, _opts}

      # 8_000 less 6_000 claimed leaves too little memory for a third.
      assert {:creating, %{id: second}} = Workers.provide(want, nil, %{first => {6_000, 2}})
      assert second != first
      assert_receive {:provider_create, %{worker_id: ^second}}

      # And cores are claimed as well as memory.
      assert {:creating, %{id: ^second}} = Workers.provide(want, nil, %{first => {0, 4}})
    end

    # A booting machine that will not take the kind is not waited for, any more than a running
    # one would be offered it.
    test "a booting machine that will not take the kind is not waited for" do
      %{user: user, project: project} = with_template(%{max_workers: 4, accepts: [:workflow]})
      assert {:creating, %{id: builds}} = Workers.provide(demand(project_id: project.id))

      talks = assigned(user, project, %{accepts: [:chat]})

      assert {:creating, %{id: made, template_id: from}} =
               Workers.provide(demand(kind: :chat, project_id: project.id))

      assert made != builds
      assert from == talks.id
    end

    # A row the driver refused holds a slot against `max_workers` until it is swept, but no
    # machine is coming to it, so a job must not wait for it.
    test "a machine the driver refused is not waited for" do
      %{project: project} = with_template(%{max_workers: 4})
      want = demand(memory: 1_000, project_id: project.id)
      Provider.Fake.refuse("no image")

      assert {:error, {:create_failed, _}} = Workers.provide(want)
      assert [%{id: refused, last_error: "no image"}] = Workers.list()

      Provider.Fake.allow()
      assert {:creating, %{id: made}} = Workers.provide(want)
      assert made != refused
      assert_receive {:provider_create, %{worker_id: ^made}}
    end

    # A permanent row is `creating` until a machine first joins with it, and nothing says one is
    # coming: waiting for it would stop the project's templates making anything while it stood.
    test "a permanent machine that has never joined is not waited for" do
      %{user: user, project: project} = with_template(%{max_workers: 4})
      {:ok, minted, _env} = Workers.mint(user, project.id)
      {:ok, _} = Workers.set_offer(user, minted.id, %{memory_budget: 64 * 1024 ** 3, cores: 64})

      assert {:creating, %{id: made}} =
               Workers.provide(demand(memory: 1_000, project_id: project.id))

      assert made != minted.id
      assert_receive {:provider_create, %{worker_id: ^made}}
    end

    # A booting machine is not waited for by a project its template does not serve.
    test "another project's booting machine is not waited for" do
      %{user: user, project: mine, template: template} = with_template(%{max_workers: 4})
      {:ok, other} = Forge.Projects.register(project_attrs(), user)
      assert {:creating, _} = Workers.provide(demand(memory: 1_000, project_id: mine.id))

      assigned(user, other)

      assert {:creating, %{template_id: made_from}} =
               Workers.provide(demand(memory: 1_000, project_id: other.id))

      assert made_from != template.id
    end

    # A machine made from a template runs on its owner's provider credential, so it serves the
    # projects that template is assigned to and nobody else's
    # (`docs/design/provisioning.md` § Whose account).
    test "a managed machine is offered only to projects its template is assigned to" do
      %{user: user, project: mine, template: template} = with_template()
      {:ok, other} = Forge.Projects.register(project_attrs(), user)
      worker = managed_worker(template)

      assert %{id: id} = Workers.assignable(demand(memory: 1_000, project_id: mine.id))
      assert id == worker.id
      refute Workers.assignable(demand(memory: 1_000, project_id: other.id))

      # Read through the assignment as it stands, so unassigning takes effect on a live machine.
      :ok = Provisioning.unassign(user, template.id, mine.id)
      refute Workers.assignable(demand(memory: 1_000, project_id: mine.id))
    end

    # A busy machine this project may use will be free again, so the job waits for it — even
    # once the template it came from is disabled and could make no other.
    test "a busy machine from the project's own template is a queue, even disabled" do
      %{project: project, template: template} = with_template()
      worker = managed_worker(template)
      running(Workers.get!(worker.id), memory_max: 8_000, cores: 4)
      {:ok, _} = template |> Ecto.Changeset.change(failures: 1_000) |> Forge.Repo.update()

      assert {:error, :at_capacity} =
               Workers.provide(demand(memory: 1_000, project_id: project.id))
    end

    # Waiting on a machine this project may never use is a queue that never moves, so another
    # project's busy machine must not turn "nothing assigned" into "at capacity".
    test "another project's machine is not a reason to wait" do
      %{user: user, template: template} = with_template()
      {:ok, other} = Forge.Projects.register(project_attrs(), user)
      managed_worker(template)

      assert {:error, {:no_template, :none_assigned}} =
               Workers.provide(demand(memory: 1_000, project_id: other.id))
    end

    test "offers the one it has rather than making another" do
      configure(slice_bytes: 1_000)
      {:ok, worker, _token} = Workers.create(%{provider: "fake"})
      {:ok, worker} = Workers.ready(worker, %{"memory_budget" => 8_000, "cores" => 4})
      :ok = Workers.connected(worker.id)
      serve!(worker, gate_project())

      assert {:ok, %{id: id}} = Workers.provide(demand(memory: 1_000))
      assert id == worker.id
      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:provider_create, _opts}
    end
  end

  describe "idle destroy" do
    # Only a job ending used to make a machine idle, and only an idle machine is swept — so one
    # that came up and was never given anything sat `:ready` and billed for ever. Placing jobs by
    # project made that common: a machine whose template is unassigned before it boots is given
    # nothing, ever.
    test "a machine that comes up with nothing to do is idle from that moment" do
      %{template: template} = with_template()
      {:ok, worker, _token} = Workers.create(%{provider: "fake", template_id: template.id})

      {:ok, worker} = Workers.ready(worker, %{"memory_budget" => 8_000, "cores" => 4})

      assert worker.status == :idle
      assert worker.idle_since
    end

    test "a machine with a job running is ready, not idle" do
      worker = live_worker(%{"memory_budget" => 8_000, "cores" => 4})
      running(worker, memory_max: 1_000, cores: 1)

      {:ok, worker} = Workers.ready(Workers.get!(worker.id), %{"memory_budget" => 8_000})

      assert worker.status == :ready
      assert worker.idle_since == nil
    end

    # Otherwise reconnecting would be a way for an idle machine to live for ever.
    test "reconnecting does not restart an idle machine's clock" do
      worker = live_worker(%{"memory_budget" => 8_000, "cores" => 4})
      long_ago = DateTime.add(DateTime.utc_now(:second), -3600)
      {:ok, worker} = Workers.update(worker, %{status: :idle, idle_since: long_ago})

      {:ok, worker} = Workers.ready(worker, %{"memory_budget" => 8_000})

      assert worker.status == :idle
      assert worker.idle_since == long_ago
    end

    # The sweep used to run only when nothing at all was pending, so one job nobody could place
    # kept every idle machine on the node alive — and a conversation in a project with no
    # template is exactly such a job, for as long as it exists.
    test "a job nobody can place does not keep another project's idle machine alive" do
      configure(idle_period_ms: 60_000)
      %{user: user, template: template} = with_template()
      worker = managed_worker(template)

      {:ok, _} =
        Workers.update(Workers.get!(worker.id), %{
          provider_id: "fake-idle",
          status: :idle,
          idle_since: DateTime.add(DateTime.utc_now(:second), -3600)
        })

      {:ok, stranded} = Forge.Projects.register(project_attrs(), user)
      chat = chat_fixture(%{project: stranded})
      start_server!(Forge.Jobs.Scheduler)

      assert Forge.Jobs.Scheduler.tick() == 0

      assert Forge.Jobs.get!(chat.id).status == :pending
      assert Workers.get!(worker.id).status == :destroyed
    end

    # The scheduler marks a machine busy from the row it read at the start of the pass. A job that
    # ended in between made the row idle; a struct that still said busy wrote nothing, and the
    # sweep then destroyed the machine under the job it had just been given.
    test "busy is written from a stale read, and a machine with a job running is never swept" do
      configure(idle_period_ms: 60_000)
      %{template: template} = with_template()
      worker = managed_worker(template)
      {:ok, stale} = Workers.update(Workers.get!(worker.id), %{status: :busy})

      long_ago = DateTime.add(DateTime.utc_now(:second), -3600)
      {:ok, _} = Workers.update(Workers.get!(worker.id), %{status: :idle, idle_since: long_ago})

      assert {:ok, _} = Workers.busy(stale)
      assert %{status: :busy, idle_since: nil} = Workers.get!(worker.id)

      # And the sweep does not take a status's word for it: a row that says idle under a running
      # job, however it came to, keeps its machine.
      {:ok, _} = Workers.update(Workers.get!(worker.id), %{status: :idle, idle_since: long_ago})
      job = running(Workers.get!(worker.id), memory_max: 1_000, cores: 1)

      assert Workers.sweep_idle() == 0
      assert Workers.get!(worker.id).status == :idle

      {:ok, _} = job |> Ecto.Changeset.change(status: :finished) |> Forge.Repo.update()
      assert Workers.sweep_idle() == 1
    end

    # One period cannot serve two kinds of machine: an agent box is cheap by the hour and its
    # warm store is worth keeping, a command machine is expensive by the hour and its warm
    # store is worth more (`docs/design/provisioning.md` § Lifecycle is per template). Tested
    # both ways round, because a template period that were merely *also* consulted would pass a
    # test that only made it shorter.
    test "a machine's period is its template's, not the node's" do
      configure(idle_period_ms: 60_000)
      user = Forge.AccountsFixtures.user_fixture()

      patient = idle_worker(user, 3_600_000)
      hasty = idle_worker(user, 1)

      # The node says a minute; two minutes have passed. The template is what decides.
      long_ago = DateTime.add(DateTime.utc_now(:second), -120)
      for w <- [patient, hasty], do: Workers.update(Workers.get!(w.id), %{idle_since: long_ago})

      assert Workers.sweep_idle() == 1
      assert Workers.get!(hasty.id).status == :destroyed
      assert Workers.get!(patient.id).status == :idle
    end

    # The filter moved out of SQL when the period became per template, and `idle_since < cutoff`
    # in Postgres excluded a NULL for free — `NULL < x` is NULL, so the row simply did not
    # match. In Elixir it is a comparison that raises, inside a sweep the scheduler runs on
    # every pass. `update/2` is public and nothing stops this combination.
    test "an idle row with no clock on it is left alone rather than raising" do
      configure(idle_period_ms: 1)
      {:ok, worker, _token} = Workers.create(%{provider: "fake"})
      {:ok, worker} = Workers.update(worker, %{status: :idle, idle_since: nil})

      assert Workers.sweep_idle() == 0
      assert Workers.get!(worker.id).status == :idle
    end

    test "a machine from no template falls back to the node's period" do
      configure(idle_period_ms: 60_000)
      {:ok, worker, _token} = Workers.create(%{provider: "fake"})
      {:ok, worker} = Workers.update(worker, %{provider_id: "fake-n", status: :idle})
      assert worker.template_id == nil

      long_ago = DateTime.add(DateTime.utc_now(:second), -120)
      {:ok, _} = Workers.update(Workers.get!(worker.id), %{idle_since: long_ago})

      assert Workers.sweep_idle() == 1
    end

    defp idle_worker(user, idle_ms) do
      {:ok, template} =
        Provisioning.create_template(user, %{
          name: "t-#{System.unique_integer([:positive])}",
          provider: "fake",
          memory: 8_000,
          cores: 4,
          max_workers: 1,
          idle_ms: idle_ms
        })

      {:ok, worker, _token} = Workers.create(%{provider: "fake"})

      {:ok, worker} =
        Workers.update(worker, %{
          provider_id: "fake-#{System.unique_integer([:positive])}",
          status: :idle,
          template_id: template.id
        })

      worker
    end

    test "destroys a machine that has had nothing to do for the period" do
      configure(idle_period_ms: 60_000)
      {:ok, worker, _token} = Workers.create(%{provider: "fake"})
      {:ok, worker} = Workers.update(worker, %{provider_id: "fake-1", status: :ready})
      :ok = Workers.connected(worker.id)

      # Nothing has happened yet, so nothing is destroyed.
      assert Workers.sweep_idle() == 0

      :ok = Workers.release(worker.id)
      assert Workers.get!(worker.id).status == :idle
      assert Workers.sweep_idle() == 0

      # The clock, moved rather than waited on.
      long_ago = DateTime.add(DateTime.utc_now(:second), -120)
      {:ok, _worker} = Workers.update(Workers.get!(worker.id), %{idle_since: long_ago})

      assert Workers.sweep_idle() == 1
      assert_receive {:provider_destroy, "fake-1", _credential}
      assert Workers.get!(worker.id).status == :destroyed
    end

    test "a machine nothing can reach is destroyed, and its slot comes back" do
      configure(worker_timeout_ms: 60_000, slice_bytes: 1_000)
      %{project: project, template: template} = with_template(%{max_workers: 1, memory: 8_000})
      {:ok, worker, _token} = Workers.create(%{provider: "fake"})

      {:ok, worker} =
        Workers.update(worker, %{
          provider_id: "fake-1",
          status: :idle,
          # Its slot is the template's, because that is the only ceiling there is.
          template_id: template.id
        })

      {:ok, _worker} = Workers.ready(Workers.get!(worker.id), %{"memory_budget" => 8_000})

      # Out of touch, but not for long enough: a worker is disconnected for a moment every
      # time the platform restarts.
      assert Workers.sweep_unreachable() == 0

      long_ago = DateTime.add(DateTime.utc_now(:second), -120)
      {:ok, _worker} = Workers.update(Workers.get!(worker.id), %{last_seen_at: long_ago})

      # Before the sweep, this row is the whole of max_workers and nothing can be created.
      assert {:error, :at_capacity} =
               Workers.provide(demand(memory: 1_000, project_id: project.id))

      assert Workers.sweep_unreachable() == 1
      assert_receive {:provider_destroy, "fake-1", _credential}
      assert Workers.get!(worker.id).status == :destroyed

      # And the capacity it was holding is available again.
      assert {:creating, _worker} = Workers.provide(demand(memory: 1_000, project_id: project.id))
    end

    # `docs/design/worker-channel.md` § A platform restart: a node down for longer than the
    # timeout found every machine overdue on its first pass, two seconds after it started and
    # before any had redialled, and destroyed them with the jobs they were still running. Overdue
    # is counted from the node's boot at the earliest.
    test "a machine is not overdue for the time the platform itself was down" do
      configure(worker_timeout_ms: 60_000)
      on_exit(fn -> Workers.booted!(nil) end)

      {:ok, worker, _token} = Workers.create(%{provider: "fake"})
      long_ago = DateTime.add(DateTime.utc_now(:second), -600)
      {:ok, _worker} = Workers.update(worker, %{provider_id: "fake-1", last_seen_at: long_ago})

      # Booted just now: the machine has its whole timeout from here to redial.
      Workers.booted!(DateTime.utc_now(:second))
      assert Workers.sweep_unreachable() == 0
      assert Workers.get!(worker.id).status != :destroyed

      # Booted long ago, and heard from since: the later of the two is the clock, not the boot.
      Workers.booted!(DateTime.add(long_ago, -60))

      {:ok, _worker} =
        Workers.update(Workers.get!(worker.id), %{last_seen_at: DateTime.utc_now(:second)})

      assert Workers.sweep_unreachable() == 0
      assert Workers.get!(worker.id).status != :destroyed

      # Booted before the machine went quiet: its silence is its own, and counts.
      {:ok, _worker} = Workers.update(Workers.get!(worker.id), %{last_seen_at: long_ago})
      assert Workers.sweep_unreachable() == 1
      assert_receive {:provider_destroy, "fake-1", _credential}
    end

    # A forgotten boot is no boot: the sweep is back to measuring from `last_seen_at` alone.
    test "a boot is recorded and forgotten" do
      on_exit(fn -> Workers.booted!(nil) end)
      at = DateTime.add(DateTime.utc_now(:second), -60)

      assert :ok = Workers.booted!(at)
      assert Workers.booted() == at
      assert :ok = Workers.booted!(nil)
      assert Workers.booted() == nil
    end

    # A destroy the driver refuses brings the row back every pass; counted every pass, one machine
    # the driver would not let go disabled its own template within seconds.
    test "a machine that never connected counts against its template once" do
      configure(worker_timeout_ms: 60_000)
      %{template: template} = with_template(%{max_workers: 1})
      Provider.Fake.refuse_destroy({:fake, "nope"})
      on_exit(&Provider.Fake.allow/0)

      {:ok, worker, _token} = Workers.create(%{provider: "fake"})
      {:ok, _worker} = Workers.update(worker, %{provider_id: "fake-1", template_id: template.id})

      Forge.Repo.update_all(
        from(w in Forge.Workers.Worker, where: w.id == ^worker.id),
        set: [inserted_at: DateTime.add(DateTime.utc_now(:second), -600), last_seen_at: nil]
      )

      for _pass <- 1..3, do: Workers.sweep_unreachable()

      assert Forge.Repo.get!(Forge.Provisioning.Template, template.id).failures == 1
    end

    test "a machine that never finished booting expires from when its row was made" do
      configure(worker_timeout_ms: 60_000)
      {:ok, worker, _token} = Workers.create(%{provider: "fake"})
      {:ok, worker} = Workers.update(worker, %{provider_id: "fake-2", status: :creating})

      # It has never reported, so there is no last_seen_at to time it from.
      assert worker.last_seen_at == nil
      assert Workers.sweep_unreachable() == 0

      long_ago = DateTime.add(DateTime.utc_now(:second), -120)

      Forge.Repo.update_all(
        Ecto.Query.from(w in Forge.Workers.Worker, where: w.id == ^worker.id),
        set: [inserted_at: long_ago]
      )

      assert Workers.sweep_unreachable() == 1
      assert Workers.get!(worker.id).status == :destroyed
    end

    test "an unmanaged worker is never destroyed by either sweep", %{} do
      configure(idle_period_ms: 60_000, worker_timeout_ms: 60_000)
      {:ok, worker, _token} = Workers.create(%{provider: "fake", managed: false})
      {:ok, worker} = Workers.update(worker, %{status: :idle})
      long_ago = DateTime.add(DateTime.utc_now(:second), -600)

      {:ok, _worker} =
        Workers.update(Workers.get!(worker.id), %{idle_since: long_ago, last_seen_at: long_ago})

      # The operator's machine, idle for ten minutes and out of touch for ten minutes. Neither
      # is the platform's business: it did not make this machine and cannot make another.
      assert Workers.sweep_idle() == 0
      assert Workers.sweep_unreachable() == 0
      assert Workers.get!(worker.id).status == :idle
      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:provider_destroy, _id, _credential}
    end

    test "an unreachable unmanaged worker loses its jobs but keeps its row", %{} do
      configure(worker_timeout_ms: 60_000)

      {:ok, project} =
        register_owned!(%{
          name: "perm-#{System.unique_integer([:positive])}",
          repo_path: Forge.GitFixtures.seeded_repo()
        })

      {:ok, ticket} = Forge.Tickets.admit(project, %{title: "x"}, :system)
      [job] = Forge.Jobs.for_ticket(ticket.id)

      {:ok, worker, _token} = Workers.create(%{provider: "fake", managed: false})
      {:ok, worker} = Workers.ready(worker, %{"memory_budget" => 8_000_000_000})
      :ok = Workers.connected(worker.id)
      funded!(project)
      {:ok, _job} = Forge.Jobs.assign(job, worker)
      assert Forge.Jobs.get!(job.id).status == :running

      # The machine goes quiet. Its work has to come back — nothing is watching it — but a
      # destroyed row could never rejoin, and this machine may well return.
      Registry.unregister(Forge.Workers.Registry, worker.id)
      long_ago = DateTime.add(DateTime.utc_now(:second), -600)
      {:ok, _worker} = Workers.update(Workers.get!(worker.id), %{last_seen_at: long_ago})

      assert Workers.sweep_unreachable() == 1
      assert Forge.Jobs.get!(job.id).status == :pending
      refute Workers.get!(worker.id).status == :destroyed

      # And it does not keep saying so once there is nothing left to re-queue.
      assert Workers.sweep_unreachable() == 0
    end

    test "a connected worker is never swept, however quiet it has been" do
      configure(worker_timeout_ms: 60_000)
      {:ok, worker, _token} = Workers.create(%{provider: "fake"})
      {:ok, worker} = Workers.update(worker, %{provider_id: "fake-3", status: :ready})
      :ok = Workers.connected(worker.id)

      long_ago = DateTime.add(DateTime.utc_now(:second), -600)
      {:ok, _worker} = Workers.update(Workers.get!(worker.id), %{last_seen_at: long_ago})

      assert Workers.sweep_unreachable() == 0
      assert Workers.get!(worker.id).status == :ready
    end

    test "a worker with a job on it is not idle" do
      {:ok, project} =
        register_owned!(%{
          name: "idle-#{System.unique_integer([:positive])}",
          repo_path: Forge.GitFixtures.seeded_repo()
        })

      {:ok, ticket} = Forge.Tickets.admit(project, %{title: "x"}, :system)
      [job] = Forge.Jobs.for_ticket(ticket.id)

      {:ok, worker, _token} = Workers.create(%{provider: "fake"})
      {:ok, worker} = Workers.ready(worker, %{"memory_budget" => 8_000_000_000})
      :ok = Workers.connected(worker.id)
      funded!(project)
      {:ok, _job} = Forge.Jobs.assign(job, worker)

      assert Workers.get!(worker.id).status == :busy
      :ok = Workers.release(worker.id)
      assert Workers.get!(worker.id).status == :busy
    end
  end

  # `docs/design/worker-tier.md` § A machine whose systemd stops answering: the platform's half —
  # the mark, the jobs, the hour, and the timeout that must not take a machine for rebooting.
  describe "a machine whose systemd stopped answering" do
    defp mark!(worker, reason \\ "PID 1 did not answer twice in a row: timed out"),
      do: Workers.unhealthy(worker.id, reason)

    defp ago(minutes), do: DateTime.add(DateTime.utc_now(), -minutes, :minute)

    test "is offered nothing while it is marked, and everything again once it is not" do
      worker = live_worker(%{"memory_budget" => 8_000, "cores" => 4})
      assert %{} = Workers.assignable(demand(memory: 1_000))

      {:ok, _answer} = mark!(worker)
      refute Workers.assignable(demand(memory: 1_000))

      :ok = Workers.healthy(Workers.get!(worker.id))
      assert %{id: id} = Workers.assignable(demand(memory: 1_000))
      assert id == worker.id
    end

    # Exactly as a lost machine's (`requeue_running/2`): a workflow job back to `pending`, a chat
    # dormant, and none of it waiting on a timeout.
    test "puts back in the queue what was running there, and says so" do
      worker = live_worker(%{"memory_budget" => 8_000_000_000, "cores" => 4})
      job = running(worker, [])

      chat =
        chat_fixture(%{status: :running})
        |> Ecto.Changeset.change(worker_id: worker.id)
        |> Forge.Repo.update!()

      {:ok, _answer} = mark!(worker)

      assert Forge.Jobs.get!(job.id).status == :pending
      assert Forge.Jobs.get!(chat.id).status == :hibernated

      # Said as why, on each job's timeline.
      for id <- [job.id, chat.id] do
        assert %{payload: %{"reason" => "worker_unhealthy"}} =
                 Forge.Events.latest_for_job(id, "job.interrupted")
      end

      assert [line] = Enum.filter(Workers.Log.for_worker(worker.id), &(&1.type == "unhealthy"))
      assert line.level == :error

      assert line.message ==
               "PID 1 did not answer twice in a row: timed out; requeued 2 job(s); told to reboot"
    end

    test "keeps the first reason and the time the episode began" do
      worker = live_worker(%{"memory_budget" => 8_000, "cores" => 4})

      {:ok, _answer} = mark!(worker, "first")
      first = Workers.get!(worker.id)
      {:ok, _answer} = mark!(worker, "second")

      assert %{unhealthy_reason: "first", unhealthy_at: at} = Workers.get!(worker.id)
      assert at == first.unhealthy_at

      # A machine that sends no text still has a line on the page.
      other = live_worker(%{"memory_budget" => 8_000, "cores" => 4})
      {:ok, _answer} = Workers.unhealthy(other.id, %{"not" => "text"})
      assert Workers.get!(other.id).unhealthy_reason == "it gave no reason"

      # And one that sends a great deal has what a line on a page can hold.
      long = live_worker(%{"memory_budget" => 8_000, "cores" => 4})
      {:ok, _answer} = Workers.unhealthy(long.id, String.duplicate("x", 600))
      assert String.length(Workers.get!(long.id).unhealthy_reason) == 500
    end

    # **The guard that matters most on the platform's side**: the machine's own key would stop a
    # reboot anyway, and two keys are there so that neither alone decides.
    test "a permanent machine is never told to reboot" do
      {:ok, worker, _token} = Workers.create(%{provider: "fake", managed: false})

      assert {:ok, %{reboot: false, why: why}} = mark!(worker)
      assert why =~ "not the platform's machine"
      assert {:ok, %{reboot: false}} = mark!(worker)
      assert Workers.get!(worker.id).rebooted_at == nil
    end

    test "a managed one is told to, and told again for the same episode" do
      worker = live_worker(%{"memory_budget" => 8_000, "cores" => 4})

      assert {:ok, %{reboot: true, why: "told to reboot"}} = mark!(worker)
      assert %{rebooted_at: %DateTime{} = told} = Workers.get!(worker.id)

      # The reply went with a dropped socket, and the machine asks again.
      assert {:ok, %{reboot: true}} = mark!(worker)
      assert DateTime.compare(Workers.get!(worker.id).rebooted_at, told) != :lt
    end

    # No reboot loops: a machine that goes again within the hour of being told stays down for a
    # person, however often it asks in that episode.
    test "is not told again within the hour of the last time" do
      configure(reboot_interval_ms: :timer.hours(1))
      worker = live_worker(%{"memory_budget" => 8_000, "cores" => 4})
      {:ok, _worker} = Workers.update(worker, %{rebooted_at: ago(59)})

      assert {:ok, %{reboot: false, why: why}} = mark!(worker)
      assert why =~ "within the hour, so it waits for a person"
      assert {:ok, %{reboot: false}} = mark!(worker)
      assert DateTime.compare(Workers.get!(worker.id).rebooted_at, ago(58)) == :lt

      # And past it, a new episode is told.
      other = live_worker(%{"memory_budget" => 8_000, "cores" => 4})
      {:ok, _worker} = Workers.update(other, %{rebooted_at: ago(61)})
      assert {:ok, %{reboot: true}} = mark!(other)
    end

    # The hour is measured from when the episode began, not from when it is asked: a machine told
    # no at the start of an episode is not told yes by asking again once the hour has gone by.
    test "the hour is counted from when the episode began" do
      configure(reboot_interval_ms: :timer.hours(1))
      worker = live_worker(%{"memory_budget" => 8_000, "cores" => 4})

      {:ok, _worker} =
        Workers.update(worker, %{
          rebooted_at: ago(120),
          unhealthy_at: ago(90),
          unhealthy_reason: "went again half an hour after the last reboot"
        })

      assert {:ok, %{reboot: false}} = mark!(worker)
    end

    test "joining healthy clears the mark and keeps the hour" do
      worker = live_worker(%{"memory_budget" => 8_000, "cores" => 4})
      {:ok, _answer} = mark!(worker)
      told = Workers.get!(worker.id).rebooted_at

      assert :ok = Workers.healthy(Workers.get!(worker.id))

      assert %{unhealthy_at: nil, unhealthy_reason: nil, rebooted_at: ^told} =
               Workers.get!(worker.id)

      assert [line] = Enum.filter(Workers.Log.for_worker(worker.id), &(&1.type == "healthy"))
      assert line.level == :info

      # A machine that was never marked says nothing about it.
      :ok = Workers.healthy(Workers.get!(worker.id))
      assert length(Enum.filter(Workers.Log.for_worker(worker.id), &(&1.type == "healthy"))) == 1
    end

    # A reboot takes longer than the timeout allows a heartbeat, and a managed machine the sweep
    # takes is destroyed (`docs/design/worker-tier.md` § The same machine, the same row).
    test "a machine told to reboot is not taken for lost until its grace is up" do
      configure(worker_timeout_ms: 60_000, reboot_grace_ms: :timer.minutes(10))
      {:ok, worker, _token} = Workers.create(%{provider: "fake"})
      {:ok, worker} = Workers.update(worker, %{provider_id: "fake-r", status: :busy})
      {:ok, %{reboot: true}} = mark!(worker)

      {:ok, _worker} = Workers.update(Workers.get!(worker.id), %{last_seen_at: ago(5)})
      assert Workers.sweep_unreachable() == 0
      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:provider_destroy, _id, _credential}

      told = ago(11)

      {:ok, _worker} =
        Workers.update(Workers.get!(worker.id), %{rebooted_at: told, unhealthy_at: told})

      assert Workers.sweep_unreachable() == 1
      assert_receive {:provider_destroy, "fake-r", _credential}
    end

    # Only a machine told in this episode is rebooting: one that came back, went again and was
    # told no is simply away, and so is one whose mark was cleared.
    test "a machine not told to reboot this time is lost as any other" do
      configure(worker_timeout_ms: 60_000, reboot_grace_ms: :timer.minutes(10))

      for {told, since} <- [{ago(2), ago(1)}, {ago(2), nil}] do
        {:ok, worker, _token} = Workers.create(%{provider: "fake"})

        {:ok, _worker} =
          Workers.update(worker, %{
            provider_id: "fake-#{System.unique_integer([:positive])}",
            status: :busy,
            last_seen_at: ago(5),
            rebooted_at: told,
            unhealthy_at: since,
            unhealthy_reason: since && "went again"
          })

        assert Workers.sweep_unreachable() == 1
        assert Workers.get!(worker.id).status == :destroyed
      end
    end
  end

  describe "the hour already paid for" do
    # Hetzner charges every hour a server has started, so an idle machine destroyed at its period
    # throws away the rest of an hour it has already paid for, and the next ticket in that hour
    # pays for another machine's (`docs/design/worker-tier.md` § The hour already paid for).
    setup do
      Provider.Fake.billing(:timer.hours(1))
      configure(idle_period_ms: 60_000, billing_leeway_ms: :timer.minutes(5))
      :ok
    end

    test "an idle machine past its period is kept to the leeway point of the hour it paid for" do
      worker = billed_idle(made: minutes(10), idle: 120)

      assert Workers.sweep_idle() == 0
      assert Workers.get!(worker.id).status == :idle

      # The same machine, fifty-six minutes into its hour: past the leeway point at fifty-five,
      # and free of everything by then.
      made!(worker, minutes(56))

      assert Workers.sweep_idle() == 1
      assert_receive {:provider_destroy, "fake-billed-" <> _, _credential}
      assert Workers.get!(worker.id).status == :destroyed
    end

    # Its period ran out after the leeway point: a job ended in the hour's last minutes, which is
    # use too recent to throw away, so it takes the next hour.
    test "a machine still inside its period at the leeway point takes the next hour" do
      worker = billed_idle(made: minutes(56), idle: 30)

      assert Workers.sweep_idle() == 0
      assert Workers.get!(worker.id).status == :idle

      # Not merely kept until its period ends half a minute on: kept to the next hour's point.
      assert at?(
               Workers.goes_at(worker, DateTime.utc_now()),
               DateTime.add(worker.inserted_at, minutes(115))
             )
    end

    # The page reads rows without their template; the period is still the template's.
    test "goes_at takes the period from the machine's template, however the row was read" do
      %{template: template} = with_template(%{idle_ms: :timer.hours(1)})
      worker = billed_idle(template, made: minutes(10), idle: minutes(5))

      # An hour's period from five minutes ago runs into the next hour, so its point is next.
      assert at?(
               Workers.goes_at(Workers.get!(worker.id), DateTime.utc_now()),
               DateTime.add(worker.inserted_at, minutes(115))
             )
    end

    # The row's provider decides, not whichever is the node's default — which in production is the
    # local driver, and would turn the rule off for every Hetzner machine.
    test "goes_at asks the machine's own provider how it bills" do
      Provider.Fake.allow()
      made = ~U[2026-09-27 10:00:00Z]
      worker = at_clock(made, idle_since: ~U[2026-09-27 10:10:00Z])
      {:ok, worker} = Workers.update(worker, %{provider: "hetzner"})

      assert at?(Workers.goes_at(worker, ~U[2026-09-27 10:12:00Z]), ~U[2026-09-27 10:55:00Z])
    end

    # The case the rule was asked for: a conversation's last message at 0:55 holds its machine
    # until its own idle timeout at 1:25, so at the 0:55 leeway point the machine is in use. It
    # takes the next hour, and uses it to that hour's leeway point rather than going at 1:30.
    # The machine here was made eighty-five minutes ago, so now is 1:25, when the chat goes idle.
    test "a chat that runs past a leeway point keeps its machine to the next hour's" do
      worker = billed_idle(made: minutes(85), idle: minutes(30))

      chat =
        chat_fixture(%{status: :running})
        |> Ecto.Changeset.change(worker_id: worker.id)
        |> Forge.Repo.update!()

      {:ok, _busy} = Workers.update(Workers.get!(worker.id), %{status: :busy, idle_since: nil})

      # While it runs, nothing takes the machine — at 0:55 or at any pass after.
      assert Workers.sweep_idle() == 0

      # Its idle timeout fires now, twenty-five minutes into the machine's second hour.
      {:ok, _} = chat |> Ecto.Changeset.change(status: :hibernated) |> Forge.Repo.update()
      :ok = Workers.release(worker.id)
      worker = Workers.get!(worker.id)
      now = DateTime.add(worker.idle_since, 1)

      assert worker.status == :idle
      assert Workers.sweep_idle() == 0
      assert at?(Workers.goes_at(worker, now), DateTime.add(worker.inserted_at, minutes(115)))
    end

    # A refused destroy, or a node that was down across the hour's end, finds the next hour
    # started — and paid for. Destroying at once would throw that hour away.
    test "an hour-end the sweep missed waits for the next hour's leeway point" do
      worker = billed_idle(made: minutes(62), idle: minutes(30))

      assert Workers.sweep_idle() == 0
      assert Workers.get!(worker.id).status == :idle
    end

    test "the leeway is the node's to set" do
      configure(billing_leeway_ms: :timer.minutes(10))
      worker = billed_idle(made: minutes(52), idle: minutes(5))

      assert Workers.sweep_idle() == 1
      assert Workers.get!(worker.id).status == :destroyed
    end

    test "goes_at is the first leeway point by which nothing has a claim on the machine" do
      made = ~U[2026-09-27 10:00:00Z]
      worker = at_clock(made, idle_since: ~U[2026-09-27 10:10:00Z])

      # Past its period twelve minutes in: the hour's leeway point is 10:55.
      assert at?(Workers.goes_at(worker, ~U[2026-09-27 10:12:00Z]), ~U[2026-09-27 10:55:00Z])

      # Free exactly at the leeway point is free at it.
      worker = at_clock(made, idle_since: ~U[2026-09-27 10:54:00Z])
      assert at?(Workers.goes_at(worker, ~U[2026-09-27 10:54:10Z]), ~U[2026-09-27 10:55:00Z])

      # Free half a minute after it is not: the next hour is bought, and its point is next.
      worker = at_clock(made, idle_since: ~U[2026-09-27 10:54:30Z])
      assert at?(Workers.goes_at(worker, ~U[2026-09-27 10:54:40Z]), ~U[2026-09-27 11:55:00Z])

      # Inside a leeway it was free at, the answer is now — never a moment already gone.
      worker = at_clock(made, idle_since: ~U[2026-09-27 10:10:00Z])
      assert at?(Workers.goes_at(worker, ~U[2026-09-27 10:57:00Z]), ~U[2026-09-27 10:57:00Z])

      # And a provider that bills nothing: the period's end, and nothing after — and once that has
      # passed, now, never a moment already gone.
      Provider.Fake.allow()
      worker = at_clock(made, idle_since: ~U[2026-09-27 10:10:00Z])
      assert at?(Workers.goes_at(worker, ~U[2026-09-27 10:10:20Z]), ~U[2026-09-27 10:11:00Z])
      assert at?(Workers.goes_at(worker, ~U[2026-09-27 10:20:00Z]), ~U[2026-09-27 10:20:00Z])
    end

    # Parked on its commands it holds no slice, so its machine is idle — and destroying it loses
    # the Claude Code session the job would resume on it (`docs/design/provisioning.md` § Affinity
    # on resume). A command that has not timed out is a claim; one that has is not.
    test "a job parked on a machine keeps it while its commands can still finish" do
      worker = billed_idle(made: minutes(56), idle: minutes(30))
      parent = parked_on(worker)
      command = command_of(parent, changed: minutes(10), timeout: minutes(30))

      assert Workers.sweep_idle() == 0
      assert Workers.get!(worker.id).status == :idle

      # Queued forty minutes ago with a thirty-minute timeout, and never started.
      aged!(command, updated_at: minutes(40))

      assert Workers.sweep_idle() == 1
      assert Workers.get!(worker.id).status == :destroyed
    end

    test "the claim lasts until the last of the parked job's commands would time out" do
      worker = billed_idle(made: minutes(56), idle: minutes(30))
      parent = parked_on(worker)
      command_of(parent, changed: minutes(10), timeout: minutes(5))
      command_of(parent, changed: minutes(10), timeout: minutes(60))

      assert Workers.sweep_idle() == 0
    end

    # `started_at` is a command's first start and is never reset, so a command requeued after a
    # lost worker and started again would be timed from a start it no longer has.
    test "a command is timed from its last change of state, not from when it was asked for" do
      worker = billed_idle(made: minutes(56), idle: minutes(30))
      command = command_of(parked_on(worker), changed: minutes(10), timeout: minutes(30))
      aged!(command, inserted_at: minutes(120), started_at: minutes(120))

      assert Workers.sweep_idle() == 0
    end

    test "only a parked job on this machine with a command still open has a claim on it" do
      worker = billed_idle(made: minutes(56), idle: minutes(30))
      elsewhere = billed_idle(made: minutes(10), idle: minutes(30))

      command_of(parked_on(elsewhere), changed: minutes(1), timeout: minutes(30))
      aged!(parked_on(elsewhere, :pending), updated_at: 10)
      command_of(parked_on(worker, :finished), changed: minutes(1), timeout: minutes(30))
      done = command_of(parked_on(worker), changed: minutes(1), timeout: minutes(30))
      aged!(done, status: :finished)

      assert Workers.sweep_idle() == 1
      assert Workers.get!(worker.id).status == :destroyed
    end

    # Its commands done, the parked job is back in the queue — and no longer parked, so without
    # this its machine, idle since the park, went on the pass that had not placed it yet.
    test "a job that last ran here and is back in the queue holds it for one idle period" do
      worker = billed_idle(made: minutes(56), idle: minutes(30))
      returned = parked_on(worker, :pending)
      aged!(returned, updated_at: 30)

      assert Workers.sweep_idle() == 0

      # Back for three minutes, against a one-minute period: it has had its pass.
      aged!(returned, updated_at: minutes(3))

      assert Workers.sweep_idle() == 1
    end

    # Not a billing rule: a parked job's claim holds on a provider that bills nothing too, where it
    # only defers the period's end.
    test "a parked job keeps its machine past the period where nothing is billed" do
      Provider.Fake.allow()
      worker = billed_idle(made: minutes(10), idle: minutes(30))
      command = command_of(parked_on(worker), changed: minutes(1), timeout: minutes(30))

      assert Workers.sweep_idle() == 0

      aged!(command, updated_at: minutes(40))
      assert Workers.sweep_idle() == 1
    end

    # A destroy sent in an hour's last minute could complete in the next hour, which is then billed
    # with the machine gone; keeping it costs the same hour and keeps its use.
    test "no destroy is sent in an hour's last call: the machine keeps the next hour" do
      worker = billed_idle(made: minutes(59) + 30, idle: minutes(30))

      assert Workers.sweep_idle() == 0
      assert Workers.get!(worker.id).status == :idle
    end

    # The row's status is one write behind its jobs; the sweep does not believe it, and neither
    # may the page.
    test "goes_at is nothing for a row that says idle with a job running on it" do
      worker = billed_idle(made: minutes(10), idle: minutes(30))
      running(Workers.get!(worker.id), memory_max: 1_000, cores: 1)

      refute Workers.goes_at(Workers.get!(worker.id), DateTime.utc_now())
    end

    test "goes_at is nothing for a machine the sweep will never take" do
      made = ~U[2026-09-27 10:00:00Z]
      now = ~U[2026-09-27 10:20:00Z]

      assert Workers.goes_at(at_clock(made, idle_since: made), now)
      refute Workers.goes_at(at_clock(made, idle_since: nil), now)
      refute Workers.goes_at(at_clock(made, idle_since: made, status: :ready), now)
      refute Workers.goes_at(at_clock(made, idle_since: made, managed: false), now)
    end

    # The hour is free to the machine, not to the queue: one that cannot take the job waiting for
    # its slot would hold that job for up to an hour instead of the period.
    test "a machine past its period is named to give its slot up, and goes at the pass's end" do
      %{project: project, template: template} = with_template(%{max_workers: 1, memory: 8_000})
      worker = small_idle(template, idle: 120)
      want = demand(memory: 4_000, project_id: project.id)

      assert {:yield, named} = Workers.provide(want)
      assert named.id == worker.id
      refute_received {:provider_destroy, _id, _credential}

      assert Workers.sweep_idle(MapSet.new([named.id])) == 1
      assert_receive {:provider_destroy, "fake-billed-" <> _, _credential}
      assert Workers.get!(worker.id).status == :destroyed

      assert Enum.any?(
               Workers.Log.for_worker(worker.id),
               &(&1.type == "destroyed" and &1.message =~ "a job it could not take")
             )

      # And the next pass has the slot.
      assert {:creating, fresh} = Workers.provide(want)
      refute fresh.id == worker.id
    end

    # A younger job later in the pass fitted it and was given it, which is why the destroy waits
    # for the pass to end.
    test "a named machine the pass gave work to is not destroyed" do
      %{project: project, template: template} = with_template(%{max_workers: 1, memory: 8_000})
      worker = small_idle(template, idle: 120)

      assert {:yield, _named} = Workers.provide(demand(memory: 4_000, project_id: project.id))
      assert {:ok, taken} = Workers.provide(demand(memory: 1_000, project_id: project.id))
      assert taken.id == worker.id
      running(Workers.get!(worker.id), memory_max: 1_000, cores: 1)

      assert Workers.sweep_idle(MapSet.new([worker.id])) == 0
      assert Workers.get!(worker.id).status == :idle
    end

    # Every job at capacity in a pass reached the same line; a refusal used to be asked again by
    # each of them, up to ten requests a pass against one account.
    test "a refused destroy is asked once a pass, however many jobs wanted the slot" do
      %{project: project, template: template} = with_template(%{max_workers: 1, memory: 8_000})
      worker = small_idle(template, idle: 120)
      Provider.Fake.refuse_destroy({:fake, "the API is down"})

      yields =
        for _job <- 1..3, into: MapSet.new() do
          {:yield, named} = Workers.provide(demand(memory: 4_000, project_id: project.id))
          named.id
        end

      refute_received {:provider_destroy, _id, _credential}
      assert Workers.sweep_idle(yields) == 0
      assert_received {:provider_destroy, _id, _credential}
      refute_received {:provider_destroy, _id, _credential}

      assert Enum.any?(
               Workers.Log.for_worker(worker.id),
               &(&1.type == "destroy.refused" and &1.message =~ "the platform tries again")
             )
    end

    test "a machine the driver refused before is named last" do
      %{project: project, template: template} = with_template(%{max_workers: 2, memory: 8_000})
      stuck = small_idle(template, idle: 300)
      {:ok, _} = Workers.update(stuck, %{last_error: "the API is down"})
      fresher = small_idle(template, idle: 120)

      assert {:yield, named} = Workers.provide(demand(memory: 4_000, project_id: project.id))
      assert named.id == fresher.id
    end

    test "of two that could give it up, the one idle longest is named" do
      %{project: project, template: template} = with_template(%{max_workers: 2, memory: 8_000})
      _recent = small_idle(template, idle: 120)
      oldest = small_idle(template, idle: 300)

      assert {:yield, named} = Workers.provide(demand(memory: 4_000, project_id: project.id))
      assert named.id == oldest.id
    end

    # `create_machine/1` answers in refusals only: a slot another machine has to give up first is
    # not there yet, which is what at capacity says.
    test "create_machine reads a slot still to be given up as at capacity" do
      %{project: project, template: template} = with_template(%{max_workers: 1, memory: 8_000})
      small_idle(template, idle: 120)

      assert {:error, :at_capacity} =
               Workers.create_machine(demand(memory: 4_000, project_id: project.id))
    end

    test "a template with room to spare makes a machine and names none" do
      %{project: project, template: template} = with_template(%{max_workers: 2, memory: 8_000})
      worker = small_idle(template, idle: 120)

      assert {:creating, _fresh} = Workers.provide(demand(memory: 4_000, project_id: project.id))
      assert Workers.get!(worker.id).status == :idle
    end

    # Named only once the create would go ahead: a machine given up for a create that is then
    # refused is a machine lost and nothing made.
    test "no machine is named for a template that could not make one anyway" do
      %{project: project, template: template} = with_template(%{max_workers: 1, memory: 8_000})
      worker = small_idle(template, idle: 120)
      {:ok, _} = template |> Ecto.Changeset.change(image_protocol: 99_999) |> Forge.Repo.update()

      assert {:error, {:create_failed, {:image, _}}} =
               Workers.provide(demand(memory: 4_000, project_id: project.id))

      assert Workers.get!(worker.id).status == :idle
    end

    test "a machine inside its period does not yield: the job waits it out, as it always did" do
      %{project: project, template: template} = with_template(%{max_workers: 1, memory: 8_000})
      worker = small_idle(template, idle: 30)

      assert {:error, :at_capacity} =
               Workers.provide(demand(memory: 4_000, project_id: project.id))

      assert Workers.sweep_idle(MapSet.new([worker.id])) == 0
      assert Workers.get!(worker.id).status == :idle
    end

    # Not connected, so nothing could be assigned to it this pass — but it would hold the job
    # when it is, and destroying it would be making a machine to replace one that fits.
    test "a machine that could hold the job does not yield to it" do
      %{project: project, template: template} = with_template(%{max_workers: 1, memory: 8_000})
      worker = billed_idle(template, made: minutes(10), idle: 120)
      Registry.unregister(Forge.Workers.Registry, worker.id)

      assert {:error, :at_capacity} =
               Workers.provide(demand(memory: 4_000, project_id: project.id))

      assert Workers.get!(worker.id).status == :idle
    end

    # `update/2` is public and nothing stops an idle row with no clock on it; the sweep leaves one
    # alone, and so must this — which asks it the same question on the scheduler's pass.
    test "an idle machine with no clock on it does not yield, and does not raise" do
      %{project: project, template: template} = with_template(%{max_workers: 1, memory: 8_000})
      {:ok, worker} = Workers.update(small_idle(template, idle: 120), %{idle_since: nil})

      assert {:error, :at_capacity} =
               Workers.provide(demand(memory: 4_000, project_id: project.id))

      assert Workers.sweep_idle(MapSet.new([worker.id])) == 0
      assert Workers.get!(worker.id).status == :idle
    end

    test "only the template's own machines yield to it" do
      %{project: project, template: template} = with_template(%{max_workers: 1, memory: 8_000})
      %{template: other} = with_template(%{max_workers: 1, memory: 8_000})
      stranger = small_idle(other, idle: 120)
      {:ok, _busy} = Workers.update(small_idle(template, idle: 120), %{status: :busy})

      assert {:error, :at_capacity} =
               Workers.provide(demand(memory: 4_000, project_id: project.id))

      assert Workers.get!(stranger.id).status == :idle
    end

    # A template whose `max_workers` was lowered is more than one machine over: one gives its slot
    # up each pass until there is room.
    test "a template over its ceiling gives up a machine a pass until there is room" do
      %{project: project, template: template} = with_template(%{max_workers: 2, memory: 8_000})
      first = small_idle(template, idle: 180)
      second = small_idle(template, idle: 120)
      {:ok, _} = template |> Ecto.Changeset.change(max_workers: 1) |> Forge.Repo.update()
      want = demand(memory: 4_000, project_id: project.id)

      assert {:yield, named} = Workers.provide(want)
      assert named.id == first.id
      assert Workers.sweep_idle(MapSet.new([named.id])) == 1

      assert {:yield, named} = Workers.provide(want)
      assert named.id == second.id
      assert Workers.sweep_idle(MapSet.new([named.id])) == 1

      assert {:creating, _fresh} = Workers.provide(want)
    end

    # The wiring, end to end: the pass names the machine, and its own sweep destroys it.
    test "a scheduling pass gives the slot up at its end, and the next pass makes the machine" do
      user = Forge.AccountsFixtures.user_fixture()

      {:ok, project} =
        Forge.Projects.register(
          %{
            name: "yield-#{System.unique_integer([:positive])}",
            repo_path: Forge.GitFixtures.seeded_repo()
          },
          user
        )

      template = assigned(user, project, %{max_workers: 1, memory: 8_000})
      funded!(project)
      worker = small_idle(template, idle: 120)

      {:ok, ticket} = Forge.Tickets.admit(project, %{title: "big"}, {:user, user.id})
      [job] = Forge.Jobs.for_ticket(ticket.id)

      {:ok, job} =
        job |> Ecto.Changeset.change(memory_max: 4_000, cores: 1) |> Forge.Repo.update()

      start_server!(Forge.Jobs.Scheduler)

      assert Forge.Jobs.Scheduler.tick() == 0
      assert Workers.get!(worker.id).status == :destroyed
      assert Forge.Jobs.get!(job.id).status == :pending

      assert Forge.Jobs.Scheduler.tick() == 0

      assert [%{status: :creating}] =
               Enum.filter(
                 Workers.list(),
                 &(&1.template_id == template.id and &1.id != worker.id)
               )
    end

    test "a slice no job can run in is refused at boot" do
      assert Workers.check_slices!() == :ok

      configure(slice_bytes: 2)

      assert_raise ArgumentError,
                   ~r/slice_bytes \(2\) must be at least 512MiB/,
                   &Workers.check_slices!/0

      configure(slice_bytes: 536_870_912, chat_slice_bytes: 536_870_911)

      assert_raise ArgumentError,
                   ~r/chat_slice_bytes \(536870911\) must be at least 512MiB/,
                   &Workers.check_slices!/0

      configure(chat_slice_bytes: 536_870_912)
      assert Workers.check_slices!() == :ok
    end

    test "a billing configuration that cannot work is refused at boot" do
      assert Workers.check_billing!() == :ok

      configure(billing_leeway_ms: :timer.minutes(1), billing_last_call_ms: :timer.minutes(1))
      assert_raise ArgumentError, ~r/longer than billing_last_call_ms/, &Workers.check_billing!/0

      configure(billing_leeway_ms: :timer.hours(1), billing_last_call_ms: :timer.minutes(1))

      assert_raise ArgumentError,
                   ~r/shorter than every billed increment/,
                   &Workers.check_billing!/0

      configure(billing_leeway_ms: :timer.minutes(5), billing_last_call_ms: 999)
      assert_raise ArgumentError, ~r/at least a second/, &Workers.check_billing!/0

      configure(billing_leeway_ms: 1_001, billing_last_call_ms: 1_000)
      assert Workers.check_billing!() == :ok
    end

    defp minutes(n), do: n * 60

    # The same instant, whatever precision the arithmetic left it with.
    defp at?(actual, expected), do: DateTime.compare(actual, expected) == :eq

    # A machine from `template` (a fresh one's by default), idle for `idle` seconds, whose row was
    # made `made` seconds ago — which is where its billed hours are counted from.
    defp billed_idle(template \\ nil, opts) do
      template = template || with_template().template
      worker = managed_worker(template)
      now = DateTime.utc_now(:second)

      {:ok, worker} =
        Workers.update(worker, %{
          provider_id: "fake-billed-#{System.unique_integer([:positive])}",
          status: :idle,
          idle_since: DateTime.add(now, -Keyword.fetch!(opts, :idle))
        })

      made!(worker, Keyword.fetch!(opts, :made))
    end

    # One made from `template` when it offered less than the job the test asks for: the template
    # has been edited since, so this machine can never hold it.
    defp small_idle(template, idle: idle) do
      worker = billed_idle(template, made: minutes(10), idle: idle)
      {:ok, worker} = Workers.update(worker, %{memory_budget: 2_000})
      worker
    end

    defp made!(worker, seconds_ago) do
      at = DateTime.add(DateTime.utc_now(:second), -seconds_ago)

      Forge.Repo.update_all(
        Ecto.Query.from(w in Forge.Workers.Worker, where: w.id == ^worker.id),
        set: [inserted_at: at]
      )

      Workers.get!(worker.id)
    end

    # A job parked on `worker`: it ran there, and prefers it when it resumes.
    defp parked_on(worker, status \\ :parked) do
      job_fixture(%{})
      |> Ecto.Changeset.change(status: status, worker_id: worker.id)
      |> Forge.Repo.update!()
    end

    # A command `parent` is waiting on, whose row last changed `changed` seconds ago, with a
    # `timeout` of its own.
    defp command_of(parent, changed: changed, timeout: timeout) do
      job_fixture(%{})
      |> Ecto.Changeset.change(
        kind: :command,
        parent_job_id: parent.id,
        spec: %{"command" => %{"timeout_ms" => timeout * 1000}}
      )
      |> Forge.Repo.update!()
      |> aged!(updated_at: changed)
    end

    # Moves a job's clocks back by the seconds given, and sets anything else as it is.
    defp aged!(job, changes) do
      ago = fn seconds -> DateTime.add(DateTime.utc_now(), -seconds) end

      changes =
        Enum.map(changes, fn
          {field, seconds} when field in [:inserted_at, :updated_at, :started_at] ->
            {field, ago.(seconds) |> truncated(field)}

          other ->
            other
        end)

      job |> Ecto.Changeset.change(changes) |> Forge.Repo.update!()
    end

    defp truncated(at, :started_at), do: DateTime.truncate(at, :second)
    defp truncated(at, _field), do: at

    # A row on a fixed clock, for asking `goes_at/2` about instants rather than about now.
    defp at_clock(made, attrs) do
      {:ok, worker, _token} = Workers.create(%{provider: "fake"})

      {:ok, worker} =
        Workers.update(
          worker,
          Enum.into(attrs, %{provider_id: "fake-clock", status: :idle, managed: true})
        )

      Forge.Repo.update_all(
        Ecto.Query.from(w in Forge.Workers.Worker, where: w.id == ^worker.id),
        set: [inserted_at: made]
      )

      Workers.get!(worker.id)
    end
  end

  # **A person's one write on a machine, guarded where it is made.** It was guarded only on the
  # workers page, which matched `managed: false` itself and then called `update/2` — no actor,
  # every field cast. These call the context directly, which is what a page that forgot the
  # check would reach (`docs/design/identity.md` § Where the guard lives).
  describe "setting what a permanent machine offers" do
    setup do
      user = Forge.AccountsFixtures.user_fixture()

      {:ok, worker, _token} =
        Workers.create(%{provider: "fake", managed: false, user_id: user.id})

      {:ok, worker} = Workers.ready(worker, %{"memory_budget" => 8_000, "cores" => 4})
      %{worker: worker, user: user}
    end

    test "the owner sets the three figures, and only those", context do
      %{worker: worker, user: user} = context

      assert {:ok, _worker} =
               Workers.set_offer(user, worker.id, %{
                 memory_budget: 2_147_483_648,
                 cores: 2,
                 accepts: [:chat],
                 # None of these is a figure. `update/2` would have written every one.
                 managed: true,
                 status: :destroyed,
                 token_hash: "chosen-by-the-client",
                 provider_id: "somebody-elses-server"
               })

      saved = Workers.get!(worker.id)
      assert {saved.memory_budget, saved.cores, saved.accepts} == {2_147_483_648, 2, [:chat]}
      assert saved.managed == false
      assert saved.status == worker.status
      assert saved.token_hash == worker.token_hash
      assert saved.provider_id == worker.provider_id
    end

    # The id is off the wire: well-formed and unknown, malformed, or not a string at all.
    test "an id that names no machine is not found rather than a crash", %{user: user} do
      for id <- [Ecto.UUID.generate(), "not-a-uuid", nil, %{"id" => "x"}] do
        assert {:error, :not_found} = Workers.set_offer(user, id, %{memory_budget: 1, cores: 1}),
               "#{inspect(id)} should not be found"
      end
    end

    # A blank figure would silently un-gate the machine it was meant to correct.
    test "a blank figure is refused rather than stored", %{worker: worker, user: user} do
      for attrs <- [%{memory_budget: nil, cores: 2}, %{memory_budget: 2_000, cores: nil}] do
        assert {:error, %Ecto.Changeset{}} = Workers.set_offer(user, worker.id, attrs)
      end

      for attrs <- [%{memory_budget: -1, cores: 2}, %{memory_budget: 2_000, cores: -1}] do
        assert {:error, %Ecto.Changeset{}} = Workers.set_offer(user, worker.id, attrs)
      end

      saved = Workers.get!(worker.id)
      assert {saved.memory_budget, saved.cores} == {8_000, 4}
    end
  end

  # The models are the worker's answer, not the platform's assumption: the platform holds no
  # credential and a fleet may hold more than one. See docs/design/worker-channel.md § What a
  # worker offers.
  describe "what the workers offer" do
    test "ready keeps what the machine said about its harness" do
      {:ok, worker, _token} = Workers.create(%{provider: "fake"})

      {:ok, worker} =
        Workers.ready(worker, %{
          "memory_budget" => 8_000,
          "harness" => %{
            "driver" => "claude_code",
            "version" => "2.1.220",
            "credential" => "per_job",
            "aliases" => ["opus"]
          }
        })

      assert worker.harness["version"] == "2.1.220"
      assert Workers.runs?(worker, "claude_code")
    end

    # A worker running a release older than the probe sends no `harness` at all. Clearing the
    # column on its next `ready` would make an update that touched nothing else look like a
    # machine that suddenly offers nothing.
    test "a ready with no harness keeps the last answer rather than erasing it" do
      {:ok, worker, _token} = Workers.create(%{provider: "fake"})

      {:ok, worker} =
        Workers.ready(worker, %{
          "memory_budget" => 8_000,
          "harness" => %{"driver" => "claude_code", "credential" => "per_job"}
        })

      {:ok, worker} = Workers.ready(worker, %{"memory_budget" => 8_000, "harness" => nil})

      assert worker.harness["driver"] == "claude_code"
    end

    # The aliases are a property of the harness binary, so they are the machines'. Union and not
    # intersection: an alias only one worker resolves is a half-finished image rollout, not a name
    # to refuse.
    test "the aliases are the union of the live workers', each once" do
      {:ok, one, _t1} = Workers.create(%{provider: "fake"})
      {:ok, two, _t2} = Workers.create(%{provider: "fake"})
      {:ok, gone, _t3} = Workers.create(%{provider: "fake"})

      {:ok, _one} =
        Workers.ready(one, %{"memory_budget" => 8_000, "harness" => %{"aliases" => ~w(a shared)}})

      {:ok, _two} =
        Workers.ready(two, %{"memory_budget" => 8_000, "harness" => %{"aliases" => ~w(shared b)}})

      {:ok, gone} =
        Workers.ready(gone, %{"memory_budget" => 8_000, "harness" => %{"aliases" => ~w(dead)}})

      {:ok, _gone} = Workers.status(gone, :destroyed)

      aliases = Workers.offered(nil).aliases
      assert Enum.sort(aliases) == ~w(a b shared)
    end

    # Levels travel as aliases do, and are an offer for the same reason. The order is the
    # harness's (weakest first), not alphabetical: `Enum.sort` would put `high` before `low`. The
    # two live reports agree on order, so the result does not hang on which row is read first.
    test "the effort levels are the union of the live workers', in the harness's order, each once" do
      {:ok, one, _t1} = Workers.create(%{provider: "fake"})
      {:ok, two, _t2} = Workers.create(%{provider: "fake"})
      {:ok, gone, _t3} = Workers.create(%{provider: "fake"})

      {:ok, _one} =
        Workers.ready(one, %{
          "memory_budget" => 8_000,
          "harness" => %{"efforts" => ~w(low medium high)}
        })

      {:ok, _two} =
        Workers.ready(two, %{
          "memory_budget" => 8_000,
          "harness" => %{"efforts" => ~w(low medium high xhigh max)}
        })

      {:ok, gone} =
        Workers.ready(gone, %{"memory_budget" => 8_000, "harness" => %{"efforts" => ~w(dead)}})

      {:ok, _gone} = Workers.status(gone, :destroyed)

      assert Workers.offered(nil).efforts == ~w(low medium high xhigh max)
    end

    # Codex's levels are Codex's: a machine's `harnesses` entry for it, from a live machine, and
    # never the ones Claude Code's entry holds (`harness`), which is the other way round.
    test "Codex's levels are read from the machines that offer Codex, and are not Claude Code's" do
      {:ok, live, _t} = Workers.create(%{provider: "fake"})
      {:ok, gone, _t} = Workers.create(%{provider: "fake"})
      claude = %{"driver" => "claude_code", "efforts" => ~w(low max)}
      codex = %{"driver" => "codex", "efforts" => ~w(low medium high)}

      {:ok, _} =
        Workers.ready(live, %{
          "memory_budget" => 8_000,
          "harness" => claude,
          "harnesses" => [claude, codex]
        })

      {:ok, gone} =
        Workers.ready(gone, %{
          "memory_budget" => 8_000,
          "harness" => claude,
          "harnesses" => [claude, %{codex | "efforts" => ~w(dead)}]
        })

      {:ok, _} = Workers.status(gone, :destroyed)

      offered = Workers.offered(nil)
      assert offered.codex_efforts == ~w(low medium high)
      assert offered.efforts == ~w(low max)
    end

    # A build older than this change reports aliases and no levels. That is a worker offering
    # none, not an error.
    test "a worker that reports no levels offers none" do
      {:ok, old, _t} = Workers.create(%{provider: "fake"})

      {:ok, _old} =
        Workers.ready(old, %{"memory_budget" => 8_000, "harness" => %{"aliases" => ~w(opus)}})

      offered = Workers.offered(nil)
      assert offered.efforts == []
      assert offered.aliases == ["opus"]
    end

    # What a worker sends is whatever it sent. A string where a list belongs used to raise for
    # aliases, which took down every page that asks what is offered.
    test "a report that is not a list of strings is read as less, never raised on" do
      {:ok, one, _t1} = Workers.create(%{provider: "fake"})
      {:ok, two, _t2} = Workers.create(%{provider: "fake"})

      {:ok, _one} =
        Workers.ready(one, %{
          "memory_budget" => 8_000,
          "harness" => %{"efforts" => "high", "aliases" => "opus"}
        })

      {:ok, _two} =
        Workers.ready(two, %{
          "memory_budget" => 8_000,
          "harness" => %{"efforts" => ["high", 3, nil, "", "<b>x</b>"], "aliases" => ["", "opus"]}
        })

      offered = Workers.offered(nil)
      assert offered.efforts == ["high", "<b>x</b>"]
      assert offered.aliases == ["opus"]
    end

    # **The models are the accounts', not the machines'.** A machine holds no credential, so
    # which models may be called is read from the credentials in the project's pool — the set a
    # job there will actually run under (`docs/design/credentials.md` § Checked on save). What a
    # machine of an older release still says about models is ignored.
    test "the models are the project's pool's, and nobody else's" do
      {:ok, here} = register_owned!(project_attrs())
      {:ok, there} = register_owned!(project_attrs())
      owner = Forge.AccountsFixtures.user_fixture()

      pool!(here, credential_fixture(owner, models: [model("a"), model("shared")]))
      pool!(here, credential_fixture(owner, models: [model("shared"), model("b")]))
      pool!(there, credential_fixture(owner, models: [model("elsewhere")]))

      revoked = pool!(here, credential_fixture(owner, models: [model("revoked")]))
      {:ok, _} = Forge.Credentials.revoke(owner, revoked.id)

      {:ok, old, _t} = Workers.create(%{provider: "fake"})

      {:ok, _old} =
        Workers.ready(old, %{
          "memory_budget" => 8_000,
          "harness" => %{"models" => [model("from-a-machine")]}
        })

      ids = Enum.map(Workers.offered(here.id).models, & &1.id)
      assert Enum.sort(ids) == ~w(a b shared)
    end

    test "no project, or a pool with nothing in it, offers no models" do
      {:ok, empty} = register_owned!(project_attrs())

      assert Workers.offered(nil).models == []
      assert Workers.offered(empty.id).models == []
    end

    # A provider is free to list a model with no label, and a row with no id at all. Neither is
    # a reason to drop what is usable: a missing label is not a missing model.
    test "a model with no id is skipped and one with no name keeps its id" do
      {:ok, project} = register_owned!(project_attrs())
      owner = Forge.AccountsFixtures.user_fixture()
      pool!(project, credential_fixture(owner, models: [%{"id" => "bare"}, %{"name" => "no id"}]))

      assert Workers.offered(project.id).models == [%{id: "bare", name: "bare"}]
    end
  end

  describe "ending a machine from its owner's row" do
    setup do
      user = Forge.AccountsFixtures.user_fixture()
      %{user: user}
    end

    defp owned_machine(user, attrs) do
      {:ok, worker, _token} =
        Workers.create(Map.merge(%{provider: "fake", user_id: user.id}, attrs))

      worker
    end

    test "a managed machine is destroyed at the provider and its jobs requeued", %{user: user} do
      worker = owned_machine(user, %{managed: true, provider_id: "fake-9"})
      job = running(worker, %{})

      assert {:ok, [requeued]} = Workers.retire_by_owner(user, worker.id)
      assert requeued.id == job.id

      assert_receive {:provider_destroy, "fake-9", _credential}
      assert Workers.get!(worker.id).status == :destroyed
      assert Forge.Jobs.get!(job.id).status == :pending
    end

    # Forge forgets it, and the machine itself is the owner's to switch off: it was never made
    # through a driver, so nothing is asked of one.
    test "a permanent machine is forgotten, and no driver is asked", %{user: user} do
      worker = owned_machine(user, %{managed: false})
      job = running(worker, %{})

      assert {:ok, [_requeued]} = Workers.retire_by_owner(user, worker.id)

      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:provider_destroy, _id, _credential}
      assert Workers.get!(worker.id).status == :destroyed
      assert Forge.Jobs.get!(job.id).status == :pending
    end

    # The row is the platform's claim that nothing is billing, so it stays; and so do the jobs,
    # which the machine is still running — requeued beside it they would be run twice.
    test "a destroy the driver refuses keeps the row and the jobs where they are", %{user: user} do
      Provider.Fake.refuse_destroy({:fake, "the API is down"})
      worker = owned_machine(user, %{managed: true, provider_id: "fake-9"})
      job = running(worker, %{})

      assert {:error, {:fake, "the API is down"}} = Workers.retire_by_owner(user, worker.id)

      kept = Workers.get!(worker.id)
      assert kept.status != :destroyed
      assert kept.last_error =~ "the API is down"
      assert Forge.Jobs.get!(job.id).status == :running
    end

    # The id is off the wire (`identity.md` § Sequencing): somebody else's machine is not here,
    # exactly as a missing one is not, and nothing is asked of any driver.
    test "somebody else's machine is not found, and nothing happens to it", %{user: user} do
      theirs = owned_machine(Forge.AccountsFixtures.user_fixture(), %{provider_id: "fake-9"})
      job = running(theirs, %{})

      assert {:error, :not_found} = Workers.retire_by_owner(user, theirs.id)

      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:provider_destroy, _id, _credential}
      assert Workers.get!(theirs.id).status == :creating
      assert Forge.Jobs.get!(job.id).status == :running
    end

    test "one already destroyed, or no machine at all, is not found", %{user: user} do
      worker = owned_machine(user, %{managed: false})
      {:ok, _} = Workers.status(worker, :destroyed)

      assert {:error, :not_found} = Workers.retire_by_owner(user, worker.id)
      assert {:error, :not_found} = Workers.retire_by_owner(user, "not-a-uuid")
      assert {:error, :not_found} = Workers.retire_by_owner(user, nil)
    end

    # The channel is the registered process; this test stands in for it. A connection outlives
    # the row it was made for, and a retired machine still joined would otherwise go on
    # heartbeating into a row that says it is gone (`worker-channel.md` § Authentication).
    test "the channel of a machine that is gone is told to close", %{user: user} do
      worker = owned_machine(user, %{managed: false})
      :ok = Workers.connected(worker.id)

      assert {:ok, []} = Workers.retire_by_owner(user, worker.id)
      assert_receive {:retired, []}
    end

    # A retired permanent machine goes on running, so what it was running is named to its
    # channel, to cancel before it closes — or a requeued job runs there and again elsewhere.
    test "the channel is told which jobs to cancel", %{user: user} do
      worker = owned_machine(user, %{managed: false})
      job = running(worker, %{})
      :ok = Workers.connected(worker.id)

      assert {:ok, [_]} = Workers.retire_by_owner(user, worker.id)
      assert_receive {:retired, [job_id]}
      assert job_id == job.id
    end

    test "and so is one retired by force, or whose provider is gone" do
      Provider.Fake.refuse_destroy({:fake, "nope"})

      {:ok, forced, _token} = Workers.create(%{provider: "fake", provider_id: "fake-1"})
      :ok = Workers.connected(forced.id)
      assert :ok = Workers.destroy(forced, force: true)
      assert_receive {:retired, _jobs}

      {:ok, departed, _token} = Workers.create(%{provider: "departed", provider_id: "srv-1"})
      Registry.unregister(Forge.Workers.Registry, forced.id)
      :ok = Workers.connected(departed.id)
      assert :ok = Workers.destroy(departed)
      assert_receive {:retired, _jobs}
    end

    test "a refused destroy leaves the channel open" do
      Provider.Fake.refuse_destroy({:fake, "nope"})
      {:ok, worker, _token} = Workers.create(%{provider: "fake", provider_id: "fake-1"})
      :ok = Workers.connected(worker.id)

      assert {:error, _reason} = Workers.destroy(worker)
      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:retired, _jobs}
    end

    # A `ready` in flight when the row changed, or on a join made before it did, must not bring
    # the row back: `readiness/1` would make it idle, and idle is assignable.
    # Each of these decides from a row read earlier — the channel's, the scheduler's — and a
    # retire can commit in between. Written from that stale read, the row came back: assignable,
    # its token valid, a Retire undone. So each re-reads the row under a lock, and the struct it
    # is handed says nothing about whether the row is destroyed.
    test "a stale read does not bring a destroyed row back", %{user: user} do
      stale = owned_machine(user, %{managed: false})
      {:ok, _} = Workers.status(stale, :destroyed)
      assert stale.status == :creating

      assert {:ok, _} = Workers.ready(stale, %{"memory_budget" => 8_000})
      assert Workers.get!(stale.id).status == :destroyed

      assert {:ok, _} = Workers.busy(stale)
      assert Workers.get!(stale.id).status == :destroyed

      assert :ok = Workers.release(stale.id)
      assert Workers.get!(stale.id).status == :destroyed
    end

    # A job ending on a machine that is already idle is not the start of its idle period: the
    # clock that destroys it keeps the time it already had, or every ended job would buy another.
    test "a job ending on an idle machine does not restart its clock", %{user: user} do
      worker = owned_machine(user, %{managed: true})
      long_ago = DateTime.add(DateTime.utc_now(:second), -600)
      {:ok, _} = Workers.update(worker, %{status: :idle, idle_since: long_ago})

      assert :ok = Workers.release(worker.id)
      assert Workers.get!(worker.id).idle_since == long_ago
    end

    # **A create can take a while, and the Destroy button is on the page the whole time.** Retired
    # in between, the row said destroyed with nothing to release; the machine then arrived for a
    # row no sweep looks at, and billed with nobody watching.
    test "a machine made for a row retired while it was being made is given straight back" do
      %{user: user, project: project} = with_template()

      Provider.Fake.during_create(fn opts ->
        {:ok, []} = Workers.retire_by_owner(user, opts.worker_id)
      end)

      assert {:error, :at_capacity} = Workers.create_machine(demand(project_id: project.id))

      assert_receive {:provider_create, %{worker_id: worker_id}}
      provider_id = "fake-" <> worker_id
      assert_receive {:provider_destroy, ^provider_id, _credential}

      # Recorded on the row all the same, so the history says which machine it was.
      gone = Workers.get!(worker_id)
      assert {gone.status, gone.provider_id} == {:destroyed, provider_id}
    end
  end

  describe "joining: what is speaking, and whether the platform will talk to it" do
    setup do
      user = Forge.AccountsFixtures.user_fixture()
      {:ok, project} = Forge.Projects.register(project_attrs(), user)
      %{user: user, project: project}
    end

    defp too_new, do: ForgeCore.WorkerProtocol.current() + 1

    test "a protocol it accepts is recorded with the release and the build" do
      {:ok, worker, _token} = Workers.create(%{provider: "fake"})
      current = ForgeCore.WorkerProtocol.current()

      assert :ok =
               Workers.admit(worker.id, %{
                 "protocol" => current,
                 "release" => "0.2.1 (8rh57whmgk6m)",
                 "build" => "8rh57whmgk6m"
               })

      joined = Workers.get!(worker.id)

      assert {joined.protocol, joined.release, joined.build} ==
               {current, "0.2.1 (8rh57whmgk6m)", "8rh57whmgk6m"}
    end

    # Every release before the field is protocol 0. It was accepted while the floor was 0, so that
    # shipping the check turned nobody away; the floor is 4 from 0.7.0, and 0 is refused like any
    # protocol below it — and still written down, so the page can say why.
    test "a worker that says nothing is protocol 0, and is refused" do
      {:ok, worker, _token} = Workers.create(%{provider: "fake", managed: false})

      assert {:error, {:protocol, 0}} = Workers.admit(worker.id, %{})
      assert Workers.get!(worker.id).protocol == 0
    end

    test "a destroyed row is refused, whatever it speaks" do
      {:ok, worker, _token} = Workers.create(%{provider: "fake"})
      {:ok, _} = Workers.status(worker, :destroyed)

      assert {:error, :destroyed} =
               Workers.admit(worker.id, %{"protocol" => ForgeCore.WorkerProtocol.current()})
    end

    # It bills by the hour and can never take work, so it goes at once, what it was running goes
    # back on the queue, and its template learns what the image it was made from speaks.
    test "a managed machine it will not talk to is destroyed, and its template learns", context do
      %{user: user, project: project} = context
      template = assigned(user, project, %{image: "snapshot-1"})
      worker = managed_from(template, provider_id: "fake-3")
      job = running(worker, %{})

      assert {:error, {:protocol, protocol}} =
               Workers.admit(worker.id, %{"protocol" => too_new(), "release" => "9.9.9"})

      assert protocol == too_new()
      assert_receive {:provider_destroy, "fake-3", _credential}

      refused = Workers.get!(worker.id)
      assert refused.status == :destroyed
      assert {refused.protocol, refused.release} == {too_new(), "9.9.9"}
      assert Forge.Jobs.get!(job.id).status == :pending
      assert reloaded(template).image_protocol == too_new()

      # And the job's timeline says why it came back.
      assert Enum.any?(
               Forge.Events.for_job(job.id),
               &(&1.type == "job.interrupted" and &1.payload["reason"] == "worker_refused")
             )
    end

    # The refusal is still the answer when the driver will not let the machine go: the row keeps
    # the driver's words, as any refused destroy does, and the jobs stay where they are running.
    test "a machine refused whose destroy is refused too is still refused", context do
      %{user: user, project: project} = context
      Provider.Fake.refuse_destroy({:fake, "the API is down"})
      template = assigned(user, project, %{image: "snapshot-1"})
      worker = managed_from(template, provider_id: "fake-4")
      job = running(worker, %{})

      assert {:error, {:protocol, _}} = Workers.admit(worker.id, %{"protocol" => too_new()})

      kept = Workers.get!(worker.id)
      assert kept.status != :destroyed
      assert kept.last_error =~ "the API is down"
      assert Forge.Jobs.get!(job.id).status == :running
    end

    # A template moved onto a new snapshot while the refused machine was booting is not the one
    # that was refused.
    test "a template that has moved to another image learns nothing", context do
      %{user: user, project: project} = context
      template = assigned(user, project, %{image: "snapshot-1"})
      worker = managed_from(template)

      {:ok, template} =
        Provisioning.update_template(user, template.id, %{image: "snapshot-2"})

      assert {:error, {:protocol, _}} = Workers.admit(worker.id, %{"protocol" => too_new()})
      assert reloaded(template).image_protocol == nil
    end

    # Null matches null: a template naming no image boots the driver's default, which is what
    # its machine was made from.
    test "a template naming no image learns about the default it boots", context do
      %{user: user, project: project} = context
      template = assigned(user, project, %{})
      worker = managed_from(template)

      assert {:error, {:protocol, _}} = Workers.admit(worker.id, %{"protocol" => too_new()})
      assert reloaded(template).image_protocol == too_new()
    end

    # Not the platform's to power off. The row stays, and says why.
    test "a permanent machine it will not talk to keeps its row" do
      {:ok, worker, _token} = Workers.create(%{provider: "fake", managed: false})
      {:ok, worker} = Workers.ready(worker, %{"memory_budget" => 8_000})

      assert {:error, {:protocol, _}} = Workers.admit(worker.id, %{"protocol" => too_new()})

      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:provider_destroy, _id, _credential}
      kept = Workers.get!(worker.id)
      assert kept.status == worker.status
      assert kept.protocol == too_new()
    end

    # The first join of a machine made from an image says what that image speaks, accepted or not:
    # an unlabelled snapshot is known from then on, and stops being probed one machine at a time.
    test "a first join that is accepted teaches the template what its image speaks", context do
      %{user: user, project: project} = context
      template = assigned(user, project, %{image: "snapshot-1"})
      worker = managed_from(template)
      current = ForgeCore.WorkerProtocol.current()

      assert :ok = Workers.admit(worker.id, %{"protocol" => current, "build" => "8rh57whmgk6m"})

      learnt = reloaded(template)
      assert {learnt.image_protocol, learnt.image_build} == {current, "8rh57whmgk6m"}
    end

    # A later join may be a release `bin/worker-update` put there, or a copy of the machine's
    # token: neither says anything about the image, and the second could otherwise stop the
    # template making anything at all.
    test "a machine that has joined before teaches nothing", context do
      %{user: user, project: project} = context
      template = assigned(user, project, %{image: "snapshot-1"})
      worker = managed_from(template)
      {:ok, _} = Workers.touch(worker)

      assert {:error, {:protocol, _}} = Workers.admit(worker.id, %{"protocol" => too_new()})
      assert reloaded(template).image_protocol == nil
    end

    # A refused machine that keeps knocking is still not one the platform can hear from, and its
    # jobs have to reach the unreachable sweep's timeout like any other's.
    test "a refused join is not a sign of life" do
      {:ok, worker, _token} = Workers.create(%{provider: "fake", managed: false})
      long_ago = DateTime.add(DateTime.utc_now(:second), -600)
      {:ok, _} = Workers.update(worker, %{last_seen_at: long_ago})

      assert {:error, _} = Workers.admit(worker.id, %{"protocol" => too_new()})
      assert Workers.get!(worker.id).last_seen_at == long_ago
    end

    test "a protocol that is not a whole number is refused and not recorded", context do
      %{user: user, project: project} = context
      current = ForgeCore.WorkerProtocol.current()
      template = user |> assigned(project, %{image: "snapshot-1"}) |> labelled(current)
      worker = managed_from(template)

      for nonsense <- ["1", 1.0, -1, %{}, 3_000_000_000] do
        assert {:error, {:protocol, nil}} = Workers.admit(worker.id, %{"protocol" => nonsense}),
               inspect(nonsense)

        # Destroyed by the first, refused as destroyed after it.
        break_if_destroyed(worker)
      end

      assert Workers.get!(worker.id).protocol == nil
      # Nothing it could have been learnt from, so what the template knew stands.
      assert reloaded(template).image_protocol == current
    end

    test "what is not text is not kept, and text is kept to what the column holds" do
      {:ok, worker, _token} = Workers.create(%{provider: "fake", managed: false})

      assert :ok =
               Workers.admit(worker.id, %{
                 "protocol" => ForgeCore.WorkerProtocol.current(),
                 "release" => %{"no" => 1},
                 "build" => 12
               })

      assert {Workers.get!(worker.id).release, Workers.get!(worker.id).build} == {nil, nil}

      assert :ok = Workers.admit(worker.id, speaking(%{"release" => String.duplicate("r", 400)}))
      assert String.length(Workers.get!(worker.id).release) == 255

      # The column counts code points. An accent written as its own code point is one grapheme
      # and two of them, so a cut by graphemes left 400 code points for a column of 255, and the
      # write — and with it the join — failed.
      assert :ok =
               Workers.admit(
                 worker.id,
                 speaking(%{"release" => String.duplicate("e\u0301", 200)})
               )

      assert length(String.codepoints(Workers.get!(worker.id).release)) == 255

      # NUL is not text Postgres will store, and bytes that are not UTF-8 are not text at all.
      assert :ok =
               Workers.admit(
                 worker.id,
                 speaking(%{"release" => "0.2.1\0x", "build" => <<255, 0>>})
               )

      assert {Workers.get!(worker.id).release, Workers.get!(worker.id).build} == {"0.2.1x", nil}
    end
  end

  # A row a refusal has already destroyed is refused as destroyed from then on, which is the next
  # guard rather than the one the loop above is about — so it is put back.
  defp break_if_destroyed(worker) do
    {:ok, _} = Workers.update(Workers.get!(worker.id), %{status: :idle})
    :ok
  end

  defp managed_from(template, attrs \\ []) do
    {:ok, worker, _token} =
      Workers.create(
        template
        |> Provisioning.Template.worker_attrs()
        |> Map.merge(%{managed: true})
        |> Map.merge(Map.new(attrs))
      )

    worker
  end

  describe "a template whose image speaks the wrong protocol" do
    setup do
      user = Forge.AccountsFixtures.user_fixture()
      {:ok, project} = Forge.Projects.register(project_attrs(), user)
      %{user: user, project: project}
    end

    defp labelled(template, protocol) do
      template |> Ecto.Changeset.change(image_protocol: protocol) |> Forge.Repo.update!()
    end

    # Refused before the driver is asked: no request, no row, and the template's failure, which
    # takes it out of service after three passes like a credential it may not spend.
    test "makes nothing, and says why on the template", context do
      %{user: user, project: project} = context
      template = user |> assigned(project, %{image: "snapshot-1"}) |> labelled(too_new())

      assert {:error, {:create_failed, {:image, message}}} =
               Workers.create_machine(demand(project_id: project.id))

      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:provider_create, _opts}
      assert Workers.list() == []
      assert message =~ "protocol #{too_new()}"
      assert reloaded(template).failures == 1
      assert reloaded(template).last_error == message
    end

    test "one it accepts makes machines as ever", context do
      %{user: user, project: project} = context

      user
      |> assigned(project, %{image: "snapshot-1"})
      |> labelled(ForgeCore.WorkerProtocol.current())

      assert {:error, :creating} = Workers.create_machine(demand(project_id: project.id))
      assert_receive {:provider_create, %{image: "snapshot-1"}}
    end

    # Unknown, not compatible — and still made: the join decides, and a refusal teaches.
    test "an unlabelled one is made, with a warning", context do
      %{user: user, project: project} = context
      assigned(user, project, %{image: "snapshot-1"})

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, :creating} = Workers.create_machine(demand(project_id: project.id))
        end)

      assert_receive {:provider_create, %{image: "snapshot-1"}}
      assert log =~ "carries no protocol label"
    end

    test "a probe that joins lifts the rule, and machines are made again", context do
      %{user: user, project: project} = context
      assigned(user, project, %{image: "snapshot-1", max_workers: 5})

      assert {:error, :creating} = Workers.create_machine(demand(project_id: project.id))
      assert_receive {:provider_create, %{worker_id: probe}}
      assert {:error, :at_capacity} = Workers.create_machine(demand(project_id: project.id))

      :ok = Workers.admit(probe, %{"protocol" => ForgeCore.WorkerProtocol.current()})

      assert {:error, :creating} = Workers.create_machine(demand(project_id: project.id))
      assert_receive {:provider_create, _opts}
    end

    # A probe that never joined — swept at the timeout, or retired by hand — taught nothing, and
    # the next machine is the next probe rather than none at all.
    test "a probe that is gone without joining is replaced by another", context do
      %{user: user, project: project} = context
      assigned(user, project, %{image: "snapshot-1", max_workers: 5})

      assert {:error, :creating} = Workers.create_machine(demand(project_id: project.id))
      assert_receive {:provider_create, %{worker_id: probe}}
      {:ok, _} = Workers.status(Workers.get!(probe), :destroyed)

      assert {:error, :creating} = Workers.create_machine(demand(project_id: project.id))
      assert_receive {:provider_create, _opts}
    end

    # The probe is of an image, not of a template: machines still running from the snapshot the
    # template named before are no reason to hold back the first machine from the new one.
    test "machines from the image before are not a probe of this one", context do
      %{user: user, project: project} = context
      template = assigned(user, project, %{image: "snapshot-1", max_workers: 5})
      _running = managed_from(template)

      {:ok, _} = Provisioning.update_template(user, template.id, %{image: "snapshot-2"})

      assert {:error, :creating} = Workers.create_machine(demand(project_id: project.id))
      assert_receive {:provider_create, %{image: "snapshot-2"}}
    end

    # It boots the driver's default, this host's own, and every Hetzner template names one.
    test "a template naming no image is not probed", context do
      %{user: user, project: project} = context
      assigned(user, project, %{max_workers: 5})

      assert {:error, :creating} = Workers.create_machine(demand(project_id: project.id))
      assert {:error, :creating} = Workers.create_machine(demand(project_id: project.id))
    end

    test "a template naming no image is not warned about", context do
      %{user: user, project: project} = context
      assigned(user, project, %{})

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, :creating} = Workers.create_machine(demand(project_id: project.id))
        end)

      refute log =~ "carries no protocol label"
    end

    # **The cycle the learning exists for**: an unlabelled snapshot that cannot work costs one
    # machine, not one per sweep and not one per job. The first machine is a probe, and nothing
    # more is made from the image until it has joined; refused, it is destroyed, the template
    # learns, and the next demand makes nothing.
    test "at most one machine is ever made from a bad snapshot", context do
      %{user: user, project: project} = context
      template = assigned(user, project, %{image: "snapshot-1", max_workers: 5})

      assert {:error, :creating} = Workers.create_machine(demand(project_id: project.id))
      assert_receive {:provider_create, %{worker_id: worker_id}}

      # A second job that does not fit the first machine waits for the probe rather than making
      # another from an image nobody has heard speak.
      assert {:error, :at_capacity} = Workers.create_machine(demand(project_id: project.id))
      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:provider_create, _opts}

      assert {:error, {:protocol, _}} = Workers.admit(worker_id, %{"protocol" => too_new()})
      assert_receive {:provider_destroy, _id, _credential}

      for _pass <- 1..3 do
        assert {:error, _refused} = Workers.create_machine(demand(project_id: project.id))
      end

      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:provider_create, _opts}
      assert [%{status: :destroyed}] = Workers.list()
      assert Provisioning.disabled?(reloaded(template))
    end
  end

  # A template naming the mark instead of a snapshot: what it is made from is resolved against the
  # driver's listing at every create (`docs/design/provisioning.md` § Where a machine comes from).
  describe "a template that follows the latest mark" do
    setup do
      user = Forge.AccountsFixtures.user_fixture()
      {:ok, project} = Forge.Projects.register(project_attrs(), user)
      on_exit(&Provider.Fake.allow/0)
      %{user: user, project: project}
    end

    defp marking(id, attrs \\ %{}) do
      Provider.Fake.listing([
        %{id: "snap-other", name: "other", build: nil, protocol: nil},
        Enum.into(attrs, %{id: id, name: id, current: true})
      ])
    end

    # **The acceptance criterion the resolution exists for.** A machine is made from the snapshot
    # that carries the mark, and its own row records that concrete id — never the word, which is
    # not something a provider can boot and not what its console shows.
    test "a machine is made from the snapshot that carries the mark", context do
      %{user: user, project: project} = context
      template = assigned(user, project, %{image: "latest"})
      marking("snap-99")

      assert {:error, :creating} = Workers.create_machine(demand(project_id: project.id))
      assert_receive {:provider_create, %{image: "snap-99"}}
      assert [%{image: "snap-99"}] = Workers.list()
      assert reloaded(template).resolved_image == "snap-99"
    end

    # Resolved fresh each time: a build between two passes moves the mark, and the next machine
    # comes from the new snapshot with no edit to the template.
    test "a build between two passes moves what the next machine comes from", context do
      %{user: user, project: project} = context
      template = assigned(user, project, %{image: "latest", max_workers: 2})

      marking("snap-1")
      assert {:error, :creating} = Workers.create_machine(demand(project_id: project.id))
      assert_receive {:provider_create, %{worker_id: first, image: "snap-1"}}
      assert reloaded(template).resolved_image == "snap-1"

      # The first machine joins, so the second is not held back as a probe of an unknown image.
      :ok = Workers.admit(first, %{"protocol" => ForgeCore.WorkerProtocol.current()})

      marking("snap-2")
      assert {:error, :creating} = Workers.create_machine(demand(project_id: project.id))
      assert_receive {:provider_create, %{image: "snap-2"}}
      assert reloaded(template).resolved_image == "snap-2"

      assert Workers.list() |> Enum.map(& &1.image) |> Enum.sort() == ["snap-1", "snap-2"]
    end

    # Nothing marked is the template's failure the way a credential it may not spend is: no
    # request, no row, the words on the page, and out of service after three passes. **The last
    # snapshot it resolved to is not a fallback** — the mark means whichever snapshot carries it
    # now, and one somebody removed is not an answer the platform may invent.
    test "nothing marked makes nothing and says why", context do
      %{user: user, project: project} = context
      template = assigned(user, project, %{image: "latest", resolved_image: "snap-stale"})
      Provider.Fake.listing([%{id: "snap-1", name: "one", build: nil, protocol: nil}])

      assert {:error, {:create_failed, {:image, "no snapshot carries the latest mark"}}} =
               Workers.create_machine(demand(project_id: project.id))

      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:provider_create, _opts}
      assert Workers.list() == []
      assert reloaded(template).failures == 1
      assert reloaded(template).last_error == "no snapshot carries the latest mark"
    end

    test "a listing that cannot be read makes nothing and says why", context do
      %{user: user, project: project} = context
      template = assigned(user, project, %{image: "latest"})
      Provider.Fake.refuse_images("token revoked")

      assert {:error, {:create_failed, {:image, message}}} =
               Workers.create_machine(demand(project_id: project.id))

      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:provider_create, _opts}
      assert message == "its images could not be read: token revoked"
      assert reloaded(template).failures == 1
    end

    # A template naming a snapshot is not asked about: it already knows, and a catalogue call per
    # create for every template would be a request per scheduling pass per template.
    test "a template naming a snapshot asks the driver nothing", context do
      %{user: user, project: project} = context
      assigned(user, project, %{image: "snap-1"})

      assert {:error, :creating} = Workers.create_machine(demand(project_id: project.id))
      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:provider_images, _credential}
    end

    # **The two mechanisms the resolved column exists to keep alive.** A machine from a template
    # naming the mark teaches it the protocol of the snapshot it was made from, and its reaching
    # `ready` clears the failure counter — both keyed on `resolved_image`, because `workers.image`
    # is concrete and `image` is the word.
    test "its machine teaches it and clears its failures", context do
      %{user: user, project: project} = context
      template = assigned(user, project, %{image: "latest"})
      marking("snap-99")

      for _ <- 1..(Provisioning.failure_limit() - 1),
          do: Provisioning.failed(template.id, "an earlier pass")

      assert {:error, :creating} = Workers.create_machine(demand(project_id: project.id))
      assert_receive {:provider_create, %{worker_id: id}}

      :ok = Workers.admit(id, %{"protocol" => ForgeCore.WorkerProtocol.current()})
      assert reloaded(template).image_protocol == ForgeCore.WorkerProtocol.current()

      {:ok, _ready} = Workers.ready(Workers.get!(id), %{})
      assert reloaded(template).failures == 0
    end

    # The probe is of the resolved snapshot: a known-bad one costs one machine, as it does for a
    # template naming an id.
    test "the first machine from a newly marked snapshot is its probe", context do
      %{user: user, project: project} = context
      assigned(user, project, %{image: "latest", max_workers: 5})
      marking("snap-99")

      assert {:error, :creating} = Workers.create_machine(demand(project_id: project.id))
      assert_receive {:provider_create, _opts}
      assert {:error, :at_capacity} = Workers.create_machine(demand(project_id: project.id))
      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:provider_create, _opts}
    end

    # A snapshot the catalogue says speaks a protocol this platform refuses is refused before
    # anything is paid for, the resolution having just read the label off it.
    test "a marked snapshot this platform cannot talk to is refused", context do
      %{user: user, project: project} = context
      template = assigned(user, project, %{image: "latest"})
      marking("snap-99", %{protocol: ForgeCore.WorkerProtocol.current() + 1})

      assert {:error, {:create_failed, {:image, message}}} =
               Workers.create_machine(demand(project_id: project.id))

      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:provider_create, _opts}
      assert message =~ "protocol #{ForgeCore.WorkerProtocol.current() + 1}"
      assert reloaded(template).resolved_image == "snap-99"
    end

    # **The whole point of the mark, and the one case it did not work in.** A template whose last
    # resolution landed on a snapshot speaking an older protocol was filtered out of every demand
    # needing the newer one, so the create attempt that would have resolved it onto the newly
    # marked snapshot never ran, and the row stayed on the old snapshot for ever. Raising the
    # protocol is *why* an operator builds an image.
    test "a build that raises the protocol is followed without an edit", context do
      %{user: user, project: project} = context
      current = ForgeCore.WorkerProtocol.current()

      template =
        assigned(user, project, %{
          image: "latest",
          resolved_image: "snap-old",
          image_protocol: current - 1
        })

      marking("snap-new", %{protocol: current})

      assert {:error, :creating} =
               Workers.create_machine(
                 demand(project_id: project.id)
                 |> Map.put(:protocol, current)
               )

      assert_receive {:provider_create, %{image: "snap-new"}}
      assert reloaded(template).resolved_image == "snap-new"
      assert reloaded(template).image_protocol == current
    end

    # The stored protocol does not refuse the create either: a row saying `current + 1` is about the
    # snapshot before, and the one just resolved speaks something this platform accepts.
    test "a stale stored protocol does not refuse the create", context do
      %{user: user, project: project} = context
      too_new = ForgeCore.WorkerProtocol.current() + 1

      template =
        assigned(user, project, %{
          image: "latest",
          resolved_image: "snap-old",
          image_protocol: too_new
        })

      marking("snap-new", %{protocol: ForgeCore.WorkerProtocol.current()})

      assert {:error, :creating} = Workers.create_machine(demand(project_id: project.id))
      assert_receive {:provider_create, %{image: "snap-new"}}
      assert reloaded(template).failures == 0
    end

    # **A machine that could not take the job it was made for.** `speaks/1` asks whether this
    # platform can talk to the resolved snapshot at all, and a snapshot speaking one less than
    # current is perfectly acceptable to it — so nothing refused it for a job needing current, and
    # the pass made a machine, then another up to `max_workers`, then answered `at_capacity` for
    # ever. The job's own protocol has to be asked of what was resolved.
    test "a marked snapshot too old for the job makes nothing and bills nothing", context do
      %{user: user, project: project} = context
      current = ForgeCore.WorkerProtocol.current()
      needs_current = demand(project_id: project.id) |> Map.put(:protocol, current)

      # Stored protocol passes the gate; the snapshot the mark has moved to does not serve the job.
      template =
        assigned(user, project, %{
          image: "latest",
          resolved_image: "snap-old",
          image_protocol: current,
          max_workers: 2
        })

      marking("snap-older", %{protocol: current - 1})

      # **Not `{:no_template, _}`**, which is what sticks a ticket: the remedy is a build the
      # platform cannot see coming, so the job waits and the next pass after it tries again.
      for _pass <- 1..2 do
        assert {:error, {:image_too_old, ^current, has}} = Workers.create_machine(needs_current)
        assert has == current - 1
      end

      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:provider_create, _opts}
      assert Workers.list() == []

      # **Not the template's failure.** The recipe is not broken: the account has no new enough
      # snapshot marked yet, and a disabled template would not follow the build that fixes it.
      assert reloaded(template).failures == 0
      assert reloaded(template).last_error == nil

      # It did resolve, so the next build is followed with no edit.
      assert reloaded(template).resolved_image == "snap-older"
    end

    # **A waiting job is offered every pass, so the resolution behind it is rate-limited.** Asking
    # on each attempt sent one listing per pass per waiting job — 1800 an hour at the default two
    # seconds against an account whose published limit is 3600 — and the 429 comes back as this
    # template's failure and disables it. Only where the answer can only be a refusal: the branch
    # that is going to make a machine asks every time, which the tests above pin.
    test "a refusal it can only repeat does not ask the provider again", context do
      %{user: user, project: project} = context
      current = ForgeCore.WorkerProtocol.current()
      needs_current = demand(project_id: project.id) |> Map.put(:protocol, current)

      assigned(user, project, %{
        image: "latest",
        resolved_image: "snap-old",
        image_protocol: current,
        max_workers: 2
      })

      marking("snap-older", %{protocol: current - 1})

      assert {:error, {:image_too_old, _need, _has}} = Workers.create_machine(needs_current)
      assert_receive {:provider_images, _credential}

      for _pass <- 1..3 do
        assert {:error, {:image_too_old, _need, _has}} = Workers.create_machine(needs_current)
      end

      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:provider_images, _credential}
    end

    # And it does ask again once the interval has passed, which is what makes the build land.
    test "it asks again when the interval has passed", context do
      %{user: user, project: project} = context
      current = ForgeCore.WorkerProtocol.current()
      needs_current = demand(project_id: project.id) |> Map.put(:protocol, current)
      previous = ForgeTest.Config.get_env(:forge, Provisioning, [])
      on_exit(fn -> ForgeTest.Config.put(:forge, Provisioning, previous) end)
      ForgeTest.Config.put(:forge, Provisioning, Keyword.put(previous, :resolve_after_ms, 0))

      assigned(user, project, %{
        image: "latest",
        resolved_image: "snap-old",
        image_protocol: current,
        max_workers: 2
      })

      marking("snap-older", %{protocol: current - 1})
      assert {:error, {:image_too_old, _need, _has}} = Workers.create_machine(needs_current)
      assert_receive {:provider_images, _credential}

      # The operator builds an image, and nothing about the template is touched.
      marking("snap-new", %{protocol: current})

      assert {:error, :creating} = Workers.create_machine(needs_current)
      assert_receive {:provider_create, %{image: "snap-new"}}
    end

    # The same snapshot serves a job that asks for nothing newer, which is what keeps the refusal
    # about the job in hand rather than about the snapshot in general.
    test "the same snapshot still serves a job that asks for less", context do
      %{user: user, project: project} = context
      current = ForgeCore.WorkerProtocol.current()
      assigned(user, project, %{image: "latest"})
      marking("snap-older", %{protocol: current - 1})

      assert {:error, :creating} =
               Workers.create_machine(
                 demand(project_id: project.id)
                 |> Map.put(:protocol, current - 1)
               )

      assert_receive {:provider_create, %{image: "snap-older"}}
    end

    # **A catalogue call is a request to the provider, and the probe is what holds for minutes.**
    # Asked only after resolution, a template on the mark sent up to `max_workers` listings every
    # scheduling pass for the whole of a machine's boot, each discarded two lines later — and a
    # rate limit comes back as this template's failure and takes it out of service.
    test "a pass the probe will refuse spends no catalogue call", context do
      %{user: user, project: project} = context
      assigned(user, project, %{image: "latest", max_workers: 5})
      marking("snap-99")

      assert {:error, :creating} = Workers.create_machine(demand(project_id: project.id))
      assert_receive {:provider_images, _credential}
      assert_receive {:provider_create, _opts}

      assert {:error, :at_capacity} = Workers.create_machine(demand(project_id: project.id))
      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:provider_images, _credential}
    end

    # **The probe is asked again on what resolution wrote**, which is the half the pre-resolution
    # ask cannot answer: the mark moving onto a snapshot this template still has an unjoined
    # machine from. The template below is resolved to `snap-3`, which nothing is booting, so the
    # cheap ask passes — and the mark has moved back to `snap-2`, which one of its machines is
    # still booting from. Without the second ask that snapshot gets a second machine, which is the
    # thing the probe exists to prevent.
    test "a mark that moves back onto a snapshot still being probed is refused", context do
      %{user: user, project: project} = context

      following =
        assigned(user, project, %{image: "latest", resolved_image: "snap-3", max_workers: 5})

      _booting = managed_from(following, image: "snap-2")
      marking("snap-2")

      assert {:error, :at_capacity} = Workers.create_machine(demand(project_id: project.id))
      # to be converted: a refute_receive window, which the test does not drive
      refute_receive {:provider_create, _opts}
      assert reloaded(following).resolved_image == "snap-2"
    end

    # The warning names the snapshot it is about, which for a template on the mark is not what the
    # template names: logging the word `latest` tells the operator nothing about which image the
    # machine they are about to pay for came from.
    test "the unlabelled warning names the resolved snapshot", context do
      %{user: user, project: project} = context
      assigned(user, project, %{image: "latest"})
      marking("snap-99")

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, :creating} = Workers.create_machine(demand(project_id: project.id))
        end)

      assert log =~ "whose image snap-99 carries no protocol label"
      refute log =~ "whose image latest"
    end
  end

  describe "a machine's live figures" do
    # The test process stands in for the channel, which is the only process that may set the
    # value it registered.
    test "are what the channel last put, and only the figures the protocol names" do
      {:ok, worker, _token} = Workers.create(%{provider: "fake"})
      :ok = Workers.connected(worker.id)

      :ok =
        Workers.put_stats(worker.id, %{
          "cpu" => 12.5,
          "memory_used" => 1_000,
          "memory_total" => 4_000,
          "disk_used" => "full",
          "disk_total" => -1,
          "uptime" => 99
        })

      assert Workers.stats(worker.id) == %{cpu: 12.5, memory_used: 1_000, memory_total: 4_000}

      :ok = Workers.put_stats(worker.id, %{"cpu" => 50.0})
      assert Workers.stats(worker.id) == %{cpu: 50.0}
    end

    # What the page could not draw is not kept. A total of 1e-300 bytes, or 1e308 used, divided
    # the owner's whole workers page into an `ArithmeticError` for as long as the machine stayed
    # connected.
    test "only a percentage for CPU, and only whole bytes a machine could have" do
      {:ok, worker, _token} = Workers.create(%{provider: "fake"})
      :ok = Workers.connected(worker.id)

      :ok =
        Workers.put_stats(worker.id, %{
          "cpu" => 150.0,
          "memory_used" => 1.0e308,
          "memory_total" => 1.0e-300,
          "disk_used" => Bitwise.bsl(1, 61),
          "disk_total" => Bitwise.bsl(1, 60)
        })

      assert Workers.stats(worker.id) == %{disk_total: Bitwise.bsl(1, 60)}
    end

    # No table, no history: a machine that is not connected has no figures rather than old ones.
    # Why end to end: the registry drops an entry asynchronously and the test polls; to be converted.
    @tag tier: :e2e
    test "go with the channel, and touch nothing in the database" do
      {:ok, worker, _token} = Workers.create(%{provider: "fake"})
      test = self()

      channel =
        spawn(fn ->
          :ok = Workers.connected(worker.id)
          :ok = Workers.put_stats(worker.id, %{"cpu" => 1.0})
          send(test, :put)
          receive do: (:stop -> :ok)
        end)

      assert_receive :put
      assert Workers.stats(worker.id) == %{cpu: 1.0}
      assert Workers.get!(worker.id).last_seen_at == nil

      ref = Process.monitor(channel)
      send(channel, :stop)
      assert_receive {:DOWN, ^ref, :process, _pid, _reason}

      # The registry drops an entry when its process goes, which it is told asynchronously.
      wait_until(fn -> Workers.stats(worker.id) == nil end)
    end

    test "a machine that never connected has none" do
      {:ok, worker, _token} = Workers.create(%{provider: "fake"})
      assert Workers.stats(worker.id) == nil
    end
  end

  defp wait_until(fun, attempts \\ 100) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("condition not met in time")
      # to be converted: a sleep, which the test does not drive
      true -> Process.sleep(10) && wait_until(fun, attempts - 1)
    end
  end

  defp model(id), do: %{"id" => id, "name" => String.upcase(id)}

  # A job's three questions, with room to spare in whichever dimension a test is not about.
  # A demand is for a project, and the gate's own tests ask on behalf of `gate_project/0` unless
  # they say otherwise. `project_id: nil` is a demand naming none, which is its own case.
  defp demand(opts) do
    base = %{
      kind: Keyword.get(opts, :kind, :workflow),
      memory: Keyword.get(opts, :memory, 1),
      cores: Keyword.get(opts, :cores, 1)
    }

    case Keyword.fetch(opts, :project_id) do
      {:ok, nil} -> base
      {:ok, project_id} -> Map.put(base, :project_id, project_id)
      :error -> Map.put(base, :project_id, gate_project().id)
    end
  end

  # **Every machine a gate test makes serves a project**, because a job runs only on a machine
  # assigned to its own (`docs/design/identity.md` § Workers). One per test, made on first use and
  # kept in the test's process, so a test whose subject is memory or kinds need not name it.
  defp gate_project do
    case Process.get(:gate_project) do
      nil ->
        {:ok, project} = register_owned!(project_attrs())
        Process.put(:gate_project, project)
        project

      project ->
        project
    end
  end

  # Makes a worker unambiguously the oldest, since `inserted_at` is second-granular and two
  # rows written in one test are otherwise tied.
  defp age(worker) do
    worker
    |> Ecto.Changeset.change(%{inserted_at: DateTime.add(DateTime.utc_now(:second), -3600)})
    |> Forge.Repo.update!()
  end

  defp live_worker(report) do
    {:ok, worker, _token} = Workers.create(%{provider: "fake"})
    {:ok, worker} = Workers.ready(worker, report)
    :ok = Workers.connected(worker.id)
    serve!(worker, gate_project())
  end

  # A connected machine as the platform makes one: from `template`, carrying its id.
  defp managed_worker(template) do
    {:ok, worker, _token} =
      Workers.create(%{provider: "fake", managed: true, template_id: template.id})

    {:ok, worker} = Workers.ready(worker, %{"memory_budget" => 8_000, "cores" => 4})
    :ok = Workers.connected(worker.id)
    worker
  end

  # A job occupying part of a worker. `:running` rather than pending, because that is what
  # `promised/1` counts.
  defp running(worker, attrs) do
    job_fixture(%{status: :running, worker_id: worker.id})
    |> Ecto.Changeset.change(Map.new(attrs))
    |> Forge.Repo.update!()
  end

  # A join at the current protocol, for tests about the other fields: one that says none is
  # refused since the floor rose (`docs/design/worker-channel.md` § What needs a bump).
  defp speaking(payload), do: Map.put(payload, "protocol", ForgeCore.WorkerProtocol.current())
end
