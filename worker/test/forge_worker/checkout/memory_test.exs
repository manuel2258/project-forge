defmodule ForgeWorker.Checkout.MemoryTest do
  @moduledoc """
  What `ForgeWorker.Checkout.Memory` refuses to stand in for: its own, not the contract's. A test
  that needs what it refuses stays end to end.
  """

  use ForgeTest.Case, tier: :unit

  alias ForgeWorker.Checkout
  alias ForgeWorker.Checkout.Memory
  alias ForgeWorker.CheckoutFixtures, as: Remote

  setup do
    Memory.install()
    url = Remote.remote(%{"README.md" => "r\n"})
    dir = Path.join(ForgeTest.Case.tmp_dir(), "wt")
    :ok = Checkout.ensure(dir: dir, url: url, branch: "ticket/1", as: &{&1, &2})
    %{dir: dir, url: url, as: &{&1, &2}}
  end

  test "the facade is the store's, and a release has no other (the real one is the default)" do
    assert Checkout.impl() == Memory
  end

  test "git LFS in a tree being pushed is refused", %{dir: dir} = c do
    File.write!(Path.join(dir, ".gitattributes"), "*.bin filter=lfs diff=lfs merge=lfs -text\n")
    {:ok, lease} = Checkout.lease(dir, "ticket/1", c.as)
    {:ok, true} = Checkout.squash(dir, lease, "lfs", c.as)

    assert_raise Memory.Unsupported, ~r/Git LFS/, fn ->
      Checkout.push(dir: dir, branch: "ticket/1", as: c.as)
    end
  end

  test "a squash that keeps a merge is refused", %{dir: dir} = c do
    {:ok, lease} = Checkout.lease(dir, "ticket/1", c.as)

    assert_raise Memory.Unsupported, ~r/keeps a merge/, fn ->
      Checkout.squash(dir, lease, "merge", c.as, keep: "refs/remotes/origin/main")
    end
  end

  test "a .gitignore beyond plain names is refused, and says which line", %{dir: dir} = c do
    for line <- ["!keep.txt", "a/b", "**/x", "*.[oa]", "te?t"] do
      File.write!(Path.join(dir, ".gitignore"), line <> "\n")
      File.write!(Path.join(dir, "stray.txt"), "x\n")

      assert_raise Memory.Unsupported, ~r/\.gitignore` line/, fn ->
        Checkout.ignored(dir, c.as)
      end
    end
  end

  test "an empty destination is cloned into, and a full one is refused", %{url: url} = c do
    full = Path.join(ForgeTest.Case.tmp_dir(), "full")
    File.mkdir_p!(full)
    File.write!(Path.join(full, "x"), "x")

    assert {:error, {128, _}} =
             Checkout.ensure(dir: full, url: url, branch: "ticket/1", as: c.as)

    empty = Path.join(ForgeTest.Case.tmp_dir(), "empty")
    File.mkdir_p!(empty)
    assert :ok = Checkout.ensure(dir: empty, url: url, branch: "ticket/1", as: c.as)
  end

  test "a commit id is forty hex digits, as git's is", %{dir: dir} = c do
    assert {:ok, id} = Checkout.head(dir, c.as)
    assert id =~ ~r/\A[0-9a-f]{40}\z/
  end

  test "a directory that is not a checkout answers as git does, with an error and not a crash",
       c do
    junk = Path.join(ForgeTest.Case.tmp_dir(), "junk")
    File.mkdir_p!(junk)

    assert {:error, {128, "fatal: not a git repository" <> _}} =
             Checkout.remote(junk, "memory://x", c.as)

    assert {:error, {128, _}} = Checkout.lease(junk, "ticket/1", c.as)
  end
end
