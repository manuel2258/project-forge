defmodule ForgeWorker.Harness.CodexE2ETest do
  @moduledoc """
  What of the Codex driver needs a real `codex` executable: the version and the host beside it,
  asked of a script of the test's own, and which binary the probe runs. The driver's conversation
  with the app-server, scripted, is `ForgeWorker.Harness.CodexTest`.

  **Why end to end.** `Codex.probe/1` runs the executable it is given, `codex --version`, as a
  subprocess, and looks for the `codex-code-mode-host` beside it on a real file system, through
  links and modes only a real directory has; and the shell prefix that delivers a login is a
  `/bin/sh` script, whose writing and removing of `auth.json` only a real shell shows (the in-memory
  process does the same in Elixir, and is held to the prefix's text, not its behaviour).
  """

  use ForgeTest.Case, tier: :e2e

  alias ForgeWorker.Harness.Codex

  # A `codex` that answers `--version` and has no `codex-code-mode-host` where Codex looks for it
  # runs no command at all (`docs/design/codex.md` § On the image): so it has a version, as it does,
  # and a `problem`, which is what keeps a Codex job off the machine (`ForgeWorker.Link`).
  describe "a codex that answers --version" do
    @describetag :tmp_dir

    defp script(path, body) do
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "#!/bin/sh\n#{body}\n")
      File.chmod!(path, 0o755)
      path
    end

    defp codex_in(dir), do: script(Path.join(dir, "codex"), "echo 'codex-cli 9.9.9'")

    defp host_in(dir, mode \\ 0o755),
      do: script(Path.join(dir, "codex-code-mode-host"), "exit 0") |> tap(&File.chmod!(&1, mode))

    test "with the host beside it has no problem", %{tmp_dir: dir} do
      exe = codex_in(dir)
      host_in(dir)

      offer = Codex.probe(codex_executable: exe)
      assert offer.version == "9.9.9"
      refute Map.has_key?(offer, :problem)
    end

    test "with no host beside it has a version and says what is missing", %{tmp_dir: dir} do
      offer = Codex.probe(codex_executable: codex_in(dir))

      assert offer.version == "9.9.9"
      assert offer.problem == "codex-code-mode-host missing beside #{dir}"
    end

    test "with a host the job user cannot run has a problem", %{tmp_dir: dir} do
      exe = codex_in(dir)

      # No exec bit at all, and an exec bit for the owner and the group but not for others: the
      # job runs as another user than the worker's, so the owner's bit is not the one that counts.
      for mode <- [0o644, 0o770] do
        host_in(dir, mode)
        assert Codex.probe(codex_executable: exe).problem =~ "is not executable by the job user"
      end
    end

    test "a directory where the host should be is not a host", %{tmp_dir: dir} do
      exe = codex_in(dir)
      File.mkdir_p!(Path.join(dir, "codex-code-mode-host"))

      assert Codex.probe(codex_executable: exe).problem =~ "missing beside"
    end

    # Codex reads `/proc/self/exe`, so it looks beside the file a link leads to. Looking beside the
    # link would refuse a good install and accept a bad one.
    test "the host is looked for beside where a link leads, not beside the link", %{tmp_dir: dir} do
      whole = Path.join(dir, "pkg/bin")
      codex_in(whole)
      host_in(whole)
      File.mkdir_p!(Path.join(dir, "home/bin"))
      File.ln_s!(Path.join(whole, "codex"), Path.join(dir, "home/bin/codex"))

      refute Map.has_key?(
               Codex.probe(codex_executable: Path.join(dir, "home/bin/codex")),
               :problem
             )

      # A host beside the link and none beside the target.
      bare = Path.join(dir, "bare/bin")
      codex_in(bare)
      File.mkdir_p!(Path.join(dir, "home2/bin"))
      File.ln_s!(Path.join(bare, "codex"), Path.join(dir, "home2/bin/codex"))
      host_in(Path.join(dir, "home2/bin"))

      assert Codex.probe(codex_executable: Path.join(dir, "home2/bin/codex")).problem ==
               "codex-code-mode-host missing beside #{bare}"
    end

    # A `..` after a link is resolved by the kernel against where the link really is. `Path.expand`
    # would collapse it against the path as written and look beside a directory that is not there.
    test "a `..` after a linked directory is not collapsed before the kernel resolves it", %{
      tmp_dir: dir
    } do
      whole = Path.join(dir, "real/a/pkg/bin")
      codex_in(whole)
      host_in(whole)
      File.mkdir_p!(Path.join(dir, "real/a/b/bin"))
      File.ln_s!("../../pkg/bin/codex", Path.join(dir, "real/a/b/bin/codex"))
      File.mkdir_p!(Path.join(dir, "home"))
      File.ln_s!(Path.join(dir, "real/a/b/bin"), Path.join(dir, "home/bin"))

      refute Map.has_key?(
               Codex.probe(codex_executable: Path.join(dir, "home/bin/codex")),
               :problem
             )
    end

    test "a relative link, and a chain of them, are followed", %{tmp_dir: dir} do
      whole = Path.join(dir, "pkg/bin")
      codex_in(whole)
      host_in(whole)
      File.mkdir_p!(Path.join(dir, "a/bin"))
      File.mkdir_p!(Path.join(dir, "b"))
      File.ln_s!("../../pkg/bin/codex", Path.join(dir, "a/bin/codex"))
      File.ln_s!("../a/bin/codex", Path.join(dir, "b/codex"))

      refute Map.has_key?(Codex.probe(codex_executable: Path.join(dir, "b/codex")), :problem)
    end
  end

  # The prefix `command/3` starts Codex with: a login is written to `auth.json` for the process, and
  # **no login given removes the one an earlier process left** — a run swapped from a ChatGPT login to
  # an access token starts again in the same `HOME` (`docs/design/credentials.md` § Swapping a
  # credential in place).
  describe "the shell prefix that delivers a login" do
    @describetag :tmp_dir

    defp through_prefix(dir, auth, program) do
      System.cmd(
        "/bin/sh",
        ["-c", Codex.shell_prefix(), "forge-codex", "/bin/sh", "-c", program],
        env: [{"HOME", dir}, {"FORGE_CODEX_AUTH", auth}],
        stderr_to_stdout: true
      )
    end

    test "writes the login it is given for the process, and the variable is gone", %{tmp_dir: dir} do
      program = ~S(cat "$CODEX_HOME/auth.json"; echo "[${FORGE_CODEX_AUTH-unset}]")

      assert {out, 0} = through_prefix(dir, ~s({"tokens":{}}), program)
      assert out == ~s({"tokens":{}}[unset]\n)
    end

    test "removes the login an earlier process left when it is given none", %{tmp_dir: dir} do
      File.mkdir_p!(Path.join(dir, ".codex"))
      File.write!(Path.join([dir, ".codex", "auth.json"]), ~s({"tokens":{"refresh_token":"old"}}))

      assert {"", 0} = through_prefix(dir, nil, "true")
      refute File.exists?(Path.join([dir, ".codex", "auth.json"]))
    end
  end

  # Claude Code's `FORGE_CLAUDE_EXECUTABLE` arrives as `:executable`. Reading it here made the image
  # probe, and spawn, `claude app-server` as Codex.
  @tag :tmp_dir
  test "its binary is :codex_executable and never Claude Code's :executable", %{tmp_dir: dir} do
    exe = Path.join(dir, "codex")
    File.write!(exe, "#!/bin/sh\necho 'codex-cli 9.9.9'\n")
    File.chmod!(exe, 0o755)

    assert Codex.probe(codex_executable: exe).version == "9.9.9"
    # Named and absent: the default is the `codex` on `PATH`, which a worker image has.
    assert Codex.probe(executable: exe, codex_executable: "/nonexistent/codex").version == nil
    # Not `== nil`: with no `:codex_executable` the probe asks `codex` on the PATH, and a worker
    # image puts a real one there, so the gate's own command machine answers with its version.
    # What must not answer is the binary handed as `:executable`.
    refute Codex.probe(executable: exe).version == "9.9.9"

    {_exe, args, _env} = Codex.command(nil, "/j", executable: "/opt/claude")
    refute "/opt/claude" in args
    assert "codex" in args
  end
end
