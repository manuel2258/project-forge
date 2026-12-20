defmodule Forge.Look.Setups.ReturnStart do
  @moduledoc """
  How the next attempt of an agent state begins, chosen where a person makes one
  (`docs/design/ui.md` § How a return starts): tickets stuck in `implementing` after an attempt that
  ran out of tokens — one whose context was large (`large`, 412k, which Auto compacts), one whose
  context was small (`small`, 96k, which Auto carries on as it is), and one that kept no session
  (`nosession`) — and the page of the attempt a person began by compacting the session (`began`).

  Users: `member`. Paths: `large`, `small`, `nosession`, `began` (that job's page).

  Built by the engine with a fake worker answering each job, because a start is decided by the
  engine from what the earlier attempt left. Made-up data only.
  """

  @behaviour Forge.Look.Setups

  import Forge.AccountsFixtures

  alias Forge.{Engine, FakeWorker, Jobs, Tickets}
  alias Forge.Look.Setups.Decision

  @workflow """
  version: 1
  initial: implementing
  states:
    implementing:
      prompt: agents/implement.md
      inputs: [ticket]
      produces: [implementation.md]
      budget: { turns: 150, tokens: 12M }
    review_ready: {}
  transitions:
    - { from: implementing, to: review_ready }
  limits:
    ticket_tokens: 100M
  """

  @impl true
  def build do
    member = user_fixture()
    project = Decision.project!("look-return-start", @workflow, member)
    worker = FakeWorker.connect()

    large = stuck!(project, member, worker, "Persist the high score table", 412_000)
    small = stuck!(project, member, worker, "Score flickers on resize", 96_000)
    bare = stuck!(project, member, worker, "Keep the table sorted", nil)
    {began, job} = began!(project, member, worker)

    %{
      users: %{"member" => member},
      paths: %{
        "large" => path(project, large),
        "small" => path(project, small),
        "nosession" => path(project, bare),
        "began" => path(project, began) <> "/jobs/#{job.id}"
      }
    }
  end

  defp path(project, ticket), do: "/tickets/#{project.name}/#{ticket.number}"

  # Admitted, run until it ran out of tokens, and so stuck; `context` is what its last call held,
  # nil for an attempt that left no session.
  defp stuck!(project, member, worker, title, context) do
    {:ok, ticket} = Tickets.admit(project, %{title: title}, {:user, member.id})
    [job] = ticket.id |> Jobs.for_ticket() |> Enum.filter(&(&1.status == :pending))
    assignment = FakeWorker.assign(job, worker)

    harness =
      if context,
        do: %{
          "session_id" => "sess-look",
          "session_blob" => assignment["store"]["session_prefix"] <> "1.jsonl",
          "version" => "2.1.284",
          "usage" => 12_000_000,
          "context_tokens" => context
        },
        else: %{"usage" => 12_000_000}

    {:ok, _job} = FakeWorker.finish(assignment, "max_budget", written: %{}, harness: harness)
    Tickets.get!(ticket.id)
  end

  # Run again, with the session compacted first: the second attempt, begun by a person.
  defp began!(project, member, worker) do
    ticket = stuck!(project, member, worker, "Bring the leaderboard back", 412_000)
    {:ok, ticket} = Engine.retry(ticket, member.id, start: "compact")
    job = ticket.id |> Jobs.for_ticket() |> Enum.find(&(&1.status == :pending))
    {ticket, job}
  end
end
