defmodule ForgeWeb.WorkersWindowsLiveTest do
  @moduledoc """
  A Windows machine's row on Machines (`docs/design/ui.md` § The machines view, option A of the
  workbench page, `docs/design/worker-windows.md`): Windows in the line that says where a machine
  comes from, its tools beside Claude Code, why it takes no job, one update line in place of the
  switch and *Update now*, and a Linux row unchanged beside it.
  """

  use ForgeWeb.ConnCase, tier: :integration

  import Forge.ImageBuildsFixtures, only: [put_release: 0]
  import Forge.MachinesFixtures
  import Phoenix.LiveViewTest

  alias Forge.Workers
  alias ForgeWeb.{WorkersLive, WorkerUpdate}

  setup :register_and_log_in_user

  setup do
    put_release()
    put_windows_release()
    :ok
  end

  defp text(html) do
    html
    |> Floki.parse_fragment!()
    |> Floki.text()
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
  end

  defp row(conn, worker) do
    {:ok, view, _html} = live(conn, ~p"/workers")
    {view, view |> element("#worker-#{worker.id}") |> render()}
  end

  defp windows(user, opts \\ []) do
    worker = windows_machine_fixture(user, opts)
    :ok = Workers.connected(worker.id)
    Workers.get!(worker.id)
  end

  describe "where it comes from" do
    test "says windows in the grey line, and a Linux permanent machine does not", %{
      conn: conn,
      user: user
    } do
      project =
        Forge.ForgeFixtures.project_fixture(%{name: "bv"}) |> Forge.ForgeFixtures.join!(user)

      worker = windows(user)
      {:ok, _} = Workers.assign(user, worker.id, project.id)

      {:ok, linux, _token} =
        Workers.create(%{provider: "fake", managed: false, user_id: user.id})

      {:ok, _} = Workers.assign(user, linux.id, project.id)

      {_view, html} = row(conn, worker)
      assert html =~ "permanent · windows · bv"

      {_view, html} = row(conn, linux)
      assert html =~ "permanent · bv"
      refute html =~ "permanent · windows"
    end

    test "the helper says it for both pages that draw the line" do
      assert WorkersLive.where_from({:direct, []}, :windows) == "permanent · windows · no project"
      assert WorkersLive.where_from({:direct, []}) == "permanent · no project"
      assert WorkersLive.where_from({:template, "t", []}, :linux) == "t · no project"
    end
  end

  describe "its tools" do
    test "are listed by name with their versions, beside Claude Code", %{conn: conn, user: user} do
      worker = windows(user)
      {view, _html} = row(conn, worker)

      assert text(view |> element("#tool-#{worker.id}-git") |> render()) == "Git 2.47.1"
      assert text(view |> element("#tool-#{worker.id}-git-lfs") |> render()) == "Git LFS 3.6.1"
      assert text(view |> element("#tool-#{worker.id}-bash") |> render()) == "bash 5.2.37"
      refute has_element?(view, "#worker-#{worker.id}-prerequisites")
      refute has_element?(view, "#tool-#{worker.id}-git.text-danger")
    end

    test "one below its minimum is in danger, and the row says the machine takes no job", %{
      conn: conn,
      user: user
    } do
      worker = windows(user, prerequisites: windows_tools_lfs_old())
      {view, _html} = row(conn, worker)

      assert has_element?(view, "#tool-#{worker.id}-git-lfs .text-danger", "3.1.4")
      refute has_element?(view, "#tool-#{worker.id}-git .text-danger")

      line = view |> element("#worker-#{worker.id}-prerequisites") |> render()

      assert text(line) ==
               "takes no job: git lfs 3.1.4 is below 3.4; install a newer Git for Windows"

      assert line =~
               ~s(title="takes no job: git lfs 3.1.4 is below 3.4; install a newer Git for Windows")

      assert line =~ "text-danger"
      # It wraps (the fix is in it, and a phone would cut it at "install a newer Git for ...").
      assert line =~ "overflow-wrap:anywhere"
      refute line =~ "truncate"
    end

    test "says what is missing, and what to do, for each tool and each way", %{user: user} do
      tools = [
        %{"name" => "git", "version" => nil, "minimum" => "2.47", "problem" => "missing"},
        %{"name" => "bash", "version" => "5.0", "minimum" => "5.2", "problem" => "old"},
        %{"name" => "claude", "version" => nil, "minimum" => "2.1", "problem" => "missing"},
        %{"name" => "core limit", "version" => "64", "problem" => "failed", "detail" => "above 8"}
      ]

      worker = windows(user, prerequisites: tools)

      assert WorkersLive.prerequisites_line(worker) ==
               "takes no job: git is not installed, bash 5.0 is below 5.2, " <>
                 "claude is not installed, the core limit could not be set: above 8; " <>
                 "install Git for Windows, install a newer Git for Windows, install Claude Code"
    end

    test "a Windows machine with its tools in order says nothing, and neither does a Linux one",
         %{
           user: user
         } do
      assert WorkersLive.prerequisites_line(windows(user)) == nil

      {:ok, linux, _token} = Workers.create(%{provider: "fake", managed: false, user_id: user.id})
      assert WorkersLive.prerequisites_line(linux) == nil
    end

    test "a long reason is clipped in the line, and the whole of it is in the title", %{
      user: user
    } do
      reason = "the processor group is " <> String.duplicate("x", 200)

      worker =
        windows(user,
          prerequisites: [
            %{"name" => "core limit", "version" => "4", "problem" => "failed", "detail" => reason}
          ]
        )

      line = WorkersLive.prerequisites_line(worker)
      whole = WorkersLive.prerequisites_line(worker, clip: nil)

      assert line ==
               "takes no job: the core limit could not be set: " <>
                 String.slice(reason, 0, 59) <> "…"

      assert whole == "takes no job: the core limit could not be set: " <> reason
    end

    test "what a machine sent is drawn escaped, clipped to a line, with the whole in the title",
         %{
           conn: conn,
           user: user
         } do
      hostile = "<script>alert(1)</script>" <> String.duplicate("x", 200)

      worker =
        windows(user,
          prerequisites: [
            %{"name" => "git lfs", "version" => hostile, "minimum" => "3.4", "problem" => "old"}
          ]
        )

      {view, html} = row(conn, worker)

      refute html =~ "<script>alert(1)"
      assert html =~ "&lt;script&gt;alert(1)"
      assert has_element?(view, "#tool-#{worker.id}-git-lfs.truncate[title]")
    end
  end

  describe "its update line" do
    test "has no switch and no Update now, and says it is updated by hand when current", %{
      conn: conn,
      user: user
    } do
      worker = windows(user)
      {view, _html} = row(conn, worker)

      refute has_element?(view, "#update-auto-#{worker.id}")
      refute has_element?(view, "#update-now-#{worker.id}")

      line = view |> element("#update-line-#{worker.id}") |> render()
      assert text(line) == "updated by hand · on this platform's release"
      assert line =~ "text-ink-3"
      refute line =~ "text-warning"
      refute has_element?(view, "#update-download-#{worker.id}")
    end

    # The platform never updates a Windows machine, so the line about an update the platform is
    # doing (or is waiting to do) is never drawn for one: the same machine as a Linux one, with
    # the same differing build, is the control.
    test "is the only update line: the platform's own is never drawn for a Windows machine", %{
      user: user
    } do
      worker = windows(user, build: "oldoldoldold")

      assert WorkerUpdate.line(worker, true) == nil
      assert WorkerUpdate.line(%{worker | os: :linux}, true) != nil
    end

    test "is in warning, with the link and the shortened checksum, when it is a release behind",
         %{
           conn: conn,
           user: user
         } do
      worker = windows(user, build: "oldoldoldold")
      {view, html} = row(conn, worker)

      line = view |> element("#update-line-#{worker.id}") |> render()

      expected =
        "update to 0.32.0 by hand: download the Windows build, sha256 3f9c41…a71e, " <>
          "and restart the worker"

      assert text(line) == expected
      assert line =~ "text-warning"
      assert line =~ ~s(title="#{expected}")

      assert has_element?(
               view,
               ~s(#update-download-#{worker.id}[href="/assets/forge-worker-windows-0.32.0.zip"]),
               "download the Windows build"
             )

      # The head keeps today's flag.
      assert html =~ "other build"
      assert has_element?(view, "#worker-#{worker.id} .machine-flag.text-warning", "other build")
    end

    test "says so when the platform carries no Windows build", %{conn: conn, user: user} do
      put_windows_release(nil)
      worker = windows(user)
      {view, html} = row(conn, worker)

      assert text(view |> element("#update-line-#{worker.id}") |> render()) ==
               "updated by hand · this platform carries no Windows build"

      refute html =~ "other build"
    end

    test "is for a Windows row only: a Linux permanent machine keeps its switch", %{
      conn: conn,
      user: user
    } do
      {:ok, linux, _token} = Workers.create(%{provider: "fake", managed: false, user_id: user.id})

      {:ok, linux} =
        Workers.update(linux, %{
          protocol: ForgeCore.WorkerProtocol.current(),
          build: "oldoldoldold"
        })

      {view, _html} = row(conn, linux)
      assert has_element?(view, "#update-auto-#{linux.id}")
    end

    test "the switch posted by hand is refused in words", %{user: user} do
      worker = windows(user)

      assert {:error, "A Windows machine is updated by hand."} =
               WorkerUpdate.set_automatic(user, %{"id" => worker.id, "on" => "false"})

      assert WorkerUpdate.ending(worker, true) == "update it by hand"
    end
  end

  describe "its disk" do
    test "has no Nix store in its breakdown, and no cleanup for one", %{conn: conn, user: user} do
      worker = windows(user)

      {:ok, _} =
        Workers.update(worker, %{
          disk_report: %{
            "kinds" => %{"volumes" => 1024, "jobs" => 2048, "rest" => 4096},
            "cleanups" => %{}
          },
          disk_reported_at: DateTime.utc_now(:second)
        })

      {view, _html} = row(conn, worker)
      breakdown = view |> element("#breakdown-#{worker.id}") |> render() |> text()

      assert breakdown =~ "ticket volumes 1 KiB"
      refute breakdown =~ "Nix store"
      refute breakdown =~ "Nix store collected"
      assert breakdown =~ "ticket volumes swept: not run since boot"
    end
  end

  describe "New machine" do
    test "asks nothing new, and its note says what a Windows PC does, with the download link", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/workers")
      view |> element("#new-machine") |> render_click()
      refute has_element?(view, "#mint-form select[name=os]")
      view |> element("#mint-form") |> render_submit(%{"project" => ""})

      note = view |> element("#minted-windows") |> render()
      assert text(note) =~ "For a Windows PC, put the same file beside the Windows worker"
      assert text(note) =~ "the environment is the same for both"

      assert has_element?(
               view,
               ~s(#minted-windows-download[href="/assets/forge-worker-windows-0.32.0.zip"])
             )
    end

    test "without a Windows build, the note has no link", %{conn: conn} do
      put_windows_release(nil)
      {:ok, view, _html} = live(conn, ~p"/workers")
      view |> element("#new-machine") |> render_click()
      view |> element("#mint-form") |> render_submit(%{"project" => ""})

      assert has_element?(view, "#minted-windows")
      refute has_element?(view, "#minted-windows-download")
    end
  end
end
