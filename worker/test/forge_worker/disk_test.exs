defmodule ForgeWorker.DiskTest do
  @moduledoc """
  What fills the disk and what each cleanup freed (`docs/design/worker-tier.md` § The disk
  report): sized without following a link or leaving the filesystem, measured on a schedule and
  after a cleanup, the cleanups remembered across a restart of the worker.

  What runs the machine's own `du` and `df` is `ForgeWorker.DiskE2ETest`.
  """

  use ForgeTest.Case, tier: :integration

  alias ForgeWorker.Disk

  setup do
    base = Path.join(ForgeTest.Case.tmp_dir(), "disk-test-#{System.unique_integer([:positive])}")
    File.mkdir_p!(base)
    on_exit(fn -> File.rm_rf!(base) end)
    %{base: base, path: Path.join(base, "cleanups.json")}
  end

  describe "size/2" do
    test "asks du for one filesystem and no link followed", %{base: base} do
      test = self()

      run = fn "du", argv, _opts ->
        send(test, {:du, argv})
        {"4096\t#{base}\n", 0}
      end

      assert Disk.size(base, run) == 4096

      # `-x` keeps a mount out of the figure and `-P` counts a link as the link: a job owns its own
      # directory and could plant one to somewhere large or private.
      assert_received {:du, ["-s", "-x", "-P", "-B1", "--", ^base]}
    end

    test "counts what it could read when some of a tree was unreadable, which du answers with 1" do
      assert Disk.size("/tmp", fn _cmd, _argv, _opts -> {"500\t/tmp\n", 1} end) == 500
      assert Disk.size("/tmp", fn _cmd, _argv, _opts -> {"500\t/tmp\n", 2} end) == 0
    end
  end

  defp forward(test) do
    receive do
      message -> send(test, message)
    end

    forward(test)
  end

  describe "the process" do
    defp start(context, opts \\ []) do
      test = self()

      # The link, as a process that forwards to the test: a test that restarts the disk process
      # needs two links, and a registered name is global state.
      link = spawn_link(fn -> forward(test) end)

      options =
        [
          name: nil,
          link: link,
          cleanups_path: context.path,
          root: context.base,
          measure: fn root, cleanups, _opts ->
            %{"at" => 1, "kinds" => %{"rest" => 7}, "cleanups" => cleanups, "root" => root}
          end,
          first_ms: 20,
          every_ms: 10_000,
          after_cleanup_ms: 20
        ] ++ opts

      start_supervised!(%{
        id: make_ref(),
        start: {Disk, :start_link, [options]},
        restart: :temporary
      })
    end

    test "measures after the first join and sends it to the link", context do
      name = start(context)
      assert Disk.report(name) == %{}
      Disk.joined(name)
      assert_receive {:disk_report, %{"at" => 1, "kinds" => %{"rest" => 7}}}, 2_000
      assert %{"kinds" => _kinds} = Disk.report(name)
    end

    test "records a cleanup, measures again after it, and says so in the next report", context do
      name = start(context)
      Disk.joined(name)
      assert_receive {:disk_report, _first}, 2_000

      Disk.cleaned("volumes", 3_000, name)

      assert_receive {:disk_report,
                      %{"cleanups" => %{"volumes" => %{"freed" => 3_000, "at" => at}}}},
                     2_000

      assert is_integer(at)
    end

    test "remembers a cleanup across a restart of the worker", context do
      first = start(context)
      Disk.cleaned("jobs", 42, first)
      # A call after the cast, so the write has happened.
      _report = Disk.report(first)
      :ok = GenServer.stop(first)

      second = start(context)
      Disk.joined(second)
      assert_receive {:disk_report, %{"cleanups" => %{"jobs" => %{"freed" => 42}}}}, 2_000
    end

    test "ignores a rule it does not know and a figure that is not a size", context do
      name = start(context)
      Disk.cleaned("secrets", 1, name)
      Disk.cleaned("jobs", -1, name)
      Disk.cleaned("jobs", "lots", name)
      Disk.joined(name)
      assert_receive {:disk_report, %{"cleanups" => cleanups}}, 2_000
      assert cleanups == %{}
      refute File.exists?(context.path)
    end

    # `LinkTest` joins a link whose socket answers only what the test tells it to, and a report
    # pushed to it by the application's own disk process is a call nobody answers: it times out
    # and takes the link with it. So the one the application starts must not report within a suite.
    test "the application's own disk process measures nothing within the length of a suite" do
      state = :sys.get_state(Disk)

      for key <- [:first_ms, :every_ms, :after_cleanup_ms],
          do: assert(Map.fetch!(state, key) >= :timer.hours(1))
    end

    test "says nothing when it is not running", _context do
      assert Disk.cleaned("jobs", 1, :no_such_disk_process) == :ok
      assert Disk.joined(:no_such_disk_process) == :ok
    end
  end
end
