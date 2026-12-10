defmodule Forge.Look.Setups.Snooze do
  @moduledoc """
  Snoozing in a person's own queue (`docs/design/ui.md` § Snoozing, ticket 106): the queue of
  `Forge.Look.Setups.Queue` for `member`, who has snoozed nothing, and the same project's queue for
  `rested`, who has snoozed the approval for an hour and the stuck ticket until they bring it back
  and has the rest awake, and `quiet`, who has snoozed everything that waits on them (the first for an
  hour, the rest until they bring them back), so that their queue is *End of queue* with nothing
  awake.

  Users: `member`, `rested`, `quiet`. Paths: `queue` (`member`'s first item), `end` (the end of the pass),
  `approval` and `stuck` (the items `rested` snoozed, opened from the Snoozed group), `ticket` (the
  stuck ticket's page, with the band for `rested` and the entry for `member`).

  Built on `Forge.Look.Setups.Queue`: git plumbing and recorded rows, no worker. The times are
  relative to the moment the setup is built, and the first of them is an hour on.
  """

  @behaviour Forge.Look.Setups

  import Forge.AccountsFixtures
  import Forge.ForgeFixtures, only: [join!: 3]

  alias Forge.Look.Setups
  alias Forge.{Operator, Projects, Queue}

  @impl true
  def build do
    built = Setups.Queue.build()
    member = built.users["member"]
    project = Projects.by_name("look-queue")
    rested = user_fixture()
    join!(project, rested, :admin)

    items = Queue.items(rested)
    approval = Enum.find(items, &(&1.kind == :approval))
    stuck = Enum.find(items, &(&1.kind == :stuck and is_nil(&1.ticket.held_at)))
    in_an_hour = DateTime.utc_now() |> DateTime.add(3600) |> DateTime.to_iso8601()

    {:ok, 1} = Operator.snooze(rested, approval.ref, "hour", in_an_hour)
    {:ok, 1} = Operator.snooze(rested, stuck.ref, "forever", nil)

    quiet = user_fixture()
    join!(project, quiet, :admin)

    quiet
    |> Queue.items()
    |> Enum.filter(&Queue.waiting?/1)
    |> Enum.uniq_by(& &1.ref)
    |> Enum.with_index()
    |> Enum.each(fn
      {item, 0} -> {:ok, 1} = Operator.snooze(quiet, item.ref, "hour", in_an_hour)
      {item, _} -> {:ok, 1} = Operator.snooze(quiet, item.ref, "forever", nil)
    end)

    %{
      users: %{"member" => member, "rested" => rested, "quiet" => quiet},
      paths:
        Map.merge(built.paths, %{
          "approval" => "/?item=approval-#{approval.ticket.id}",
          "stuck" => "/?item=stuck-#{stuck.ticket.id}",
          "ticket" => "/tickets/#{project.name}/#{stuck.ticket.number}"
        })
    }
  end
end
