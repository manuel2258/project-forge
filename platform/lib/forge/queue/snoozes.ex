defmodule Forge.Queue.Snoozes do
  @moduledoc """
  Snoozing an item of one's own queue (`docs/design/ui.md` § Snoozing): what is kept, the one
  place that checks a time, and the ways a snooze ends that nobody acts on.

  **A snooze is the snoozing person's alone**, so every read here takes the user. **It belongs to a
  wait and not to a ticket**: the key is `Forge.Queue`'s `ref`, which a new wait on the same
  ticket does not share, so a stale row never matches an item again and the sweep is housekeeping,
  not correctness. **Losing access ends it** (`put_forget/3`, in the transaction that removes the
  access), because reaching a project again must not revive one.
  """

  import Ecto.Query, only: [from: 2]

  alias Ecto.Multi
  alias Forge.Accounts.User
  alias Forge.Projects.Project
  alias Forge.Queue.Snooze
  alias Forge.Repo

  @doc """
  The snoozes of `user` that are on at `now`, by reference.

  A snooze whose time has passed is not here, and the item is back in the queue at once: nothing
  has to run for a snooze to end at its time.
  """
  @spec active(User.t(), DateTime.t()) :: %{String.t() => Snooze.t()}
  def active(%User{id: user_id}, now) do
    Repo.all(
      from s in Snooze,
        where: s.user_id == ^user_id,
        where: is_nil(s.until) or s.until > ^now
    )
    |> Map.new(&{&1.ref, &1})
  end

  @doc "The choice last made for each of `refs` by `user`, by reference: what is offered first."
  @spec last_choices(User.t(), [String.t()]) :: %{String.t() => atom()}
  def last_choices(%User{id: user_id}, refs) when is_list(refs) do
    Repo.all(
      from s in Snooze,
        where: s.user_id == ^user_id and s.ref in ^refs,
        select: {s.ref, s.choice}
    )
    |> Map.new()
  end

  @doc "The choice `user` made most recently among `refs`: what a ticket's menu offers first."
  @spec last_of(User.t(), [String.t()]) :: atom() | nil
  def last_of(%User{id: user_id}, refs) when is_list(refs) do
    Repo.one(
      from s in Snooze,
        where: s.user_id == ^user_id and s.ref in ^refs,
        order_by: [desc: s.updated_at],
        limit: 1,
        select: s.choice
    )
  end

  @doc """
  Reads what a person chose: one of the six names, and for `picked` the moment, as ISO 8601 with an
  offset; for the others the device has worked the named time out and sent it as the same.

  `{:ok, choice, until}` — `until` in UTC, nil for `forever`, whose time is ignored — or
  `{:error, :bad_choice}` for a name outside the six, or `{:error, :bad_time}` when the time is
  missing, is not a real moment, or is not later than `now`. **The check is here and not on the
  page**: a crafted event reaches the same one. There is no upper limit.
  """
  @spec parse(term(), term(), DateTime.t()) ::
          {:ok, atom(), DateTime.t() | nil} | {:error, :bad_choice | :bad_time}
  def parse(choice, until, now) do
    case Enum.find(Snooze.choices(), &(Atom.to_string(&1) == choice)) do
      nil -> {:error, :bad_choice}
      :forever -> {:ok, :forever, nil}
      choice -> with {:ok, until} <- future(until, now), do: {:ok, choice, until}
    end
  end

  defp future(until, now) when is_binary(until) do
    with {:ok, at, _offset} <- DateTime.from_iso8601(until),
         at = at |> DateTime.shift_zone!("Etc/UTC") |> DateTime.truncate(:second),
         :gt <- DateTime.compare(at, now) do
      {:ok, at}
    else
      _past_or_garbage -> {:error, :bad_time}
    end
  end

  defp future(_missing, _now), do: {:error, :bad_time}

  @doc "The refusal in words, drawn where it was pressed (`docs/design/ui.md` § Snoozing)."
  @spec explain(atom()) :: String.t()
  def explain(:not_waiting), do: "It is no longer waiting on you."
  def explain(:bad_time), do: "Pick a date and time in the future."
  def explain(:bad_choice), do: "Pick one of the times offered."
  def explain(:not_snoozed), do: "It is not snoozed any more."
  def explain(_other), do: "That could not be done."

  @doc """
  Adds the snoozing of `item` by `user` to `multi`, under `key`: one row per person and item, an
  existing one set to the new time and choice (the ticket page sets one already snoozed to a new
  time). `item` carries its `ref`, project and ticket, which are read from the person's own queue
  and never from the wire.
  """
  @spec put_snooze(Multi.t(), term(), User.t(), map(), atom(), DateTime.t() | nil) :: Multi.t()
  def put_snooze(multi, key, %User{id: user_id}, item, choice, until) do
    now = DateTime.utc_now(:second)

    Multi.insert(
      multi,
      key,
      %Snooze{
        user_id: user_id,
        ref: item.ref,
        project_id: project_id(item),
        ticket_id: item.ticket && item.ticket.id,
        until: until,
        choice: choice,
        inserted_at: now,
        updated_at: now
      },
      on_conflict: [set: [until: until, choice: choice, updated_at: now]],
      conflict_target: [:user_id, :ref]
    )
  end

  defp project_id(%{project: %{id: id}}), do: id
  defp project_id(%{project: nil}), do: nil

  @doc """
  Adds to `multi`, under `key`, the ending of `user`'s snooze of `ref`: its `until` is set to `now`,
  so it is no longer active and its `choice` is kept. `{:ok, n}` with n the rows that were on, and
  **`{:error, :not_snoozed}` when none was**: another device ended it between the read that offered
  Bring back and this write, and a second Activity line for it would say a thing that did not happen.
  """
  @spec put_bring_back(Multi.t(), term(), User.t(), String.t(), DateTime.t()) :: Multi.t()
  def put_bring_back(multi, key, %User{id: user_id}, ref, now) do
    Multi.run(multi, key, fn repo, _changes ->
      {n, _rows} =
        repo.update_all(
          from(s in Snooze,
            where: s.user_id == ^user_id and s.ref == ^ref,
            where: is_nil(s.until) or s.until > ^now
          ),
          set: [until: now, updated_at: now]
        )

      if n == 0, do: {:error, :not_snoozed}, else: {:ok, n}
    end)
  end

  @doc """
  Adds to `multi` the forgetting of `user`'s snoozes of what they no longer reach: a project's
  items (`%Project{}`), every item (`:all`, a suspension) or the accounts item (`:accounts`, no
  longer a node admin). Done in the transaction that takes the access away, beside
  `Forge.Schedules.put_withdrawn/4`.
  """
  @spec put_forget(Multi.t(), Project.t() | :all | :accounts, User.t()) :: Multi.t()
  def put_forget(multi, scope, %User{id: user_id}) do
    Multi.delete_all(multi, {:forgotten_snoozes, scope_key(scope)}, forget_query(scope, user_id))
  end

  defp scope_key(%Project{id: id}), do: id
  defp scope_key(scope), do: scope

  defp forget_query(%Project{id: id}, user_id),
    do: from(s in Snooze, where: s.user_id == ^user_id and s.project_id == ^id)

  defp forget_query(:all, user_id), do: from(s in Snooze, where: s.user_id == ^user_id)

  defp forget_query(:accounts, user_id),
    do: from(s in Snooze, where: s.user_id == ^user_id and s.ref == "accounts")

  @doc """
  Adds to `multi` the end of every snooze of the accounts item once no account is waiting, so the
  next account to arrive is a new item and not a snoozed one. Read in the transaction, after the
  change that moved the last account on.
  """
  @spec put_accounts_ended(Multi.t()) :: Multi.t()
  def put_accounts_ended(multi) do
    Multi.run(multi, :ended_accounts_snoozes, fn repo, _changes ->
      if Forge.Accounts.count_pending_users() == 0 do
        {n, _rows} = repo.delete_all(from(s in Snooze, where: s.ref == "accounts"))
        {:ok, n}
      else
        {:ok, 0}
      end
    end)
  end

  @doc """
  Deletes every snooze whose item no longer waits on its person, as `Forge.Queue.waiting_on/1` and
  the accounts item say now. **Housekeeping, not correctness**: a
  reference that no item has any more never matches again, and the rows of a held ticket that is
  still open are kept, because a hold is not an item stopping waiting and its snooze's time keeps
  running. `{rows}`.
  """
  @spec sweep() :: non_neg_integer()
  def sweep do
    user_ids = Repo.all(from s in Snooze, distinct: true, select: s.user_id)

    Enum.reduce(user_ids, 0, fn user_id, total ->
      case Repo.get(User, user_id) do
        nil -> total
        user -> total + sweep_user(user)
      end
    end)
  end

  defp sweep_user(%User{} = user) do
    live =
      MapSet.new(
        Enum.map(Forge.Queue.waiting_on(user), & &1.ref) ++
          if(Forge.Queue.waiting_accounts(user) > 0, do: ["accounts"], else: [])
      )

    # A held ticket's rows are kept while the ticket is open: a hold is not an item stopping
    # waiting, and its snooze's time keeps running (`docs/design/ui.md` § Snoozing). Its items are
    # `held/1`'s, not `waiting_on/1`'s. A cancelled ticket keeps its `held_at` and waits on nobody.
    stale =
      Repo.all(
        from s in Snooze,
          left_join: t in assoc(s, :ticket),
          where: s.user_id == ^user.id,
          where: is_nil(t.held_at) or t.status not in ^Forge.Tickets.Ticket.open_statuses(),
          select: {s.id, s.ref}
      )
      |> Enum.reject(fn {_id, ref} -> MapSet.member?(live, ref) end)
      |> Enum.map(&elem(&1, 0))

    {n, _rows} = Repo.delete_all(from(s in Snooze, where: s.id in ^stale))
    n
  end

  @doc "The topic a person's own pages hear their snoozes change on."
  @spec topic(String.t()) :: String.t()
  def topic(user_id), do: "snoozes:#{user_id}"

  @doc "Subscribes the caller to `user`'s snoozes changing, on any device."
  @spec subscribe(User.t()) :: :ok | {:error, term()}
  def subscribe(%User{id: id}), do: Phoenix.PubSub.subscribe(Forge.PubSub, topic(id))

  @doc "Tells every page `user` has open that their snoozes changed: after the commit, never inside it."
  @spec broadcast(User.t()) :: :ok | {:error, term()}
  def broadcast(%User{id: id}),
    do: Phoenix.PubSub.broadcast(Forge.PubSub, topic(id), {:snoozes_changed, id})
end
