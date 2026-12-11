defmodule ForgeWorker.NamesTest do
  @moduledoc """
  The names a Windows worker turns into file paths, held to Windows' own rules by the code that
  joins them (`docs/design/worker-windows.md` § Names are checked with Windows' rules, criterion 41 of ticket 101): no drive, no
  `..`, no network path, no backslash in a name that is one segment, no `name:stream`, no reserved
  device name with or without an extension, no trailing dot or space — each refused with the
  rule's name, never rewritten.

  Pure: `Names.join/4` takes the operating system as an argument, so the rules are held on Linux
  without a Windows machine. `join/3`, which asks the host, is held through the overlay.
  """

  use ForgeTest.Case, tier: :unit

  alias ForgeWorker.Names

  @base "C:/forge/work/jobs/j1/out"

  defp refused(name, kind \\ :segment), do: Names.join(:windows, @base, name, kind)

  defp assert_refused(name, rule, kind \\ :segment) do
    assert {:error, reason} = refused(name, kind)
    assert reason =~ rule, "#{inspect(name)}: #{reason}"
    assert reason =~ "refused on Windows"
    reason
  end

  describe "a name Windows accepts" do
    test "is joined as it was given, umlauts and spaces included" do
      for name <- [
            "parity.md",
            "Ärger.vb",
            "Übersicht (1).vb",
            "a.b.c",
            "com10.txt",
            "COM0",
            ".gitignore"
          ] do
        assert refused(name) == {:ok, @base <> "/" <> name}, name
      end
    end

    test "a path of segments is joined as one" do
      assert refused("Ärger/Übersicht.vb", :path) == {:ok, @base <> "/Ärger/Übersicht.vb"}
    end
  end

  describe "refuses, naming the rule" do
    test "a name that is empty or is not text" do
      assert_refused("", "it is empty")
      assert {:error, reason} = refused(nil)
      assert reason == "a name is refused on Windows: it is empty"
      assert_refused(<<0xFF, 0xFE>>, "it is not valid text")
    end

    test "a drive letter, however it is spelt" do
      for name <- ["C:", "C:/x", "c:x", "Z:\\x"] do
        assert_refused(name, "it names a drive", :path)
      end
    end

    test "a network path, with either slash" do
      assert_refused("\\\\server\\share\\x", "it names a network path", :path)
      assert_refused("//server/share/x", "it names a network path", :path)
    end

    test "an absolute path" do
      assert_refused("/etc/passwd", "it is an absolute path", :path)
      assert_refused("\\Windows", "it is an absolute path", :path)
    end

    test "`..`, `.` and an empty segment, in any place of a path" do
      assert_refused("..", "it holds `..`")
      assert_refused("a/../b", "it holds `..`", :path)
      assert_refused("a/./b", "it holds `.`", :path)
      assert_refused("a//b", "it holds an empty segment", :path)
      assert_refused("a/", "it holds an empty segment", :path)
    end

    test "a separator in a name that is one segment, and a backslash in a path" do
      assert_refused("a/b", "it holds a path separator, and is one name")
      assert_refused("a\\b", "it holds a path separator, and is one name")
      assert_refused("a\\..\\b", "it holds a backslash, which is not a separator here", :path)
    end

    test "an alternate data stream" do
      assert_refused("file.txt:hidden", "it holds `:`")
      assert_refused("a/file.txt:hidden", "it holds `:`", :path)
    end

    test "each of < > \" | ? * and a control character" do
      for char <- ~w(< > " | ? *) do
        assert_refused("a" <> char <> "b", "it holds one of < > \" | ? *")
      end

      assert_refused("a\u0001b", "it holds a control character")
      assert_refused("a\nb", "it holds a control character")
      assert_refused("a\u007Fb", "it holds a control character")
    end

    test "a trailing dot or space, which Windows drops" do
      assert_refused("report.", "it ends with a dot or a space")
      assert_refused("report ", "it ends with a dot or a space")
    end

    test "a device name in any case, with or without an extension" do
      devices =
        ~w(CON PRN AUX NUL COM1 COM9 LPT1 LPT9 CONIN$ CONOUT$ COM¹ COM² COM³ LPT¹ LPT² LPT³)

      for device <- devices,
          name <- [device, String.downcase(device), device <> ".txt", "x/" <> device] do
        assert_refused(name, "it is a reserved device name", :path)
      end

      # What Windows trims before it looks, and what follows the first dot.
      assert_refused("NUL  .txt", "it is a reserved device name")
      assert_refused("Con.tar.gz", "it is a reserved device name")
    end

    test "tells a name that breaks several the first rule of the note" do
      # The drive before the stream, the stream before the trailing dot.
      assert_refused("C:x.", "it names a drive", :path)
      assert_refused("file:b.", "it holds `:`")
    end

    test "never rewrites: what is refused is an error and no path" do
      assert {:error, _reason} = refused("nul.md")
      assert {:error, _reason} = refused("a:b")
    end
  end

  describe "on Linux" do
    test "nothing is added: the name is joined as Path.join/2 does, whatever it holds" do
      for name <- ["nul.md", "a:b", "C:x", "a.", "Ärger.vb", "..", "x\\y"] do
        assert Names.join(:linux, "/base", name, :segment) == {:ok, Path.join("/base", name)}
        assert Names.check(:linux, name, :segment) == :ok
      end
    end
  end

  describe "join/3 asks the host" do
    test "a Windows host refuses what a Linux one joins" do
      assert Names.join("/base", "nul.md", :segment) == {:ok, "/base/nul.md"}

      ForgeTest.Config.put(:forge_worker, :host_os, :windows)

      assert {:error, reason} = Names.join("/base", "nul.md", :segment)
      assert reason =~ "it is a reserved device name"

      assert_raise ArgumentError, ~r/reserved device name/, fn ->
        Names.join!("/base", "nul.md", :segment)
      end

      assert Names.join!("/base", "ok.md", :segment) == "/base/ok.md"
    end
  end
end
