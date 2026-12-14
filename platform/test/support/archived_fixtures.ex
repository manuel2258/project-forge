defmodule Forge.ArchivedFixtures do
  @moduledoc """
  A file the archive took, as the doors meet it (`docs/design/storage.md` § Retention and
  archiving): the bytes gone from the store and an `archive_entries` row saying which way and when.

  The tests of the doors (an artifact's bytes, a page's file, the API, an MCP tool) need a ticket
  whose file is packed or removed and nothing of how it got there, which `Forge.Archiving.Run`'s
  own tests cover with a real pack. Here is the row the run leaves and the store a miss leaves, built
  directly, so a door's test does not depend on a pack being written and read.
  """

  alias Forge.Archiving.{Archive, Entry}
  alias Forge.{Repo, Storage, Tickets}

  @day ~U[2026-12-01 10:00:00Z]

  @doc "The moment the fixtures' archive says it ran."
  @spec archived_at() :: DateTime.t()
  def archived_at, do: @day

  @doc """
  Marks `key` — stored, or not any more — as `state` (`:packed` or `:removed`) in the archive of
  `ticket`, which is made when it has none, and deletes its bytes from the store. The entry's size
  and hash are what the store held, or `size`/`nil` for a key it never had.
  """
  @spec take!(Tickets.Ticket.t(), String.t(), :packed | :removed, keyword()) :: Archive.t()
  def take!(%Tickets.Ticket{} = ticket, key, state, opts \\ [])
      when state in [:packed, :removed] do
    archive = archive!(ticket, opts)

    {size, hash} =
      case Storage.stat(key) do
        {:ok, %{size: size, hash: hash}} -> {size, hash}
        _absent -> {Keyword.get(opts, :size, 0), nil}
      end

    Repo.insert!(%Entry{
      key: key,
      archive_id: archive.id,
      state: state,
      size: size,
      content_hash: hash
    })

    _gone = Storage.delete(key)
    archive
  end

  defp archive!(ticket, opts) do
    case Repo.get_by(Archive, ticket_id: ticket.id) do
      nil ->
        Repo.insert!(%Archive{
          ticket_id: ticket.id,
          project_id: ticket.project_id,
          archived_at: Keyword.get(opts, :at, @day),
          state: :packed,
          settled: true
        })

      %Archive{} = archive ->
        archive
    end
  end
end
