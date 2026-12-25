defmodule Forge.Tickets.Dependencies do
  @moduledoc """
  What a ticket waits on (`docs/design/workflow-grammar-v1.md` § Dependencies of a ticket's first
  start).

  A ticket **depends on** other tickets of its own project and **waits on** each until that one is
  done. A dependency blocks while its ticket is open (active or stuck), is satisfied once it is done
  (merged, or finished with nothing to merge) and does not block once it is cancelled — restored, it
  blocks again, because the row is never removed for it. Nothing here starts a ticket: only a first
  start is refused for waiting, by `Forge.Engine.release/2` and by admission, and both read
  `blocking/2`.

  Unguarded, as the contexts are: `Forge.Operator` decides who may.

  **Locks.** `add/3` takes the project's row and then the dependent ticket's, so every cycle check
  runs serialised on the project row, the lock that admission also takes; a release reads
  `blocking/2` under the ticket's own row lock, so a release and an add to the same ticket cannot
  cross. The project's row is taken `FOR NO KEY UPDATE`, not `FOR UPDATE`: a release takes its
  ticket first and then writes events, whose foreign key to the project takes a key-share lock on
  that row, and `FOR UPDATE` conflicts with that lock where `FOR NO KEY UPDATE` does not — so the two
  orders cannot deadlock, and two writers here still wait for each other. Admission takes the same
  mode for the same reason: it inserts its ticket's dependencies, each of which takes a key-share
  lock on the dependency's ticket row, which a release holds.
  """

  import Ecto.Query, only: [from: 2]

  alias Forge.{Events, Repo}
  alias Forge.Projects.Project
  alias Forge.Tickets.{Dependency, Ticket}

  require Forge.Tickets.Ticket

  # The numbers a ticket can have: past them a number is nobody's, and is not asked of the database,
  # which would raise on it.
  @numbers 1..ForgeCore.Proposal.max_ticket_number()

  @typedoc "A dependency as a page draws it: which ticket, and what it is doing."
  @type waits :: %{id: String.t(), number: pos_integer(), title: String.t(), status: atom()}

  @doc """
  Makes `ticket` depend on the ticket numbered `on` in the same project. The dependent must be open;
  the dependency may be open or done. `{:error, :no_such_dependency}` is a number that is another
  project's, a cancelled ticket's, the ticket itself's or nobody's — one answer for all of them, so a
  ticket of another project is not told apart from one that does not exist.
  `{:error, {:cycle, numbers}}` names the tickets that would form a loop, starting and ending with
  `ticket`'s own number. Adding what is already there is `{:ok, :unchanged}` and writes nothing.
  """
  @spec add(Ticket.t(), pos_integer(), Events.actor()) ::
          {:ok, Ticket.t() | :unchanged} | {:error, term()}
  def add(%Ticket{id: id, project_id: project_id}, on, actor)
      when is_integer(on) and on in @numbers do
    write(project_id, fn ->
      lock_project(project_id)
      ticket = Repo.one!(from t in Ticket, where: t.id == ^id, lock: "FOR UPDATE")

      with :ok <- open(ticket),
           {:ok, target} <- resolve(project_id, on),
           :ok <- acyclic(ticket, target) do
        insert(ticket, target, actor)
      end
    end)
  end

  def add(%Ticket{}, _on, _actor), do: {:error, :no_such_dependency}

  @doc "Removes the dependency of `ticket` on the ticket numbered `on`. `{:ok, :unchanged}` when there is none."
  @spec remove(Ticket.t(), pos_integer(), Events.actor()) ::
          {:ok, Ticket.t() | :unchanged} | {:error, term()}
  def remove(%Ticket{id: id, project_id: project_id}, on, actor)
      when is_integer(on) and on in @numbers do
    write(project_id, fn ->
      lock_project(project_id)
      ticket = Repo.one!(from t in Ticket, where: t.id == ^id, lock: "FOR UPDATE")

      with :ok <- open(ticket),
           target = Repo.get_by(Ticket, project_id: project_id, number: on),
           true <- delete(ticket, target) do
        log("ticket.dependency_removed", ticket, target, actor)
        {:ok, ticket}
      else
        false -> {:ok, :unchanged}
        error -> error
      end
    end)
  end

  def remove(%Ticket{}, _on, _actor), do: {:ok, :unchanged}

  # Whether there was a dependency of `ticket` on `target` to delete; a number no ticket has is none.
  defp delete(_ticket, nil), do: false

  defp delete(%Ticket{id: id}, %Ticket{id: on}) do
    {count, _rows} =
      Repo.delete_all(from d in Dependency, where: d.ticket_id == ^id and d.depends_on_id == ^on)

    count > 0
  end

  # Changing the lock mode is an equivalent mutant in the suite, whose sandbox runs a test on one
  # connection: there is no second transaction for it to conflict with.
  defp lock_project(project_id) do
    Repo.one!(
      from p in Project, where: p.id == ^project_id, lock: "FOR NO KEY UPDATE", select: p.id
    )
  end

  defp open(%Ticket{status: status}) when status in [:active, :stuck], do: :ok
  defp open(%Ticket{status: status}), do: {:error, {:not_open, status}}

  defp resolve(project_id, number) do
    case Repo.get_by(Ticket, project_id: project_id, number: number) do
      %Ticket{status: status} = target when status != :cancelled -> {:ok, target}
      _other -> {:error, :no_such_dependency}
    end
  end

  # A ticket does not depend on itself, and the new edge ticket → target makes a loop when target
  # already reaches ticket. Every edge counts, a cancelled ticket's too: restored, it would block
  # again and the loop would be real.
  defp acyclic(%Ticket{id: id}, %Ticket{id: id}), do: {:error, :no_such_dependency}

  defp acyclic(%Ticket{} = ticket, %Ticket{} = target) do
    case path(target.id, ticket.id, MapSet.new([target.id])) do
      nil -> :ok
      ids -> {:error, {:cycle, numbers([ticket.id | ids])}}
    end
  end

  # The ids from `from` to `to` along dependencies (`from` first), or nil. Depth first; `seen` keeps
  # a graph that already has a diamond from being walked twice.
  defp path(to, to, _seen), do: [to]

  defp path(from, to, seen) do
    from
    |> depends_on()
    |> Enum.reject(&MapSet.member?(seen, &1))
    |> Enum.find_value(fn next ->
      case path(next, to, MapSet.put(seen, next)) do
        nil -> nil
        rest -> [from | rest]
      end
    end)
  end

  defp depends_on(id),
    do: Repo.all(from d in Dependency, where: d.ticket_id == ^id, select: d.depends_on_id)

  defp numbers(ids) do
    by_id =
      Repo.all(from t in Ticket, where: t.id in ^ids, select: {t.id, t.number}) |> Map.new()

    Enum.map(ids, &Map.fetch!(by_id, &1))
  end

  defp insert(ticket, target, actor) do
    {count, _} =
      Repo.insert_all(
        Dependency,
        [
          %{
            ticket_id: ticket.id,
            depends_on_id: target.id,
            inserted_at: DateTime.utc_now(:second)
          }
        ],
        on_conflict: :nothing
      )

    if count == 0 do
      {:ok, :unchanged}
    else
      log("ticket.dependency_added", ticket, target, actor)
      {:ok, ticket}
    end
  end

  @doc false
  # A dependency set when the ticket was admitted, recorded as `add/3` records one added later.
  def log_added(%Ticket{} = ticket, target, actor),
    do: log("ticket.dependency_added", ticket, target, actor)

  defp log(type, ticket, target, actor) do
    {:ok, _event} =
      Events.append(type, actor, %{
        project_id: ticket.project_id,
        ticket_id: ticket.id,
        payload: %{
          "on" => target && target.number,
          "on_title" => target && target.title
        }
      })
  end

  @doc """
  The numbers of the tickets `ticket_id` is waiting on now — its dependencies that are open —
  in ascending order. Empty when it waits on nothing. Takes the repo so a caller inside a
  transaction reads with it.
  """
  @spec blocking(module(), String.t()) :: [pos_integer()]
  def blocking(repo, ticket_id) do
    repo.all(
      from d in Dependency,
        join: t in Ticket,
        on: t.id == d.depends_on_id,
        where: d.ticket_id == ^ticket_id and t.status in ^Ticket.open_statuses(),
        order_by: [asc: t.number],
        select: t.number
    )
  end

  @doc """
  The ids of the tickets whose work may not begin: each waits on an open ticket and has never
  started (`Forge.Tickets.started?/1`). A dependency added to a ticket already admitted, whose first
  job is still pending, stops that job here: the scheduler leaves it pending
  (`Forge.Jobs.pending/2`) and the claim refuses it under the ticket's row lock.

  **Bounded by the tickets that wait**, not by the jobs there have been: the dependents are read
  first, and only those are asked whether they have started, which is a read of their own jobs and
  not of every job that ever ran — this is in every scheduler pass.
  """
  @spec unstartable() :: [String.t()]
  def unstartable do
    waiting =
      Repo.all(
        from d in Dependency,
          join: t in Ticket,
          on: t.id == d.depends_on_id,
          where: t.status in ^Ticket.open_statuses(),
          distinct: true,
          select: d.ticket_id
      )

    waiting -- Forge.Tickets.started_ids(waiting)
  end

  @doc "Whether `ticket_id` is one of `unstartable/0`."
  @spec unstartable?(module(), String.t()) :: boolean()
  def unstartable?(repo, ticket_id),
    do: blocking(repo, ticket_id) != [] and not Forge.Tickets.started?(%Ticket{id: ticket_id})

  @doc """
  Every dependency of each of `ticket_ids` with the dependency's number and status, in one query:
  `%{ticket_id => [waits()]}` in number order. A ticket with none is absent. Includes the done and
  the cancelled, which a page draws as satisfied and as cancelled; `blocking?/1` says which block.
  """
  @spec for_tickets([String.t()]) :: %{String.t() => [waits()]}
  def for_tickets([]), do: %{}

  def for_tickets(ticket_ids) do
    from(d in Dependency,
      join: t in Ticket,
      on: t.id == d.depends_on_id,
      where: d.ticket_id in ^ticket_ids,
      order_by: [asc: t.number],
      select: {d.ticket_id, %{id: t.id, number: t.number, title: t.title, status: t.status}}
    )
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  @doc """
  The tickets of a project a ticket may be made to wait on, for a picker: those not cancelled, in
  number order, as `%{id, number, title, status}`, without `except_id` (the ticket itself). The
  done ones are offered too: a dependency on a merged ticket is satisfied from the start.
  """
  @spec options(String.t(), String.t() | nil) :: [map()]
  def options(project_id, except_id \\ nil) do
    Repo.all(
      from t in Ticket,
        where:
          t.project_id == ^project_id and t.status != :cancelled and
            t.id != ^(except_id || Ecto.UUID.generate()),
        order_by: [desc: t.number],
        select: %{id: t.id, number: t.number, title: t.title, status: t.status}
    )
  end

  @doc "Whether a dependency as `for_tickets/1` lists it still blocks: its ticket is open."
  @spec blocking?(waits()) :: boolean()
  def blocking?(%{status: status}), do: Ticket.open?(status)

  @doc "The tickets that wait on `ticket_id`, as `for_tickets/1` lists them, for the ticket's own page."
  @spec dependents(String.t()) :: [waits()]
  def dependents(ticket_id) do
    Repo.all(
      from d in Dependency,
        join: t in Ticket,
        on: t.id == d.ticket_id,
        where: d.depends_on_id == ^ticket_id,
        order_by: [asc: t.number],
        select: %{id: t.id, number: t.number, title: t.title, status: t.status}
    )
  end

  # One transaction, and the project's pages and the ticket told once it committed.
  defp write(project_id, fun) do
    case Repo.transaction(fn -> or_rollback(fun.()) end) do
      {:ok, %Ticket{id: id} = ticket} ->
        Events.notify(id)
        Events.notify_project(project_id)
        {:ok, ticket}

      {:ok, :unchanged} ->
        {:ok, :unchanged}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp or_rollback({:ok, value}), do: value
  defp or_rollback({:error, reason}), do: Repo.rollback(reason)
end
