defmodule ForgeWorker.ConfigBashTest do
  @moduledoc """
  Where a Windows worker finds bash (`docs/design/worker-windows.md` § Prerequisites and their minimums): the
  bash that came with the machine's Git, named from `git --exec-path`, and remembered once found.
  The path arithmetic is pure and is held here against the text a real machine prints; asking git is
  `ForgeWorker.WindowsHelperE2ETest`'s.
  """

  use ForgeTest.Case, tier: :unit

  alias ForgeWorker.Config

  describe "bash_in_git_root/1" do
    test "a 64-bit Git for Windows keeps bash in bin beside mingw64" do
      assert Config.bash_in_git_root("C:/Program Files/Git/mingw64/libexec/git-core\n") ==
               "C:/Program Files/Git/bin/bash.exe"
    end

    test "a 32-bit install and backslashes name the same place" do
      assert Config.bash_in_git_root("C:\\Git\\mingw32\\libexec\\git-core") ==
               "C:/Git/bin/bash.exe"

      assert Config.bash_in_git_root("C:/Git/libexec/git-core") == "C:/Git/bin/bash.exe"
    end

    test "a path that starts at the root keeps its slash" do
      assert Config.bash_in_git_root("/usr/libexec/git-core") == "/usr/bin/bash.exe"
    end

    test "an exec path with no libexec in it names no bash" do
      assert Config.bash_in_git_root("/usr/lib/git-core") == nil
    end
  end

  describe "bash/0" do
    test "is nothing on Linux, whatever was remembered" do
      Config.remember(:bash, "C:/Git/bin/bash.exe")

      assert Config.bash() == nil
    end

    test "on Windows a setting wins" do
      ForgeTest.Config.put(:forge_worker, :host_os, :windows)
      ForgeTest.Config.put(:forge_worker, :bash, "D:/tools/bash.exe")
      assert Config.bash() == "D:/tools/bash.exe"
    end

    test "on Windows a remembered answer is not asked for again, and 'none' is an answer" do
      ForgeTest.Config.put(:forge_worker, :host_os, :windows)
      ForgeTest.Config.put(:forge_worker, :system_env, %{})

      Config.remember(:bash, "C:/Git/bin/bash.exe")
      assert Config.bash() == "C:/Git/bin/bash.exe"

      Config.remember(:bash, nil)
      assert Config.bash() == nil
    end
  end
end
