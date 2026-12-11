defmodule Forge.Queue.Words do
  @moduledoc """
  What a snooze and a bringing back say in Activity, in one place (`docs/design/ui.md` § Activity,
  § Snoozing): *snoozed the approval in their queue until Wed 17:00 UTC*, *snoozed the questions on
  plan v2 in their queue until they bring it back*, *brought back the approval*.

  `Forge.Events` draws them with no viewer in the wording (`:they`), where a list or the CLI has no
  one to say *you* to; the Activity pages draw them with the viewer first (`line/3`). Times are
  UTC, because forge keeps no time zone for anyone: `%a %H:%M UTC` within six days of the event and
  `%Y-%m-%d %H:%M UTC` beyond.
  """

  @doc """
  The sentence for an event of type `queue.snoozed` or `queue.brought_back`, without who:
  `:you` says *your* where the snooze is the reader's, `:they` says *their*.
  """
  @spec sentence(String.t(), map(), DateTime.t(), :you | :they) :: String.t()
  def sentence("queue.snoozed", payload, at, whose) do
    "snoozed #{item(payload)} in #{whose(whose)} queue " <> until(payload["until"], at, whose)
  end

  def sentence("queue.brought_back", payload, _at, _whose), do: "brought back #{item(payload)}"

  @doc "The sentence with who first: `you`, the person's address, or *someone* when it is not known."
  @spec line(map(), String.t(), %{String.t() => String.t()}) :: String.t()
  def line(%{type: type, payload: payload, actor: actor, inserted_at: at}, me, addresses) do
    {who, whose} =
      case actor do
        %{"kind" => "user", "id" => ^me} -> {"you", :you}
        %{"kind" => "user", "id" => id} -> {Map.get(addresses, id, "someone"), :they}
        _other -> {"someone", :they}
      end

    who <> " " <> sentence(type, payload, at, whose)
  end

  @doc "The types this module says."
  @spec types() :: [String.t()]
  def types, do: ["queue.snoozed", "queue.brought_back"]

  defp whose(:you), do: "your"
  defp whose(:they), do: "their"

  defp item(%{"item" => "approval"}), do: "the approval"
  defp item(%{"item" => "review"}), do: "the review"
  defp item(%{"item" => "stuck"}), do: "the stuck ticket"
  defp item(%{"item" => "conversation"}), do: "the conversation"
  defp item(%{"item" => "access"}), do: "the request for access"

  defp item(%{"item" => "questions", "document" => document, "version" => version}),
    do: "the questions on #{document} v#{version}"

  defp item(_unknown), do: "an item"

  defp until(nil, _at, :you), do: "until you bring it back"
  defp until(nil, _at, :they), do: "until they bring it back"

  defp until(iso, at, _whose) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, until, _offset} ->
        format =
          if DateTime.diff(until, at, :day) < 6, do: "%a %H:%M UTC", else: "%Y-%m-%d %H:%M UTC"

        "until " <> Calendar.strftime(until, format)

      _unreadable ->
        "until later"
    end
  end
end
