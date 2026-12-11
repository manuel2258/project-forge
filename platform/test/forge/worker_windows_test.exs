defmodule Forge.WorkerWindowsTest do
  @moduledoc """
  What the platform knows of the Windows build of the worker its release carries
  (`docs/design/worker-windows.md` § Installing): read from the release's `release.env` when the
  platform is built, validated to the shape it should have, and served as a path of its own.
  """

  use ForgeTest.Case, tier: :unit

  import Forge.MachinesFixtures, only: [put_windows_release: 0, put_windows_release: 1]

  alias Forge.WorkerWindows

  test "is what the platform was built knowing, and the download is its own path" do
    put_windows_release()

    assert %{
             version: "0.32.0",
             build: "winbuild0001",
             size: 31_457_280,
             file: "forge-worker-windows-0.32.0.zip"
           } = WorkerWindows.release()

    assert WorkerWindows.download_path() == "/assets/forge-worker-windows-0.32.0.zip"
  end

  test "is nil on a node that carries none, and so is the download" do
    put_windows_release(nil)

    assert WorkerWindows.release() == nil
    assert WorkerWindows.download_path() == nil
  end

  # Each value ends up in a link or a sentence a person reads, so one that is not the shape it
  # should have is no release rather than something to quote.
  test "is nil when any value is not the shape it should have" do
    for bad <- [
          %{"build" => "short"},
          %{"build" => "WINBUILD0001"},
          %{"version" => "not-a-version"},
          %{"sha256" => String.duplicate("g", 64)},
          %{"sha256" => String.duplicate("b", 63)},
          %{"size" => "0"},
          %{"size" => "12 && poweroff"},
          %{"file" => "../../etc/passwd"},
          %{"file" => "forge-worker-windows-0.32.0.zip/../x.zip"},
          %{"file" => "other.zip"},
          %{"file" => "forge-worker-windows-0.32.0.exe"}
        ] do
      put_windows_release(bad)
      assert WorkerWindows.release() == nil, "accepted #{inspect(bad)}"
    end
  end

  test "the checksum is shortened to its first six digits and its last four" do
    sha = "3f9c41" <> String.duplicate("0", 54) <> "a71e"
    assert WorkerWindows.short_sha(sha) == "3f9c41…a71e"
  end
end
