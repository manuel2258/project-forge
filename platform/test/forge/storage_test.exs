defmodule Forge.StorageTest do
  use Forge.DataCase, tier: :integration

  alias Forge.Storage
  alias Forge.Storage.Key

  setup do
    # The test's own directory, which the guard allows it and which goes when the test does.
    dir = Path.join(ForgeTest.Case.tmp_dir(), "store")

    previous = ForgeTest.Config.get_env(:forge, Storage, [])
    ForgeTest.Config.put(:forge, Storage, Keyword.put(previous, :dir, dir))

    %{dir: dir}
  end

  describe "keys" do
    test "are built, not written by hand" do
      assert Key.job("a1b2", "transcript-1.jsonl") == "job/a1b2/transcript-1.jsonl"
      assert Key.seed("sample", "2026-09-12") == "seed/sample/2026-09-12"
      assert Key.artifact("sha256:beef") == "artifact/beef"
    end

    test "reject traversal, absolutes, uppercase and single segments" do
      for key <- [
            "job/../etc/passwd",
            "/job/x",
            "job//x",
            "Job/x",
            "job/x/",
            "artifact",
            "..",
            "job/x\n/y",
            "job/x/y\n"
          ] do
        assert {:error, :invalid_key} = Key.validate(key), "expected #{inspect(key)} to fail"
      end

      assert {:ok, "job/x/transcript-1.jsonl"} = Key.validate("job/x/transcript-1.jsonl")
    end

    # Ownership is decided on the key the store would take, not on the string: `..` is not under
    # the job, and neither is a sibling whose id merely starts the same.
    test "a job's own keys are its, and nothing that only reads like one" do
      assert Key.job?("job/a1/log-1.txt", "a1")
      assert Key.job?("job/a1/out-x/1", "a1")
      refute Key.job?("job/a1/../b2/log-1.txt", "a1")
      refute Key.job?("job/a10/log-1.txt", "a1")
      refute Key.job?("job/a1", "a1")
      refute Key.job?(nil, "a1")
    end

    test "are checked before any implementation sees them" do
      assert {:error, :invalid_key} = Storage.put("job/../escape", "x")
      assert {:error, :invalid_key} = Storage.get("job/../escape")
      assert {:error, :invalid_key} = Storage.read_range("job/../escape", 0, 1)
    end
  end

  describe "the local implementation" do
    test "round-trips bytes and reports size and hash" do
      assert {:ok, %{size: 5, hash: hash}} = Storage.put("job/j1/out.txt", "hello")
      assert hash == Storage.hash("hello")
      assert {:ok, "hello"} = Storage.get("job/j1/out.txt")
      assert {:ok, %{size: 5, hash: ^hash}} = Storage.stat("job/j1/out.txt")
    end

    test "takes a file and gives one back, without holding it", %{dir: dir} do
      source = Path.join(dir, "source.bin")
      File.mkdir_p!(dir)
      File.write!(source, :crypto.strong_rand_bytes(64))

      assert {:ok, %{size: 64, hash: hash}} = Storage.put("seed/sample/s1", {:file, source})

      destination = Path.join(dir, "fetched.bin")
      assert {:ok, %{size: 64, hash: ^hash}} = Storage.fetch("seed/sample/s1", destination)
      assert File.read!(destination) == File.read!(source)
    end

    test "refuses to overwrite a blob" do
      assert {:ok, _info} = Storage.put("job/j1/out.txt", "first")
      assert {:error, :exists} = Storage.put("job/j1/out.txt", "second")
      assert {:ok, "first"} = Storage.get("job/j1/out.txt")
    end

    # The size is the whole object's, and a range is cut at its end rather than refused.
    test "reads a range, and says how big the whole is" do
      assert {:ok, _info} = Storage.put("job/j1/log.txt", "0123456789")

      assert {:ok, %{size: 10, bytes: "234"}} = Storage.read_range("job/j1/log.txt", 2, 3)
      assert {:ok, %{size: 10, bytes: "89"}} = Storage.read_range("job/j1/log.txt", 8, 5)
      assert {:ok, %{size: 10, bytes: ""}} = Storage.read_range("job/j1/log.txt", 10, 5)
      assert {:ok, %{size: 10, bytes: ""}} = Storage.read_range("job/j1/log.txt", 0, 0)
    end

    test "says not_found rather than raising" do
      assert {:error, :not_found} = Storage.get("job/j1/missing.txt")
      assert {:error, :not_found} = Storage.stat("job/j1/missing.txt")
      assert {:error, :not_found} = Storage.read_range("job/j1/missing.txt", 0, 1)

      assert {:error, :not_found} =
               Storage.fetch(
                 "job/j1/missing.txt",
                 Path.join(ForgeTest.Case.tmp_dir(), "nope")
               )
    end

    test "leaves nothing behind on delete, and does not mind deleting twice" do
      assert {:ok, _info} = Storage.put("job/j1/out.txt", "hello")
      assert :ok = Storage.delete("job/j1/out.txt")
      assert :ok = Storage.delete("job/j1/out.txt")
      assert {:error, :not_found} = Storage.get("job/j1/out.txt")
    end

    test "writes are atomic: no partial object is left where a key will be", %{dir: dir} do
      assert {:ok, _info} = Storage.put("job/j1/out.txt", "hello")
      assert File.ls!(Path.join([dir, "job", "j1"])) == ["out.txt"]
    end
  end

  describe "listing" do
    test "answers the keys under a prefix with their sizes, and nothing outside it" do
      {:ok, _info} = Storage.put("job/j1/session-aa/1.jsonl", "12345")
      {:ok, _info} = Storage.put("job/j1/session-bb/1.jsonl", "123")
      {:ok, _info} = Storage.put("job/j1/transcript-1.jsonl", "1")
      {:ok, _info} = Storage.put("job/j10/session-aa/1.jsonl", "1")

      assert {:ok, listed} = Storage.list("job/j1/session-")

      assert Enum.sort_by(listed, & &1.key) == [
               %{key: "job/j1/session-aa/1.jsonl", size: 5},
               %{key: "job/j1/session-bb/1.jsonl", size: 3}
             ]

      # Whole segments: `job/j1/` is not `job/j10/`.
      assert {:ok, whole} = Storage.list("job/j1/")
      assert length(whole) == 3
      assert {:ok, []} = Storage.list("job/nobody/")
    end

    test "never returns a temporary file a write left behind", %{dir: dir} do
      {:ok, _info} = Storage.put("job/j1/out.txt", "x")
      File.write!(Path.join([dir, "job", "j1", "out2.txt.tmp-abc"]), "half")

      assert {:ok, [%{key: "job/j1/out.txt"}]} = Storage.list("job/j1/")
    end

    test "refuses a prefix that is not whole segments and a start" do
      for prefix <- [
            "job/../x/",
            "/job/",
            "job//x/",
            "Job/x/",
            "job",
            "job/x\n/",
            "x/" <> String.duplicate("a", 600)
          ] do
        assert {:error, :invalid_key} = Storage.list(prefix),
               "expected #{inspect(prefix)} to fail"
      end
    end
  end

  describe "a pack" do
    test "is a key of its own and no token is ever minted for it, or accepted" do
      key = Key.pack("t1", 2)
      assert key == "pack/t1/2.tar.zst"
      assert {:ok, ^key} = Key.validate(key)
      assert Key.pack?(key)
      refute Key.pack?("job/t1/x")

      for op <- [:get, :put] do
        assert_raise ArgumentError, fn -> Storage.Token.sign(op, key) end
      end

      assert_raise ArgumentError, fn -> Storage.Token.sign_prefix("pack/t1/") end

      # A token signed for it by some other path, as an older release might have, opens nothing.
      claims = %{op: :get, key: key}
      forged = Phoenix.Token.sign(ForgeWeb.Endpoint, "forge storage", claims, max_age: 900)

      assert {:error, :wrong_key} = Storage.Token.verify(forged, :get, key)
    end
  end

  describe "uris" do
    test "carry the key, and only for the store's own scheme" do
      assert Storage.uri("job/j1/out.txt") == "store:job/j1/out.txt"
      assert {:ok, "job/j1/out.txt"} = Storage.key_from_uri("store:job/j1/out.txt")
      assert :error = Storage.key_from_uri("file:///tmp/out.txt")
      assert :error = Storage.key_from_uri("git:abc123")
      assert :error = Storage.key_from_uri("store:job/../escape")
    end
  end
end
