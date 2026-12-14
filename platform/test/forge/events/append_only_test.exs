defmodule Forge.Events.AppendOnlyTest do
  @moduledoc """
  What the database keeps of the event log (`docs/design/storage.md` § Retention and archiving):
  no update of any event, no delete of a lifecycle event or of a harness type that is read after a
  job ends, one list of the types an archive may sweep (`forge_event_swept/1`), and a
  `thinking_tokens` notice that is never recorded. The archive's own sweep is in
  `Forge.Archiving.RunTest`.
  """

  use Forge.DataCase, tier: :integration

  import Forge.ForgeFixtures

  alias Forge.{Events, Jobs}

  @swept ~w(tool_use tool_result notice retry starting correction unknown malformed control)
  @kept ~w(text delivered started finished rate_limit memory)
  @lifecycle ~w(job.created job.finished job.started transition.taken approval.granted
                ticket.noted merge_queue.queued chat.message chat.turn step.accepted)

  defp record(job, type) do
    {:ok, event} =
      Events.append(type, {:job, job.id}, %{
        ticket_id: job.ticket_id,
        job_id: job.id,
        payload: %{"x" => 1}
      })

    event
  end

  defp harness(types), do: Enum.map(types, &"job.harness.#{&1}")

  defp swept?(type) do
    %{rows: [[swept]]} = Repo.query!("SELECT forge_event_swept($1)", [type])
    swept
  end

  describe "the database" do
    test "refuses to delete a lifecycle event or a kept harness type, and every update" do
      job = job_fixture(%{ticket: ticket_fixture()})

      for type <- @lifecycle ++ harness(@kept) do
        event = record(job, type)

        assert_raise Postgrex.Error, ~r/events is append-only/, fn ->
          Repo.delete!(event)
        end
      end

      event = record(job, "job.harness.tool_use")
      assert {:ok, _} = Repo.delete(event)

      # Every update is refused, of a swept type as of a kept one and of a lifecycle event.
      for type <- @lifecycle ++ harness(@kept ++ @swept) do
        event = record(job, type)

        assert_raise Postgrex.Error, ~r/events is append-only/, fn ->
          Repo.update!(Ecto.Changeset.change(event, payload: %{"tampered" => true}))
        end
      end
    end

    test "says which types are swept in one place" do
      for type <- harness(@swept), do: assert(swept?(type), type)
      for type <- harness(@kept) ++ @lifecycle, do: refute(swept?(type), type)
      refute swept?("job.harnessed")
    end
  end

  describe "a thinking_tokens notice" do
    setup do
      %{job: job_fixture()}
    end

    test "is refused, and no event or broadcast is made of it", %{job: job} do
      Events.subscribe_job(job.id)

      assert :ok =
               Jobs.record_harness_event(job.id, %{
                 type: "job.harness.notice",
                 payload: %{subtype: "thinking_tokens", raw: %{}}
               })

      assert [] = Events.for_job(job.id)
      refute_received {:job_event, _id, _event}
    end

    test "any other notice is recorded as it was", %{job: job} do
      assert :ok =
               Jobs.record_harness_event(job.id, %{
                 type: "job.harness.notice",
                 payload: %{subtype: "plugin_install"}
               })

      assert [%{type: "job.harness.notice", payload: %{"subtype" => "plugin_install"}}] =
               Events.for_job(job.id)
    end
  end
end
