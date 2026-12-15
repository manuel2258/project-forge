defmodule Forge.Git.CliStreamTest do
  @moduledoc """
  What only a real git process can show about `Forge.Git.Cli.stream/4` (a read stopped early) and
  about the arguments `Forge.Git.Cli` hands it (`{:path, …}`, which may begin with a dash).

  **Why end to end.** The port and the process behind it are real here: whether git is stopped when
  a read ends early, and what git does with an argument, are not things a fake can answer.
  """

  use Forge.Case, tier: :e2e

  import Forge.GitFixtures

  alias Forge.Git.Cli

  setup do
    %{repo: seeded_repo(%{"big.txt" => String.duplicate("0123456789\n", 400_000)})}
  end

  describe "a read that stops early" do
    test "gives what it had and leaves nothing of git's output in the caller's mailbox", %{
      repo: repo
    } do
      args = ["cat-file", "blob", {:data, "main:big.txt"}]

      assert {:ok, 1} = Cli.stream(repo, args, 0, fn _chunk, n -> {:halt, n + 1} end)

      # git has a 4.4 MB blob to write and the caller has read one chunk of it: without the port
      # being closed it goes on writing to it, and the caller — a LiveView — is sent every chunk
      # after the one that stopped the read.
      # (A wait: what would arrive is git's, outside.)
      stray =
        receive do
          {port, _message} = message when is_port(port) -> message
        after
          500 -> nil
        end

      assert stray == nil
    end

    test "a read that is never stopped reads to the end", %{repo: repo} do
      args = ["cat-file", "blob", {:data, "main:big.txt"}]

      assert {:ok, 4_400_000} =
               Cli.stream(repo, args, 0, fn chunk, n -> {:cont, n + byte_size(chunk)} end)
    end

    test "git failing before the read ends is an error", %{repo: repo} do
      args = ["cat-file", "blob", {:data, "main:nope.txt"}]
      assert {:error, {status, _stderr}} = Cli.stream(repo, args, 0, fn _, n -> {:cont, n} end)
      assert status != 0
    end
  end

  describe "a path after --" do
    test "may begin with a dash", %{repo: repo} do
      assert {:ok, ""} = Cli.run(repo, ["ls-tree", "-z", {:data, "main"}, "--", {:path, "-no"}])
    end

    test "is refused before a --, where git would read it as an option", %{repo: repo} do
      assert {:error, {:not_a_rev, "-no"}} = Cli.run(repo, ["ls-tree", {:path, "-no"}])
      assert {:error, {:not_a_rev, "-no"}} = Cli.run(repo, ["ls-tree", {:data, "-no"}, "--"])
    end

    test "is refused when it is not a string", %{repo: repo} do
      assert {:error, {:not_a_rev, "5"}} = Cli.run(repo, ["ls-tree", "--", {:path, 5}])
    end
  end
end
