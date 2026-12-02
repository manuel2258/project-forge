defmodule ForgeWorker.LogE2ETest do
  @moduledoc """
  This machine's lines for its log on the platform (`docs/design/worker-log.md`): what a line
  carries, how many are held while the platform is away, and the seed's two lines — which come
  from a job's own process and reach the link by name.

  Not async: the test stands in for the link by taking its registered name.

  **Why end to end.** A seed is fetched and unpacked by the machine's own `tar`, a subprocess, and
  the test reads the line that tells the platform it was. The scan of the worker's own source for
  the types it sends reads the source tree from disk.
  """

  use ForgeTest.Case, tier: :e2e

  import ForgeWorker.Fixtures

  alias ForgeWorker.Job.Seed

  defp standing_in_for_the_link(_context) do
    # This test's process is the link for the processes it starts (`ForgeWorker.Log` asks the overlay),
    # not the registered name, which `JobLinesTest` holds while it runs beside this module.
    ForgeTest.Config.put(:forge_worker, :link, self())
    :ok
  end

  # A seed that could not be had is why the job after it is slow, and nothing on the platform
  # said so until this line.
  describe "a seed" do
    setup :standing_in_for_the_link

    setup do
      ForgeTest.Config.put(:forge_worker, :platform_url, "http://platform.test")

      on_exit(fn ->
        ForgeTest.Config.delete(:forge_worker, :req_options)
        ForgeTest.Config.delete(:forge_worker, :platform_url)
      end)

      %{root: tmp_dir("root"), job_id: uuid()}
    end

    defp seeded(job_id),
      do: %{"job_id" => job_id, "seed" => %{"key" => "seed/demo/sha256-abc", "token" => "t"}}

    test "fetched is a line, tied to the job that fetched it", %{root: root, job_id: job_id} do
      dir = tmp_dir("published")
      File.write!(Path.join(dir, "warm.o"), "compiled\n")
      tarball = Path.join(tmp_dir("tar"), "seed.tar.gz")
      {_out, 0} = System.cmd("tar", ["-czf", tarball, "-C", dir, "."])
      body = File.read!(tarball)

      ForgeTest.Config.put(:forge_worker, :req_options,
        plug: fn conn -> Plug.Conn.send_resp(conn, 200, body) end
      )

      assert Seed.ensure(seeded(job_id), root)

      assert_receive {:log, %{"type" => "seed.fetched", "level" => "info"} = entry}
      assert entry["job_id"] == job_id
      assert entry["message"] =~ ~r/fetched seed seed\/demo\/sha256-abc in \d+ms/
    end
  end

  describe "the types it sends" do
    # The platform keeps a type only if it is lower-case words and dots of at most 64 bytes, and
    # stores anything else as `unknown` (`docs/design/worker-log.md` § The `log` message).
    # `machine.not_rebooting` was sent for a whole branch and arrived as `unknown`, which no test on
    # either side could see: the worker's tests check what it sends and the platform's what it
    # keeps. So every type a `Log.line/4` call in the worker's source names is held to the
    # platform's rule here — which is only every type sent while each call names its type as a
    # literal, and so that is held too.
    setup do
      sources =
        for path <- Path.wildcard(Path.expand("../../lib/**/*.ex", __DIR__)), do: File.read!(path)

      %{sources: sources}
    end

    test "every one is lower-case words and dots, so the platform keeps it", %{sources: sources} do
      types =
        for source <- sources,
            [_call, type] <- Regex.scan(~r/Log\.line\(\s*"([^"]+)"/, source),
            do: type

      assert "machine.unhealthy" in types, "the scan found none of the types it knows are sent"

      assert Enum.reject(types, &(&1 =~ ~r/\A[a-z]+(\.[a-z]+)*\z/ and byte_size(&1) <= 64)) ==
               []
    end

    test "every one is named where it is sent, so the scan above sees it", %{sources: sources} do
      assert for(
               source <- sources,
               [call] <- Regex.scan(~r/Log\.line\(\s*[^"\s]/, source),
               do: call
             ) == []
    end
  end
end
