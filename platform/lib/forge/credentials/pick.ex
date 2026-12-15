defmodule Forge.Credentials.Pick do
  @moduledoc """
  The choice among a pool's credentials (`docs/design/credentials.md` § How a job picks), apart from
  everything that reads a table: the candidates and what is known of each are given, so the order of
  the rules is the whole of this module.

  A candidate is a map with:

    * `:id`;
    * `:order`, its place in the pool, oldest first;
    * `:limited_until`, when its rate limit ends, or nil;
    * `:held?`, whether another run holds it;
    * `:priority`, its priority now (0–99), or `:off`;
    * `:used`, what it has used today, in weighted tokens;
    * `:size`, what it counts as (its plan's five-hour weight, above 0): the choice among equals is
      by what it has used **for its size**.
  """

  @type candidate :: %{
          id: String.t(),
          order: non_neg_integer(),
          limited_until: DateTime.t() | nil,
          held?: boolean(),
          priority: 0..99 | :off,
          used: non_neg_integer(),
          size: pos_integer() | float()
        }

  @type answer ::
          {:ok, candidate()}
          | {:limited, DateTime.t()}
          | {:limited_or_off, DateTime.t()}
          | :off
          | :held

  @doc """
  The candidate the job runs on, or why there is none.

  **Free** is not limited, not held and not off. A job's own credential (`kept_id`) is kept while it
  is free and nothing free has a strictly better priority: it moves up and never sideways. Otherwise
  the free credentials of the best priority are the choice, and of them the one that has used least
  today **for its size** — what it used divided by its `:size` — the oldest on a tie. A size never
  lifts a credential over a better priority: it is read only inside a tier.

  **With nothing free the answer says why**, and what resolves it differs: something limited, with
  something off, is `{:limited_or_off, earliest_reset}`; something limited and nothing off is
  `{:limited, earliest_reset}`; something off and nothing limited is `:off`, whatever else is held;
  and only holds is `:held`.
  """
  @spec choose([candidate()], String.t() | nil) :: answer()
  def choose(candidates, kept_id) do
    case Enum.filter(candidates, &free?/1) do
      [] -> nothing_free(candidates)
      free -> best(free, kept_id)
    end
  end

  defp free?(c), do: is_nil(c.limited_until) and not c.held? and c.priority != :off

  defp best(free, kept_id) do
    top = free |> Enum.map(& &1.priority) |> Enum.min()
    kept = kept_id && Enum.find(free, &(&1.id == kept_id))

    if kept && kept.priority <= top do
      {:ok, kept}
    else
      {:ok,
       free |> Enum.filter(&(&1.priority == top)) |> Enum.min_by(&{&1.used / &1.size, &1.order})}
    end
  end

  defp nothing_free(candidates) do
    limited = for c <- candidates, c.limited_until, do: c.limited_until
    off? = Enum.any?(candidates, &(&1.priority == :off))

    cond do
      limited != [] and off? -> {:limited_or_off, Enum.min(limited, DateTime)}
      limited != [] -> {:limited, Enum.min(limited, DateTime)}
      off? -> :off
      true -> :held
    end
  end
end
