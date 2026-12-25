defmodule ForgeWeb.QueuePass do
  @moduledoc """
  One pass through the queue (`docs/design/ui.md` § The queue): the items in the order the person
  meets them, the one on screen, what they decided in it and what they left for later.

  **The pass is the page's**, and nothing of it is recorded: reloading starts a new one in the
  queue's own order. Pure, so the rules below are tested without a page:

  - **Later** sends the item on screen to the end of the pass and shows the next one. What was
    left for later is not met again on the way: it waits at the end of the pass, under *Back to
    it*, so the pass ends however often Later is pressed.
  - **Deciding** marks the item decided — it stays in the pass, dimmed, for the rest of it — and
    shows the next item after it that is neither decided nor left for later, or the end.
  - **Jumping** to an item — from *All*, the list column or *Back to it* — shows it, whatever it
    is; deciding it there moves on from where it stands.
  - **The queue does not rearrange itself under a thumb.** An item that arrives joins the end. One
    that stops waiting while it is on screen stays drawn, marked `gone`, until the person moves
    on; one that stops waiting anywhere else simply leaves. A decided item stays. A decided item
    that is waiting again — a ticket stuck a second time, a chat asking again — is a new
    interruption: undecided, at the end.
  - **Snoozing** (`docs/design/ui.md` § Snoozing) moves the pass on like deciding and leaves the item
    out of it altogether (`drop/1`): not in the order, not in what was decided or left for later.
    **An item snoozed elsewhere** leaves the pass unless it is on screen, where it stays drawn,
    marked by the `:snooze` it carries, until the person moves on; one whose snooze ended arrives
    at the end like anything new. **A snoozed item opened from the Snoozed group** is drawn
    without joining the pass (`aside/3`): it has no place in it, and moving on from it goes to
    the first item the pass still has to show, or the end.
  - At the end of the pass, the first item that arrives is the one on screen.
  """

  @type key :: String.t()
  @type t :: %__MODULE__{
          order: [key()],
          items: %{key() => map()},
          current: key() | nil,
          decided: MapSet.t(key()),
          later: MapSet.t(key())
        }

  defstruct order: [], items: %{}, current: nil, decided: MapSet.new(), later: MapSet.new()

  @doc "A new pass over `items`, in their order, keyed by `key`; the first one on screen."
  @spec new([map()], (map() -> key())) :: t()
  def new(items, key) do
    keys = Enum.map(items, key)
    %__MODULE__{order: keys, items: Map.new(items, &{key.(&1), &1}), current: List.first(keys)}
  end

  @doc """
  The queue read again, merged into the pass by the rules in the moduledoc: what is still waiting
  is redrawn from `items`, what arrived joins the end, and nothing already in the pass moves.
  `snoozed` are the items the person has snoozed, by `key`: the one on screen is redrawn from
  them, marked snoozed, and any other leaves.
  """
  @spec merge(t(), [map()], [map()], (map() -> key())) :: t()
  def merge(%__MODULE__{} = pass, items, snoozed \\ [], key) do
    fresh = Map.new(items, &{key.(&1), &1})
    asleep = Map.new(snoozed, &{key.(&1), &1})
    arrived = for item <- items, k = key.(item), k not in pass.order, do: k
    again = again(pass, fresh)
    order = Enum.filter(pass.order, &kept?(pass, fresh, again, &1)) ++ again ++ arrived

    # The one on screen that is not in the order is an item opened aside (`aside/3`): it is kept
    # for as long as it is on screen, and redrawn from whatever now has it.
    aside = if pass.current && pass.current not in pass.order, do: [pass.current], else: []

    %{
      pass
      | order: order,
        items: Map.new(order ++ aside, &{&1, redrawn(pass, fresh, asleep, &1)}),
        current: pass.current || List.first(again ++ arrived),
        decided: MapSet.difference(pass.decided, MapSet.new(again))
    }
  end

  defp redrawn(pass, fresh, asleep, k),
    do: fresh[k] || asleep[k] || Map.put(pass.items[k], :gone, true)

  # A decided item waiting again since a later moment than the one decided is a new interruption:
  # it leaves the decided set and goes to the end like anything that arrives.
  defp again(pass, fresh) do
    for k <- pass.order,
        MapSet.member?(pass.decided, k),
        item = fresh[k],
        DateTime.after?(item.since, pass.items[k].since),
        do: k
  end

  # Still waiting, decided here, or on screen: what stays where it is. **An item the person snoozed**
  # is none of them unless it is on screen: it left the pass when it was snoozed, wherever that was
  # done, and comes back as anything new does when the snooze ends.
  defp kept?(pass, fresh, again, k) do
    k not in again and
      (Map.has_key?(fresh, k) or MapSet.member?(pass.decided, k) or k == pass.current)
  end

  @doc "The item on screen, or nil at the end of the pass."
  @spec current(t()) :: map() | nil
  def current(%__MODULE__{current: nil}), do: nil
  def current(%__MODULE__{current: key, items: items}), do: Map.get(items, key)

  @doc "The item on screen is decided: it stays in the pass, and the next undecided one shows."
  @spec decide(t()) :: t()
  def decide(%__MODULE__{current: nil} = pass), do: pass

  def decide(%__MODULE__{current: key} = pass) do
    pass = %{pass | decided: MapSet.put(pass.decided, key)}
    %{pass | current: next(pass, key)}
  end

  @doc """
  The item on screen goes to the end of the pass, and the next one shows. With nothing after it,
  the pass ends and the item is left for later.
  """
  @spec later(t()) :: t()
  def later(%__MODULE__{current: nil} = pass), do: pass

  def later(%__MODULE__{current: key} = pass) do
    if key in pass.order do
      %{
        pass
        | order: List.delete(pass.order, key) ++ [key],
          later: MapSet.put(pass.later, key),
          current: next(pass, key)
      }
      |> leave(key)
    else
      # Opened aside (`aside/3`): it has no place to be sent to the end of, so the pass goes on with
      # the first item still to meet, or ends.
      leave(%{pass | current: next(pass, key)}, key)
    end
  end

  @doc """
  Every item of `keys` goes to the end of the pass, left for later, as `later/1` sends the one on
  screen. Where the one on screen is among them, the first still to meet shows, or the end.
  """
  @spec later_all(t(), [key()]) :: t()
  def later_all(%__MODULE__{current: from} = pass, keys) do
    moved = Enum.filter(pass.order, &(&1 in keys))
    order = (pass.order -- moved) ++ moved
    pass = %{pass | order: order, later: MapSet.union(pass.later, MapSet.new(moved))}

    if from in keys do
      still = &(not MapSet.member?(pass.decided, &1) and not MapSet.member?(pass.later, &1))
      leave(%{pass | current: Enum.find(order, still)}, from)
    else
      pass
    end
  end

  @doc "Shows `key`, when it is in the pass; `\"end\"` shows the end. Anything else changes nothing."
  @spec jump(t(), String.t()) :: t()
  def jump(%__MODULE__{current: from} = pass, "end"), do: leave(%{pass | current: nil}, from)

  def jump(%__MODULE__{current: from} = pass, key) do
    if key in pass.order, do: leave(%{pass | current: key}, from), else: pass
  end

  # An item that stopped waiting while on screen, or was snoozed elsewhere, was kept only until the
  # person moved on: once they have, it goes, unless they decided it here.
  defp leave(%__MODULE__{current: key} = pass, key), do: pass
  defp leave(pass, nil), do: pass

  # An item opened aside (`aside/3`) is in no order, and is forgotten once the person moves on.
  defp leave(pass, key) do
    cond do
      key not in pass.order ->
        %{pass | items: Map.delete(pass.items, key)}

      (pass.items[key][:gone] == true or Map.has_key?(pass.items[key], :snooze)) and
          not MapSet.member?(pass.decided, key) ->
        %{pass | order: List.delete(pass.order, key), items: Map.delete(pass.items, key)}

      true ->
        pass
    end
  end

  @doc """
  The item on screen is snoozed: the pass moves on as it does for deciding, and the item is left
  out of it altogether — not in the order, not decided, not left for later. Nothing when no item is
  on screen.
  """
  @spec drop(t()) :: t()
  def drop(%__MODULE__{current: nil} = pass), do: pass

  def drop(%__MODULE__{current: key} = pass) do
    next = next(pass, key)

    %{
      pass
      | order: List.delete(pass.order, key),
        items: Map.delete(pass.items, key),
        decided: MapSet.delete(pass.decided, key),
        later: MapSet.delete(pass.later, key),
        current: next
    }
  end

  @doc """
  Shows `item`, a snoozed one the person opened from the Snoozed group, **without it joining the
  pass**: it has no place in the order. Moving on from it — Skip, or deciding it — goes to the first
  item of the pass still to meet (neither decided nor left for later), or to the end when none is.
  """
  @spec aside(t(), map(), key()) :: t()
  def aside(%__MODULE__{current: from} = pass, item, key) do
    leave(%{pass | current: key, items: Map.put(pass.items, key, item)}, from)
  end

  @doc "Whether `key` was decided in this pass."
  @spec decided?(t(), key()) :: boolean()
  def decided?(%__MODULE__{decided: decided}, key), do: MapSet.member?(decided, key)

  @doc "The items still waiting in the pass: neither decided, gone nor snoozed, in the pass's order."
  @spec left(t()) :: [map()]
  def left(%__MODULE__{} = pass) do
    for k <- pass.order,
        not MapSet.member?(pass.decided, k),
        item = pass.items[k],
        not Map.get(item, :gone, false),
        not Map.has_key?(item, :snooze),
        do: item
  end

  @doc "Where the item on screen is in the pass, from 1; nil at the end, and for one opened aside."
  @spec position(t()) :: pos_integer() | nil
  def position(%__MODULE__{current: nil}), do: nil

  def position(%__MODULE__{current: key, order: order}),
    do: with(index when is_integer(index) <- Enum.find_index(order, &(&1 == key)), do: index + 1)

  # The first item after `key`, in the order as it stands, neither decided nor left for later; for
  # a `key` that is in no order (opened aside), the first such item of the whole.
  defp next(%__MODULE__{order: order, decided: decided, later: later}, key) do
    after_key =
      if key in order, do: order |> Enum.drop_while(&(&1 != key)) |> Enum.drop(1), else: order

    after_key
    |> Enum.find(&(not MapSet.member?(decided, &1) and not MapSet.member?(later, &1)))
  end
end
