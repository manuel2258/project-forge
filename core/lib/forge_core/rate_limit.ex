defmodule ForgeCore.RateLimit do
  @moduledoc """
  When a harness's window report blocks, and until when: **the one rule** the platform's windows
  (`Forge.Credentials`), the platform's check of a swap request (`Forge.Jobs.Swap`) and the worker's
  trigger for one (`ForgeWorker.Job.Runner`) all read, so that none of them can disagree about
  whether a credential is limited (`docs/design/credentials.md` § Rate limits are per credential,
  § Swapping a credential in place).

  A report is the map a run keeps of its last `rate_limit` event: `"status"`, `"resets_at"` (a Unix
  time in seconds) and `"rate_limit_type"`. It **blocks** when its status is not one beginning
  `allowed`, and it blocks **until its reset**, which must still be ahead: one that has none, or
  whose reset has passed or lies outside the calendar, blocks nothing. This repository has not seen
  a rejecting status (`capacity.md` § Open), so "not beginning `allowed`" is the naming convention's.
  """

  @doc "Whether `status` is one that blocks: any text not beginning `allowed`."
  @spec blocks?(term()) :: boolean()
  def blocks?(status) when is_binary(status), do: not String.starts_with?(status, "allowed")
  def blocks?(_status), do: false

  @doc """
  A `resets_at` as a time, or nil when there is none or it is outside the calendar
  (`DateTime.from_unix/1` refuses it, and a single such report must not crash a pass that reads it).
  """
  @spec at(term()) :: DateTime.t() | nil
  def at(unix) when is_integer(unix) do
    case DateTime.from_unix(unix) do
      {:ok, at} -> at
      {:error, _outside} -> nil
    end
  end

  def at(_absent), do: nil

  @doc """
  When `report` stops blocking, if it blocks at `now`: its status blocks and its reset is still
  ahead. Nil for anything else, a missing report included.
  """
  @spec blocks_until(map() | nil, DateTime.t()) :: DateTime.t() | nil
  def blocks_until(%{} = report, now) do
    with true <- blocks?(report["status"]),
         %DateTime{} = reset <- at(report["resets_at"]),
         :gt <- DateTime.compare(reset, now) do
      reset
    else
      _permits -> nil
    end
  end

  def blocks_until(_absent, _now), do: nil
end
