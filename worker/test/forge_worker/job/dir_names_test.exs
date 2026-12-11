defmodule ForgeWorker.Job.DirNamesTest do
  @moduledoc """
  Where a name that came from outside becomes a path in the job directory, Windows' rules are
  applied by the code that makes the path (`docs/design/worker-windows.md` § Names are checked with
  Windows' rules, criterion 41 of ticket 101): a name that is fine on Linux and is a device on
  Windows (`nul.md`, `con`) is refused **at each of these places**, and the same name is accepted
  on a Linux host, which is each test's control.

  `ForgeWorker.NamesTest` holds the rules; this holds that each place asks them. A place that stopped
  going through `ForgeWorker.Names` would pass every test of the rules and open the device.
  """

  use ForgeTest.Case, tier: :unit

  import ForgeWorker.Fixtures

  alias ForgeCore.Job.Spec.Input
  alias ForgeWorker.Job.Dir

  defp windows, do: ForgeTest.Config.put(:forge_worker, :host_os, :windows)

  setup do
    %{root: tmp_dir("names"), spec: spec()}
  end

  describe "the inputs" do
    test "an input named like a device is refused on Windows, and written on Linux",
         %{root: root, spec: spec} do
      spec = %{spec | inputs: [%Input{name: "nul.md", version: 1, content: "x"}]}

      job_dir = Dir.prepare(root, spec)
      assert File.read!(Path.join([job_dir, "inputs", "nul.md"])) == "x"

      windows()
      assert_raise ArgumentError, ~r/nul/i, fn -> Dir.prepare(tmp_dir("names2"), spec) end
    end
  end

  describe "the backlog" do
    defp with_backlog(root, spec) do
      backlog = %{"tickets" => [%{"file" => "nul.md", "content" => "# x\n"}]}
      Dir.prepare(root, spec, backlog: backlog)
    end

    test "a ticket file named like a device is not written on Windows, and is on Linux",
         %{root: root, spec: spec} do
      linux = with_backlog(root, spec)
      assert File.exists?(Path.join([linux, "tickets", "nul.md"]))

      windows()
      job_dir = with_backlog(tmp_dir("names2"), spec)
      refute File.exists?(Path.join([job_dir, "tickets", "nul.md"]))
    end
  end

  describe "what a job wrote" do
    setup %{root: root, spec: spec} do
      spec = %{spec | produces: ["nul.md", "changeset"]}
      job_dir = Dir.prepare(root, spec)
      out = Path.join(job_dir, "out")
      %{spec: spec, job_dir: job_dir, out: out}
    end

    test "a declared document named like a device is invalid on Windows, and read on Linux",
         %{spec: spec, job_dir: job_dir, out: out} do
      File.write!(Path.join(out, "nul.md"), "---\noutcome: done\n---\n# x\n")

      assert %{documents: %{"nul.md" => _}} = Dir.collect(job_dir, spec)

      windows()
      assert %{documents: %{}, invalid: %{"nul.md" => [reason]}} = Dir.collect(job_dir, spec)
      assert inspect(reason) =~ "reserved device name"
    end

    test "a document in a conversation's out/ named like a device is invalid on Windows",
         %{job_dir: job_dir, out: out} do
      File.write!(Path.join(out, "nul.md"), "# x\n")

      assert %{documents: %{"nul.md" => _}} = Dir.documents(job_dir)

      windows()
      assert %{documents: %{}, invalid_documents: %{"nul.md" => reason}} = Dir.documents(job_dir)
      assert reason =~ "reserved device name"
    end

    # A folder is told from a document by `real_folder?/2`, which joins the name like every other
    # site: a name Windows refuses is not a folder there, so it is not quietly left out of the
    # documents as one but is refused as the document it would have to be.
    test "a folder named like a device is a refused document on Windows, and a folder on Linux",
         %{job_dir: job_dir, out: out} do
      File.mkdir_p!(Path.join(out, "nul"))

      assert %{documents: docs, invalid_documents: invalid} = Dir.documents(job_dir)
      assert docs == %{}
      assert invalid == %{}

      windows()
      assert %{documents: %{}, invalid_documents: %{"nul" => reason}} = Dir.documents(job_dir)
      assert is_binary(reason)
    end

    test "a page folder named like a device has no entry on Windows", %{out: out} do
      File.mkdir_p!(Path.join(out, "con"))
      File.write!(Path.join([out, "con", "index.html"]), "<p>")

      assert Dir.page_entry?(out, "con")

      windows()
      refute Dir.page_entry?(out, "con")
    end

    test "a folder named like a device is not a page of a conversation on Windows",
         %{job_dir: job_dir, out: out} do
      File.mkdir_p!(Path.join(out, "aux"))
      File.write!(Path.join([out, "aux", "index.html"]), "<p>")

      assert %{pages: ["aux"]} = Dir.chat_pages(job_dir)

      windows()
      assert %{pages: []} = Dir.chat_pages(job_dir)
    end

    test "a group named like a device, and a file of a group, are refused on Windows",
         %{job_dir: job_dir, out: out} do
      File.mkdir_p!(Path.join(out, "nul"))
      File.write!(Path.join([out, "nul", "a.txt"]), "a")
      File.mkdir_p!(Path.join(out, "shots"))
      File.write!(Path.join([out, "shots", "nul.txt"]), "b")
      opts = [max_bytes: 1024, max_files: 5]

      linux = Dir.stage_groups(job_dir, ["nul", "shots"], tmp_dir("stage-l"), opts)
      assert Enum.map(linux.staged, &elem(&1, 0)) == ["nul/a.txt", "shots/nul.txt"]
      assert linux.invalid == %{}

      windows()
      won = Dir.stage_groups(job_dir, ["nul", "shots"], tmp_dir("stage-w"), opts)
      assert won.staged == []
      assert Enum.sort(Map.keys(won.invalid)) == ["nul/*", "shots/nul.txt"]
      assert Enum.all?(Map.values(won.invalid), &(&1 =~ "reserved device name"))
    end
  end
end
