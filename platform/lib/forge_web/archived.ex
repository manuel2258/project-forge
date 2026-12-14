defmodule ForgeWeb.Archived do
  @moduledoc """
  What a door says of a file the archive has packed or removed (`docs/design/storage.md` § Retention
  and archiving): one place for the status and the words, so the session's door, the API's, a page's
  file door and an MCP tool cannot disagree about either (the worker's store door answers the same
  two statuses in its own words).

  A file is **packed** (`409`: the ticket's archive holds it and an unpack puts it back) or
  **removed** (`410`: the archive deleted it and nothing holds it). Neither is a `404`, which would
  say the file never was, and neither is a failure of the platform. The reason is what
  `Forge.Storage` answers on a miss the archive explains, `{:packed | :removed, archived_at}`.

  No answer carries a key, a path or a byte of the file: the words say what happened and on which
  day, and where to unpack.
  """

  @typedoc "What `Forge.Storage` answers for a file the archive took: which, and the day it did."
  @type gone :: {:packed | :removed, DateTime.t()}

  @doc "The HTTP status: `409` for a packed file, `410` for a removed one."
  @spec status(gone()) :: 409 | 410
  def status({:packed, _at}), do: 409
  def status({:removed, _at}), do: 410

  @doc "The reason code a JSON body carries: `packed` or `removed`."
  @spec reason(gone()) :: String.t()
  def reason({state, _at}), do: Atom.to_string(state)

  @doc """
  The sentence, for a person at a page: the day, what became of the file and, for a packed one, what
  to do. Ends in a full stop.
  """
  @spec page_words(gone()) :: String.t()
  def page_words({:packed, at}) do
    "This file was packed when its ticket was archived on #{day(at)}. " <>
      "Unpack the ticket to open it."
  end

  def page_words({:removed, at}) do
    "This file was removed when its ticket was archived on #{day(at)}. It is not kept."
  end

  @doc """
  The sentence for a client of the API or an MCP tool: the same facts, and the way to unpack, which
  is a call and not a button. A removed file is not offered one: there is nothing to unpack.
  """
  @spec api_words(gone()) :: String.t()
  def api_words({:packed, at}) do
    "this file was packed when its ticket was archived on #{day(at)}; unpack the ticket " <>
      "(POST /api/v1/tickets/:project/:number/unpack, or the MCP tool unpack_ticket) " <>
      "and read it again"
  end

  def api_words({:removed, at}) do
    "this file was removed when its ticket was archived on #{day(at)}; it is not kept"
  end

  defp day(%DateTime{} = at), do: Calendar.strftime(at, "%Y-%m-%d")
end
