defmodule ForgeWeb.NowCard do
  @moduledoc """
  The *Now* card at the head of a ticket's Steps (`docs/design/ui.md` § Steps, *The Now card*): what
  is going on for the ticket right now and since when — the running dot, the state, the job's
  number (`$ name` for a command) and turns, **how long the ticket has been in this state**, the
  agent's latest words and *Open the job ›*.

  It is drawn while the ticket's live workflow job or command (`Forge.Tickets.Doing.live/1`'s
  sense: one running, else one pending) belongs to the state the ticket is in, and not otherwise:
  a ticket resting in a human state or a chat step, a finished or cancelled one, has no card. While
  the job waits for a machine the card says why in the scheduler's own sentence instead of words
  (`docs/design/ui.md` § A job waiting for a machine).

  **What an agent wrote is text.** The words are drawn escaped, cut after three lines by the
  stylesheet and never allowed to push the card wider than a phone: nothing of it is markup.
  `heard/2` keeps them current as the followed job's `job.harness.text` events arrive.
  """

  use ForgeWeb, :html

  alias Forge.{Events, Jobs, Repo}
  alias Forge.Jobs.Job
  alias Forge.Tickets.{Doing, Ticket}
  alias ForgeWeb.Format

  # A reply can be long; the card draws three lines of it, so no more than this is kept.
  @words_limit 600

  @doc """
  The card for `ticket`, or nil when nothing runs or waits for a machine in its current state.
  """
  @spec read(Ticket.t()) :: map() | nil
  def read(%Ticket{id: id, state: state}) do
    with %{id: job_id} <- Map.get(Doing.live([id]), id),
         # The job is read whole, and must be the current state's: nothing but an agent's own
         # stale run leaves a live job of another state behind, and the card says what is going on
         # *in* this state.
         %Job{state: ^state} = job <- Repo.get(Job, job_id) do
      %{
        job_id: job.id,
        kind: job.kind,
        status: job.status,
        state: state,
        label: label(job),
        turns: job.turns,
        entered_at: Events.entered_state_at(id),
        words: if(job.status == :running, do: words(job)),
        wait: if(job.status == :pending, do: wait(job))
      }
    else
      _nothing_live -> nil
    end
  end

  defp label(%Job{kind: :command} = job), do: "$ " <> Jobs.spec(job).command["name"]
  defp label(%Job{attempt: attempt}), do: "##{attempt}"

  defp words(job) do
    case Events.latest_text_for_job(job.id) do
      nil -> nil
      event -> text(event)
    end
  end

  # The scheduler's sentence, or — before it has said anything — that the job has no machine yet.
  defp wait(job) do
    case Jobs.current_wait(job) do
      nil -> "Waiting for a machine."
      event -> Events.summary(event)
    end
  end

  # The agent's own words of one `job.harness.text` event, or nil for a subagent's report to its
  # agent, which is not the ticket's agent speaking.
  defp text(%{payload: %{"parent_tool_use_id" => parent}}) when not is_nil(parent), do: nil

  defp text(%{payload: %{"text" => text}}) when is_binary(text) do
    case text |> String.trim() |> String.slice(0, @words_limit) do
      "" -> nil
      words -> words
    end
  end

  defp text(_event), do: nil

  @doc """
  A `job.harness.text` event for the job the card is about, taken into it: the words are the
  latest the agent said. Anything else — another job's, a subagent's, a card that is not drawn — is
  left alone.
  """
  @spec heard(Phoenix.LiveView.Socket.t(), Events.Event.t()) :: Phoenix.LiveView.Socket.t()
  def heard(
        %{assigns: %{now_card: %{job_id: job_id, status: :running} = card}} = socket,
        %{type: "job.harness.text", job_id: job_id} = event
      ) do
    case text(event) do
      nil -> socket
      words -> assign(socket, now_card: %{card | words: words})
    end
  end

  def heard(socket, _event), do: socket

  attr :card, :map, required: true, doc: "`read/1`'s"
  attr :project, :map, required: true
  attr :ticket, :map, required: true
  attr :now, :any, required: true, doc: "the page's clock"

  @doc "The card."
  def card(assigns) do
    ~H"""
    <section id="now-card" class="now-card" aria-label="Now">
      <p class="now-card-head">
        <ForgeWeb.Indicators.mark topology={:job} running={@card.status == :running} />
        <span class="now-card-state">{@card.state}</span>
        <span id="now-card-job" class="now-card-job">{@card.label}</span>
        <span :if={@card.status == :running} id="now-card-turns" class="now-card-turns">
          {Format.counted(@card.turns, "turn")}
        </span>
      </p>
      <p :if={@card.entered_at} id="now-card-since" class="now-card-since">
        in {@card.state} for {Format.lasted(@card.entered_at, @now)}
      </p>
      <p :if={@card.words} id="now-card-words" class="now-card-words">{@card.words}</p>
      <p :if={@card.wait} id="now-card-wait" class="now-card-wait">{@card.wait}</p>
      <.link
        id="now-card-open"
        navigate={~p"/tickets/#{@project.name}/#{@ticket.number}/jobs/#{@card.job_id}"}
        class="now-card-open"
      >
        Open the job ›
      </.link>
    </section>
    """
  end
end
