defmodule ForgeWeb.Diff.FilesTest do
  @moduledoc """
  The two decisions of the file list that a page cannot show (`ForgeWeb.Diff.Files`): which rows a
  reader's `open` may read, and which of the open ones are read again when the list moves to another
  pair of commits. What a page draws is the same either way — a patch of a row that has no place
  for it is not drawn — so these call the component's own callbacks and read what it holds.
  """

  use Forge.Case, tier: :unit

  import Forge.GitFixtures

  alias Forge.Git
  alias ForgeWeb.Diff
  alias ForgeWeb.Diff.Files

  setup do
    ForgeTest.Config.put(:forge, Diff, max_patch_lines: 5)
    repo = seeded_repo()
    {:ok, base} = Git.resolve(repo, "main")
    {:ok, repo: repo, base: base}
  end

  defp lines(count), do: Enum.map_join(1..count, &"line #{&1}\n")

  defp list(repo, base, head, socket \\ nil) do
    socket =
      socket || elem(Files.mount(%Phoenix.LiveView.Socket{assigns: %{__changed__: %{}}}), 1)

    assigns = %{
      id: "files",
      list_id: "files-list",
      repo: repo,
      diff: Diff.build(repo, base, head),
      ask: nil,
      whole_href: & &1
    }

    {:ok, socket} = Files.update(assigns, socket)
    socket
  end

  defp open(socket, path) do
    %{pair: {base, head}} = socket.assigns

    {:noreply, socket} =
      Files.handle_event("open", %{"path" => path, "base" => base, "head" => head}, socket)

    socket
  end

  test "open reads a row that opens, and not one past the bound, which an event may still name",
       %{repo: repo, base: base} do
    head = commit_to(repo, "main", %{"fits.txt" => lines(5), "over.txt" => lines(6)})
    socket = repo |> list(base, head) |> open("over.txt")
    assert socket.assigns.opened == %{}
    assert socket.assigns.order == []

    socket = open(socket, "fits.txt")
    assert Map.keys(socket.assigns.opened) == ["fits.txt"]
  end

  test "a list at another pair reads again the rows that are open and can still be opened there",
       %{repo: repo, base: base} do
    first =
      commit_to(repo, "main", %{
        "stays.txt" => lines(3),
        "grows.txt" => lines(3),
        "leaves.txt" => lines(3)
      })

    socket =
      repo
      |> list(base, first)
      |> open("stays.txt")
      |> open("grows.txt")
      |> open("leaves.txt")

    assert socket.assigns.order == ["stays.txt", "grows.txt", "leaves.txt"]

    # The branch moves: one file is now past the bound, one is no longer in the change.
    second = commit_to(repo, "main", %{"grows.txt" => lines(8), "leaves.txt" => nil})
    socket = list(repo, base, second, socket)

    assert socket.assigns.order == ["stays.txt"]
    assert Map.keys(socket.assigns.opened) == ["stays.txt"]
    assert {:ok, %{rows: [_ | _]}} = socket.assigns.opened["stays.txt"]
  end
end
