defmodule ForgeWeb.Operator.Ways do
  @moduledoc """
  **What a page that is not the ticket's own holds of a ticket, for the way forward**
  (`docs/design/ui.md` § The way forward, ticket 107): the inputs `ForgeWeb.WayForward.build/2`
  reads, read from the ticket and its project alone, so that the job page draws the same bar and
  sheet as the ticket's own pages, from the same facts.

  The ticket's page already holds all of it in its assigns and builds the map from them, so it does
  not call `read/2`; it calls `jumps/2`, which is the one reading of a ticket's jumps. A page that
  calls `read/2` holds no diff, so an approval it draws has no size, and no step: a job's page is
  not a conversation.
  """

  use ForgeWeb, :verified_routes

  alias Forge.{Artifacts, Engine, Tickets}
  alias ForgeCore.Workflow
  alias ForgeWeb.Components.TakeoverBand
  alias ForgeWeb.Operator.Decision

  @doc """
  The inputs of `ForgeWeb.WayForward.build/2` for `ticket` of `project`. A ticket whose pinned
  workflow cannot be read has `workflow: nil`, which has no ways.
  """
  @spec read(map(), map()) :: map()
  def read(project, ticket) do
    case Tickets.parsed_workflow(ticket) do
      {:ok, workflow} ->
        read(project, ticket, workflow)

      {:error, _errors} ->
        %{ticket: ticket, project: project, workflow: nil, ticket_path: address(project, ticket)}
    end
  end

  defp read(project, ticket, workflow) do
    %{
      ticket: ticket,
      workflow: workflow,
      project: project,
      decision: Decision.approval(project, ticket, nil),
      transitions: Engine.offered_transitions(ticket, workflow),
      jumps: jumps(ticket, workflow),
      retry: Engine.retryable?(ticket),
      extend: Forge.Jobs.Extensions.offer(ticket),
      room: Forge.Jobs.Extensions.cap_facts(ticket, workflow),
      starts: Forge.Jobs.Start.previews(ticket, workflow),
      human_state: human_state?(ticket, workflow),
      queue: Forge.MergeQueue.places(project.id)[ticket.id],
      questions: ticket.id |> Artifacts.open_questions() |> Enum.split_with(& &1.blocking),
      takeover: TakeoverBand.facts(ticket, project),
      moved: TakeoverBand.moved(ticket, project),
      hand_steps: if(ticket.takeover_id, do: TakeoverBand.steps(ticket, workflow), else: []),
      changeset: Artifacts.latest(ticket.id, Workflow.changeset_artifact()),
      ticket_path: address(project, ticket)
    }
  end

  @doc "Whether the ticket is open and resting in a state that waits on a person (a human state)."
  @spec human_state?(map(), map()) :: boolean()
  def human_state?(ticket, workflow) do
    ticket.status in Tickets.Ticket.open_statuses() and
      Workflow.State.human?(Workflow.state(workflow, ticket.state))
  end

  @doc """
  What the fold of other states lists: every state a jump reaches, with whether it merges and what
  the run it starts would find missing — the state's own job and each later one up to where a person
  decides (`Forge.Engine.jumps/2`, `Forge.Jobs.missing_inputs/3`). Read on a
  load, and not in a render.

  **The clause for a cancelled ticket is an equivalent mutant**: `ForgeWeb.WayForward` draws
  nothing for one whatever is read (`moves?/1` is false for it), so this only spares reading the
  repository for a page that will not draw the result.
  """
  @spec jumps(map(), map()) :: [map()]
  def jumps(%{status: :cancelled}, _workflow), do: []

  def jumps(ticket, workflow) do
    for to <- Engine.jumps(ticket, workflow) do
      %{
        to: to,
        merges: Workflow.merges_on_enter?(workflow, to),
        missing: Forge.Jobs.missing_inputs(ticket, workflow, to)
      }
    end
  end

  defp address(project, ticket), do: ~p"/tickets/#{project.name}/#{ticket.number}"
end
