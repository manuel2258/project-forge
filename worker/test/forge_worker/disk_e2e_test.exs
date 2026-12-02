defmodule ForgeWorker.DiskE2ETest do
  @moduledoc """
  What fills the disk and what each cleanup freed (`docs/design/worker-tier.md` § The disk
  report): sized without following a link or leaving the filesystem, measured on a schedule and
  after a cleanup, the cleanups remembered across a restart of the worker.

  **Why end to end.** Each test runs the machine's own `du` or `df` over a real tree (links,
  unreadable folders, the volumes under it): what is measured is what those tools answer, which a
  canned answer would only repeat. `Disk.sizes/3` writes the list of folders for `du` to a file in
  the machine's temporary directory, which the integration guard refuses.
  """

  use ForgeTest.Case, tier: :e2e

  alias ForgeWorker.Disk

  setup do
    base = Path.join(ForgeTest.Case.tmp_dir(), "disk-test-#{System.unique_integer([:positive])}")
    File.mkdir_p!(base)
    on_exit(fn -> File.rm_rf!(base) end)
    %{base: base, path: Path.join(base, "cleanups.json")}
  end

  describe "size/2" do
    test "does not count what a link points at", %{base: base} do
      big = Path.join(base, "big")
      File.write!(big, :binary.copy("x", 4_000_000))
      planted = Path.join(base, "job")
      File.mkdir_p!(planted)
      File.ln_s!(base, Path.join(planted, "everything"))
      File.ln_s!(big, Path.join(planted, "file"))

      assert Disk.size(planted) < 100_000
      assert Disk.size(big) >= 4_000_000
    end

    test "is nothing for a path that is not there, or a du that is not" do
      assert Disk.size("/nonexistent/forge-disk-test") == 0

      assert Disk.size("/tmp", fn _cmd, _argv, _opts -> raise ErlangError, original: :enoent end) ==
               0

      assert Disk.size("/tmp", fn _cmd, _argv, _opts -> {"", 127} end) == 0
    end
  end

  describe "sizes/3" do
    defp kb(path, kilobytes), do: File.write!(path, :binary.copy("x", kilobytes * 1024))

    setup %{base: base} do
      copy = Path.join(base, "copy")
      File.mkdir_p!(Path.join(copy, "target/debug"))
      File.mkdir_p!(Path.join(copy, "sub/target"))
      File.mkdir_p!(Path.join(copy, "src"))
      kb(Path.join(copy, "target/debug/big"), 400)
      kb(Path.join(copy, "sub/target/small"), 40)
      kb(Path.join(copy, "src/m.o"), 8)
      kb(Path.join(copy, "src/main.rs"), 16)
      %{copy: copy}
    end

    test "sizes each ignored folder, the loose files and the rest in one walk that adds up",
         %{copy: copy} do
      entries = [{"target", :dir}, {"sub/target", :dir}, {"src/m.o", :file}]

      assert {:ok, total, folders} = Disk.sizes(copy, entries)

      assert [%{"path" => "target", "bytes" => big}, %{"path" => "sub/target", "bytes" => small}] =
               folders["folders"]

      assert big >= 400 * 1024 and big < 420 * 1024
      assert small >= 40 * 1024 and small < 60 * 1024
      assert %{"count" => 1, "bytes" => loose} = folders["loose"]
      assert loose >= 8 * 1024
      assert folders["more"] == %{"count" => 0, "bytes" => 0}

      # The whole design rests on this: du counts each inode once across its arguments, so the
      # entries and `.` add up to the total, and the rest is not the folders counted twice.
      assert total == big + small + loose + folders["rest"]
      assert folders["rest"] >= 16 * 1024
      assert folders["rest"] < big
      assert total == Disk.size(copy)
    end

    test "keeps the fifty largest folders and totals the others", %{copy: copy} do
      for n <- 1..52, do: File.mkdir_p!(Path.join(copy, "d#{n}"))
      # Spaced further apart than a disk block, which du rounds to.
      for n <- 1..52, do: kb(Path.join(copy, "d#{n}/f"), n * 8)

      entries = for n <- 1..52, do: {"d#{n}", :dir}
      assert {:ok, _total, folders} = Disk.sizes(copy, entries)

      assert length(folders["folders"]) == 50
      assert folders["more"]["count"] == 2

      assert folders["folders"] == Enum.sort_by(folders["folders"], & &1["bytes"], :desc)
      assert hd(folders["folders"])["path"] == "d52"
    end

    test "a path through a link is dropped before du sees it, and what it holds is the rest",
         %{base: base, copy: copy} do
      outside = Path.join(base, "outside")
      File.mkdir_p!(Path.join(outside, "secret"))
      kb(Path.join(outside, "secret/big"), 2_000)
      File.ln_s!(outside, Path.join(copy, "link"))

      entries = [{"link/secret", :dir}, {"link", :dir}, {"../outside", :dir}, {"/etc", :dir}]
      assert {:ok, total, folders} = Disk.sizes(copy, entries)

      assert folders["folders"] == []
      assert total < 1_000 * 1024
      assert total == folders["rest"]
    end

    test "a name that is not text travels as base64", %{copy: copy} do
      name = <<"odd", 255>>
      File.mkdir_p!(Path.join(copy, name))
      kb(Path.join([copy, name, "f"]), 4)

      assert {:ok, _total, %{"folders" => [folder]}} = Disk.sizes(copy, [{name, :dir}])
      assert folder["path_base64"] == Base.encode64(name)
      refute Map.has_key?(folder, "path")
    end

    test "what it returns is what core keeps", %{copy: copy} do
      assert {:ok, _total, folders} = Disk.sizes(copy, [{"target", :dir}])
      assert ForgeCore.WarmBuild.folders(folders) == folders
    end

    test "is an error when du cannot be run", %{copy: copy} do
      assert :error = Disk.sizes(copy, [], fn _cmd, _argv, _opts -> {"", 2} end)

      assert :error =
               Disk.sizes(copy, [], fn _cmd, _argv, _opts ->
                 raise ErlangError, original: :enoent
               end)
    end

    # A full or missing temporary directory raises `File.Error` from the list file's write, not an
    # `ErlangError`, and a sizing that raised failed the keep after its copy was in place.
    test "is an error, and not a crash, for whatever the walk raises", %{copy: copy} do
      assert :error = Disk.sizes(copy, [], fn _cmd, _argv, _opts -> raise "du is gone" end)

      assert :error =
               Disk.sizes(copy, [], fn _cmd, _argv, _opts ->
                 raise File.Error, reason: :enospc, action: "write to file", path: "/tmp/x"
               end)
    end
  end

  describe "measure/3" do
    test "names each kind, and the rest is what the four leave", %{base: base} do
      File.mkdir_p!(Path.join(base, "volumes/ticket/1"))
      File.mkdir_p!(Path.join(base, "volumes/ticket/2"))
      File.mkdir_p!(Path.join(base, "volumes/seed/p"))

      run = fn "du", argv, _opts ->
        {"#{if List.last(argv) =~ "volumes/ticket", do: 15, else: 10}\t.\n", 0}
      end

      report = Disk.measure(base, %{}, run: run, store: "/nix/store")

      assert %{"kinds" => %{"nix_store" => 10, "volumes" => 30, "seeds" => 10, "jobs" => 10}} =
               report

      assert report["kinds"]["rest"] >= 0
      assert is_integer(report["at"])
    end

    test "sizes the ticket volumes and the seeds one entry at a time, since each is a subvolume",
         %{base: base} do
      File.mkdir_p!(Path.join(base, "volumes/ticket/54"))
      File.mkdir_p!(Path.join(base, "volumes/seed/proj"))

      # `du -x` of a directory stops at a subvolume, which is a device of its own: the directory
      # reads nothing, the subvolume inside it reads what it holds. Asked of the directory itself
      # this stand-in answers 0, as the real thing does.
      run = fn "du", argv, _opts ->
        path = List.last(argv)
        {"#{if path =~ ~r{/(ticket|seed)/[^/]+$}, do: 20_971_520, else: 0}\t.\n", 0}
      end

      assert %{"kinds" => %{"volumes" => 20_971_520, "seeds" => 20_971_520}} =
               Disk.measure(base, %{}, run: run)
    end

    # A ticket's command copy is a volume like the ticket volume it is swept with, and the report
    # has one line for both (`docs/design/worker-tier.md` § The command copy).
    test "counts the command copies under volumes, with the ticket volumes", %{base: base} do
      File.mkdir_p!(Path.join(base, "volumes/ticket/1"))
      File.mkdir_p!(Path.join(base, "volumes/command/5f0a6d1e-0000-4000-8000-000000000001"))

      run = fn "du", argv, _opts ->
        path = List.last(argv)

        {"#{cond do
           path =~ "volumes/ticket/" -> 100
           path =~ "volumes/command/" -> 7
           true -> 0
         end}\t.\n", 0}
      end

      assert %{"kinds" => %{"volumes" => 107}} = Disk.measure(base, %{}, run: run)
    end

    test "never reports a negative rest, however the two tools count", %{base: base} do
      huge = fn "du", _argv, _opts -> {"#{1_000_000_000_000_000}\t.\n", 0} end
      assert %{"kinds" => %{"rest" => 0}} = Disk.measure(base, %{}, run: huge)
    end
  end
end
