defmodule ForgeWorker.Names do
  @moduledoc """
  Names that arrive from outside — a command's `run:` script, a document's, an attachment's or a
  produced file's name, a path the copy explorer is asked for — and become a path on this machine
  (`docs/design/worker-windows.md` § Names are checked with Windows' rules, criterion 41 of ticket 101).

  **The code that checks a name is the code that joins it.** `join/3` is the one door: it checks
  with the rules of the machine's own file system and returns the joined path, so what was checked
  is what is opened, and a caller that wants both does not write them as two steps that can drift
  (`CLAUDE.md` § Rules: a guard must use the same model as the operation it guards).

  **On Windows the rules are Windows'**, which are not Linux's: a drive letter, `..`, a network
  path (`\\\\server\\share`, `//server/share`), a backslash inside what is one segment, `name:stream`
  (an alternate data stream: `file.txt:hidden` is a second file), the characters `<>"|?*` and the
  control characters, a reserved device name (`CON`, `PRN`, `AUX`, `NUL`, `COM1`–`COM9`,
  `LPT1`–`LPT9` and the superscript forms `COM¹`–`COM³`, `LPT¹`–`LPT³`, `CONIN$`, `CONOUT$`, in any case, **with or without an extension**: `nul.txt` is
  `NUL`), and a trailing dot or space, which Windows silently drops and so makes two names one. A
  name that breaks a rule is **refused with the rule's name and never rewritten** into another.

  **On Linux nothing is added here.** The sites that join a name keep the checks they always had
  (`ForgeCore.Workflow.valid_name?/1`, the lexical check of a backlog entry, the explorer's
  `ForgeCore.Explore.path_ok?/1`), and `join/3` is `Path.join/2` after them: a Linux worker behaves
  as it did (criterion 19).

  `kind` is `:segment`, a name that is one path segment (a document, an attachment, a script), or
  `:path`, a relative path of segments joined by `/` (what the explorer is asked for).
  """

  alias ForgeWorker.Host

  @type kind :: :segment | :path

  # The superscript digits are devices too: Windows reads `COM¹` as `COM1`.
  @reserved ~w(CON PRN AUX NUL CONIN$ CONOUT$) ++
              Enum.map(1..9, &"COM#{&1}") ++
              Enum.map(1..9, &"LPT#{&1}") ++
              ~w(COM¹ COM² COM³ LPT¹ LPT² LPT³)

  @forbidden_chars ~c(<>"|?*:)

  @doc """
  `{:ok, joined}` when `name` is acceptable under this machine's rules, else
  `{:error, reason}` with the reason as a sentence naming the rule.
  """
  @spec join(Path.t(), String.t(), kind()) :: {:ok, Path.t()} | {:error, String.t()}
  def join(base, name, kind) when kind in [:segment, :path] do
    join(Host.os(), base, name, kind)
  end

  @doc "`join/3` for the named operating system, which is what the unit tests call."
  @spec join(:linux | :windows, Path.t(), String.t(), kind()) ::
          {:ok, Path.t()} | {:error, String.t()}
  def join(:linux, base, name, _kind), do: {:ok, Path.join(base, name)}

  def join(:windows, base, name, kind) do
    with :ok <- check(:windows, name, kind), do: {:ok, Path.join(base, name)}
  end

  @doc "As `join/3`, and a name that is refused raises `ArgumentError` with the reason."
  @spec join!(Path.t(), String.t(), kind()) :: Path.t()
  def join!(base, name, kind) do
    case join(base, name, kind) do
      {:ok, path} -> path
      {:error, reason} -> raise ArgumentError, reason
    end
  end

  @doc """
  `:ok` or `{:error, reason}` for `name` under the rules of `os`. On Linux always `:ok`: the
  caller's own check is the Linux rule.
  """
  @spec check(:linux | :windows, String.t(), kind()) :: :ok | {:error, String.t()}
  def check(:linux, _name, _kind), do: :ok

  def check(:windows, name, kind) do
    cond do
      not is_binary(name) or name == "" ->
        refuse(name, "it is empty")

      not String.valid?(name) ->
        refuse(name, "it is not valid text")

      true ->
        windows_rules(name, kind)
    end
  end

  defp windows_rules(name, kind) do
    cond do
      String.starts_with?(name, ["\\\\", "//"]) ->
        refuse(name, "it names a network path")

      Regex.match?(~r/\A[A-Za-z]:/, name) ->
        refuse(name, "it names a drive")

      String.starts_with?(name, ["/", "\\"]) ->
        refuse(name, "it is an absolute path")

      kind == :segment and String.contains?(name, ["/", "\\"]) ->
        refuse(name, "it holds a path separator, and is one name")

      kind == :path and String.contains?(name, "\\") ->
        refuse(name, "it holds a backslash, which is not a separator here")

      true ->
        name |> String.split("/") |> Enum.find_value(:ok, &segment_error(name, &1))
    end
  end

  # The first rule one segment of the name breaks, as `{:error, reason}`, or nil. Three groups, in
  # the order the rules are listed in the note, so that a name breaking several is told the first.
  defp segment_error(name, segment) do
    case shape_rule(segment) || character_rule(segment) || ending_rule(segment) do
      nil -> nil
      why -> refuse(name, why)
    end
  end

  defp shape_rule(""), do: "it holds an empty segment"
  defp shape_rule(".."), do: "it holds `..`"
  defp shape_rule("."), do: "it holds `.`"
  defp shape_rule(_segment), do: nil

  defp character_rule(segment) do
    chars = String.to_charlist(segment)

    cond do
      Enum.any?(chars, &(&1 < 32 or &1 == 127)) -> "it holds a control character"
      String.contains?(segment, ":") -> "it holds `:`, which names a stream or a drive"
      Enum.any?(chars, &(&1 in @forbidden_chars)) -> ~s(it holds one of < > " | ? *)
      true -> nil
    end
  end

  defp ending_rule(segment) do
    cond do
      String.ends_with?(segment, [".", " "]) ->
        "it ends with a dot or a space, which Windows drops"

      reserved?(segment) ->
        "it is a reserved device name"

      true ->
        nil
    end
  end

  # `CON`, `con.txt` and `Con.tar.gz` are all the console; so is `NUL  .txt`, whose base Windows
  # trims. The base is what is before the first dot.
  defp reserved?(segment) do
    base = segment |> String.split(".", parts: 2) |> hd() |> String.trim_trailing(" ")
    String.upcase(base) in @reserved
  end

  defp refuse(name, why) when is_binary(name),
    do: {:error, "the name #{inspect(name)} is refused on Windows: #{why}"}

  defp refuse(_name, why), do: {:error, "a name is refused on Windows: #{why}"}
end
