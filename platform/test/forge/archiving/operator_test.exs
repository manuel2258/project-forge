defmodule Forge.Archiving.OperatorTest do
  @moduledoc """
  Who may unpack and what an unpack goes with (`docs/design/storage.md` § Retention and archiving):
  `Operator.unpack/2` is guarded as `restore/2` is, restoring a packed ticket unpacks it first by
  the same person, and a project chat is unpacked by any member of its project and no other chat is.
  """

  use Forge.DataCase, tier: :integration

  import Ecto.Query, only: [from: 2]
  import Forge.ForgeFixtures
  import Forge.GitFixtures

  alias Forge.{Archiving, Engine, Events, Jobs, Operator, Repo, Storage, Tickets}
  alias Forge.Archiving.Run
  alias Forge.Jobs.Job

  @text String.duplicate("a transcript line\n", 200)

  setup do
    {:ok, project} =
      register_owned!(%{
        name: "unpack-#{System.unique_integer([:positive])}",
        repo_path: seeded_repo()
      })

    funded!(project)
    admin = member_fixture(project, :admin)
    member = member_fixture(project, :member)
    outsider = member_fixture(project_fixture(), :admin)

    original = ForgeTest.Config.get_env(:forge, Forge.Jobs)
    ForgeTest.Config.put(:forge, Forge.Jobs, Keyword.put(original, :data_dir, tmp_dir("data")))
    on_exit(fn -> ForgeTest.Config.put(:forge, Forge.Jobs, original) end)

    {:ok, ticket} = Tickets.admit(project, %{title: "Persist scores"}, {:user, admin.id})

    %{project: project, ticket: ticket, admin: admin, member: member, outsider: outsider}
  end

  defp long_ago, do: DateTime.utc_now(:second) |> DateTime.add(-31 * 86_400)

  # The ticket cancelled thirty-one days ago with a transcript on it, then archived by a run.
  defp archived(ticket, admin) do
    {:ok, cancelled} = Engine.cancel(ticket, admin.id)

    cancelled
    |> Ecto.Changeset.change(closed_at: long_ago())
    |> Repo.update!()

    for job <- Jobs.for_ticket(ticket.id) do
      job |> Ecto.Changeset.change(finished_at: long_ago()) |> Repo.update!()
    end

    [job | _] = Jobs.for_ticket(ticket.id)
    key = Storage.Key.job(job.id, "transcript.jsonl")
    {:ok, info} = Storage.put(key, @text)
    artifact = artifact_fixture(%{ticket: ticket, name: "transcript.jsonl", kind: :blob})

    version_fixture(%{
      artifact: artifact,
      content: nil,
      blob_uri: Storage.uri(key),
      content_hash: info.hash
    })

    assert %{"archived" => 1} = Run.run(DateTime.utc_now())
    assert Archiving.packed?({:ticket, ticket.id})
    key
  end

  describe "unpack/2" do
    test "a member who may restore unpacks, and the ticket records who", %{
      ticket: ticket,
      admin: admin,
      member: member
    } do
      key = archived(ticket, admin)

      assert {:ok, %{restored: 1}} = Operator.unpack(Tickets.get!(ticket.id), member)
      assert {:ok, @text} = Storage.get(key)
      assert %{state: :unpacked} = Archiving.summary({:ticket, ticket.id})

      assert %{actor: %{"id" => id}} =
               Enum.find(Events.for_ticket(ticket.id), &(&1.type == "ticket.unpacked"))

      assert id == member.id
    end

    test "a person outside the project is refused and nothing is put back", %{
      ticket: ticket,
      admin: admin,
      outsider: outsider
    } do
      key = archived(ticket, admin)

      assert {:error, :forbidden} = Operator.unpack(Tickets.get!(ticket.id), outsider)
      assert Archiving.packed?({:ticket, ticket.id})
      assert {:error, {:packed, _at}} = Storage.get(key)
    end

    test "a ticket that was never archived says so", %{ticket: ticket, admin: admin} do
      assert {:error, :not_archived} = Operator.unpack(ticket, admin)
    end
  end

  describe "restoring" do
    test "a packed ticket is unpacked by the person who restores it", %{
      ticket: ticket,
      admin: admin
    } do
      key = archived(ticket, admin)

      assert {:ok, %{status: :stuck}} = Operator.restore(Tickets.get!(ticket.id), admin)
      assert {:ok, @text} = Storage.get(key)

      assert %{state: :unpacked, unpacked_by: %{"id" => id}} =
               Archiving.summary({:ticket, ticket.id})

      assert id == admin.id
    end

    test "a person who may not restore unpacks nothing", %{
      ticket: ticket,
      admin: admin,
      outsider: outsider
    } do
      archived(ticket, admin)

      assert {:error, :forbidden} = Operator.restore(Tickets.get!(ticket.id), outsider)
      assert Archiving.packed?({:ticket, ticket.id})
      assert Tickets.get!(ticket.id).status == :cancelled
    end

    test "a ticket that was never archived restores as it did", %{ticket: ticket, admin: admin} do
      {:ok, cancelled} = Engine.cancel(ticket, admin.id)
      assert {:ok, %{status: :stuck}} = Operator.restore(cancelled, admin)
      assert Archiving.summary({:ticket, ticket.id}) == nil
    end
  end

  describe "reopening" do
    # `Operator.transition/4` of a done ticket is a reopening, and unpacks first by the same
    # person; what the engine then does with the move is not what is asked here.
    test "a done ticket that is packed is unpacked by the person who moves it", ctx do
      %{ticket: ticket, admin: admin, member: member} = ctx
      key = archived(ticket, admin)
      Repo.update_all(from(t in Tickets.Ticket, where: t.id == ^ticket.id), set: [status: :done])

      _outcome = Operator.transition(Tickets.get!(ticket.id), member, ticket.state, jump: true)

      assert {:ok, @text} = Storage.get(key)

      assert %{state: :unpacked, unpacked_by: %{"id" => id}} =
               Archiving.summary({:ticket, ticket.id})

      assert id == member.id
    end

    test "a cancelled one is not: only a done ticket's reopening is an unpack", ctx do
      %{ticket: ticket, admin: admin, member: member} = ctx
      archived(ticket, admin)

      _outcome = Operator.transition(Tickets.get!(ticket.id), member, ticket.state, jump: true)

      assert Archiving.packed?({:ticket, ticket.id})
    end

    test "a person who may not move the ticket unpacks nothing", ctx do
      %{ticket: ticket, admin: admin, outsider: outsider} = ctx
      archived(ticket, admin)
      Repo.update_all(from(t in Tickets.Ticket, where: t.id == ^ticket.id), set: [status: :done])

      assert {:error, :forbidden} =
               Operator.transition(Tickets.get!(ticket.id), outsider, ticket.state, jump: true)

      assert Archiving.packed?({:ticket, ticket.id})
    end
  end

  describe "a reopening that is refused unpacks nothing" do
    setup %{ticket: ticket, admin: admin} do
      key = archived(ticket, admin)
      Repo.update_all(from(t in Tickets.Ticket, where: t.id == ^ticket.id), set: [status: :done])
      %{key: key, done: Tickets.get!(ticket.id)}
    end

    test "a request the engine refuses at the door", %{done: done, admin: admin} do
      assert {:error, {:unknown_state, "nowhere"}} = Operator.transition(done, admin, "nowhere")

      assert Archiving.packed?({:ticket, done.id})
      assert Events.for_ticket(done.id) |> Enum.all?(&(&1.type != "ticket.unpacked"))
    end

    test "a request that needs the approval it was not given unpacks nothing",
         %{done: done, admin: admin} do
      # `refining` to `planning` approves `refinement.md`: with `approving: false` the engine
      # refuses it, and `check_choose/3` is what tells `unpack_if_reopening/4` before it unpacks.
      {:ok, _version} =
        Forge.Artifacts.record_version(
          {:ticket, done.id},
          "refinement.md",
          :document,
          {:user, "x"},
          %{
            content: "# Refinement\n",
            parse: false
          }
        )

      assert {:error, {:decides_on_ticket, "planning"}} =
               Operator.transition(done, admin, "planning", approving: false)

      assert Archiving.packed?({:ticket, done.id})
      assert Events.for_ticket(done.id) |> Enum.all?(&(&1.type != "ticket.unpacked"))
    end

    test "a token that may decide and may not write tickets reopens and unpacks nothing",
         %{done: done, admin: admin} do
      {:ok, _secret, token} =
        Forge.Git.Tokens.issue(admin, name: "decider", git: :none, areas: %{decisions: :write})

      assert {:error, {:forbidden, {:tickets, :write}}} =
               Operator.transition(done, token, done.state, jump: true)

      assert Archiving.packed?({:ticket, done.id})
    end

    test "a token that may write tickets too reopens it, and is recorded as the one who unpacked",
         %{done: done, admin: admin, key: key} do
      {:ok, _secret, token} =
        Forge.Git.Tokens.issue(admin,
          name: "writer",
          git: :none,
          areas: %{decisions: :write, tickets: :write}
        )

      _outcome = Operator.transition(done, token, done.state, jump: true)

      assert {:ok, @text} = Storage.get(key)
      assert %{state: :unpacked} = Archiving.summary({:ticket, done.id})
    end
  end

  describe "unpack_chat/2" do
    setup %{project: project} do
      chat = chat_fixture(%{project: project, status: :finished})
      key = Storage.Key.job(chat.id, "transcript-chat.jsonl")
      {:ok, info} = Storage.put(key, @text)

      artifact =
        Repo.insert!(
          Forge.Artifacts.Artifact.changeset(%Forge.Artifacts.Artifact{}, %{
            job_id: chat.id,
            name: "transcript-chat.jsonl",
            kind: :blob
          })
        )

      version_fixture(%{
        artifact: artifact,
        content: nil,
        blob_uri: Storage.uri(key),
        content_hash: info.hash
      })

      Repo.insert!(%Events.Event{
        actor: %{"kind" => "system", "id" => nil},
        type: "chat.ended",
        job_id: chat.id,
        project_id: project.id,
        payload: %{"reason" => "closed"},
        inserted_at: long_ago()
      })

      chat |> Ecto.Changeset.change(finished_at: long_ago()) |> Repo.update!()
      assert %{"archived" => 1} = Run.run(DateTime.utc_now())
      %{chat: Jobs.get!(chat.id), chat_key: key}
    end

    test "any member of the project unpacks it, a person outside does not", %{
      chat: chat,
      chat_key: key,
      member: member,
      outsider: outsider
    } do
      assert {:error, :forbidden} = Operator.unpack_chat(chat, outsider)
      assert {:error, {:packed, _at}} = Storage.get(key)

      assert {:ok, %{restored: 1}} = Operator.unpack_chat(chat, member)
      assert {:ok, @text} = Storage.get(key)
    end

    test "a chat on a ticket is unpacked with the ticket, not alone", %{
      project: project,
      ticket: ticket,
      member: member
    } do
      chat = chat_fixture(%{project: project, ticket_id: ticket.id})
      assert %Job{kind: :chat} = chat
      assert {:error, :not_a_project_chat} = Operator.unpack_chat(chat, member)
    end
  end
end
