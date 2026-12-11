defmodule ForgeWorker.Job.Script do
  @moduledoc """
  How a command's script is started (`docs/design/worker-windows.md` § Scripts by extension,
  criterion 14 of ticket 101).

  **On Linux the script is the executable**: it is written as `command`, made executable and run
  by its own shebang, exactly as it always was (`launcher/4` answers `{script, args}`).

  **On Windows a script is started by its extension**, and the worker does not guess:

    * `.sh` — the configured bash (`ForgeWorker.Config.bash/0`), with the script's path as its
      first argument and in the forward-slash form bash reads;
    * `.ps1` — `powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File`:
      Windows PowerShell 5.1, which every Windows has;
    * `.cmd` and `.bat` — `cmd.exe /d /c`, **with every argument that holds one of cmd's
      metacharacters refused** (`"`, `%`, `^`, `&`, `|`, `<`, `>`, `!`, a newline): cmd reads those
      in the command line itself, after the program that started it has quoted its arguments, so no
      quoting the worker does is a defence, and an argument that could end the command and begin
      another is refused with the reason instead;
    * `.exe` — the file itself, which is why a script's bytes may not be text (the spec's
      `script_base64`, `bytes/1`).

  Any other extension, or none, ends the command with a reason that names the extension and the
  ones that work (`refusal/1`), before anything is started. The file is written as `command` plus
  the extension, because Windows decides what a file is by its name.
  """

  alias ForgeWorker.{Config, Host}

  @extensions ~w(.sh .ps1 .cmd .bat .exe)
  @cmd_metacharacters ["\"", "%", "^", "&", "|", "<", ">", "!", "\n", "\r"]

  @powershell_flags ~w(-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File)

  @doc "The extensions a script may have on Windows, lower case, with their dot."
  @spec extensions() :: [String.t()]
  def extensions, do: @extensions

  @doc "The extension of the script `run` names, lower case, `\"\"` for none."
  @spec extension(String.t() | nil) :: String.t()
  def extension(nil), do: ""
  def extension(run), do: run |> Path.extname() |> String.downcase()

  @doc """
  The name the script is written under in the job directory on `os`: `command` on Linux,
  `command<ext>` on Windows when the extension is one that can be started. **Any other
  extension is left off**: that script is refused before anything is started (`refusal/1`), and an
  extension taken from the repository's text (`run.a:b`) must never become part of a file name.
  """
  @spec file_name(:linux | :windows, String.t() | nil) :: String.t()
  def file_name(:linux, _run), do: "command"

  def file_name(:windows, run) do
    ext = extension(run)
    if ext in @extensions, do: "command" <> ext, else: "command"
  end

  @doc "The script's bytes: its text, or the bytes `script_base64` carries (an `.exe`'s)."
  @spec bytes(map()) :: binary()
  def bytes(%{"script_base64" => encoded}) when is_binary(encoded), do: Base.decode64!(encoded)
  def bytes(%{"script" => script}) when is_binary(script), do: script

  @doc """
  The reason a script cannot be started, as the person reads it: *cannot start `run.py` on
  Windows: the extension `.py` is not one of .sh, .ps1, .cmd, .bat, .exe*.
  """
  @spec refusal(String.t() | nil) :: String.t()
  def refusal(run) do
    name = Path.basename(run || "")
    listed = Enum.join(@extensions, ", ")

    case extension(run) do
      "" ->
        "cannot start `#{name}` on Windows: it has no extension, and it must be one of #{listed}"

      ext ->
        "cannot start `#{name}` on Windows: the extension `#{ext}` is not one of #{listed}"
    end
  end

  @doc """
  The executable and arguments that start `script` (the path it was written to) with `args` on
  `os`, or `{:error, reason}` when it cannot be started there. `run` is the script's name in the
  repository (its extension decides), `bash` the configured bash.
  """
  @spec launcher(:linux | :windows, String.t(), String.t() | nil, [String.t()], String.t() | nil) ::
          {:ok, {String.t(), [String.t()]}} | {:error, String.t()}
  def launcher(:linux, script, _run, args, _bash), do: {:ok, {script, args}}

  def launcher(:windows, script, run, args, bash) do
    if "" in args do
      # **A refusal, not a dropped argument**: Windows leaves an empty argument out of the command
      # line (`ForgeWorker.Host.no_empty_args!/2`), so the script would be given one fewer and read
      # the rest shifted by one.
      {:error,
       "cannot pass an empty argument to `#{run}` on Windows: the command line drops it, " <>
         "and the script would read the arguments after it shifted by one"}
    else
      launch_by_extension(script, run, args, bash)
    end
  end

  defp launch_by_extension(script, run, args, bash) do
    case extension(run) do
      ".sh" -> sh(script, args, bash)
      ".ps1" -> {:ok, {powershell(), @powershell_flags ++ [native(script)] ++ args}}
      ext when ext in [".cmd", ".bat"] -> cmd(script, args)
      ".exe" -> {:ok, {native(script), args}}
      _other -> {:error, refusal(run)}
    end
  end

  @doc "`launcher/5` for this machine: its operating system and its bash."
  @spec launcher(String.t(), String.t() | nil, [String.t()]) ::
          {:ok, {String.t(), [String.t()]}} | {:error, String.t()}
  def launcher(script, run, args) do
    # Finding bash can run git, so only a `.sh` script asks for it: a refused or a `.ps1` one never
    # needs it.
    bash = if extension(run) == ".sh", do: Config.bash()
    launcher(Host.os(), script, run, args, bash)
  end

  defp sh(_script, _args, nil),
    do:
      {:error,
       "cannot start a .sh script: no bash was found (install Git for Windows or set FORGE_BASH)"}

  defp sh(script, args, bash), do: {:ok, {bash, [String.replace(script, "\\", "/") | args]}}

  defp cmd(script, args) do
    case Enum.find(args, &metacharacter?/1) do
      nil ->
        comspec = Config.system_env("ComSpec") || "cmd.exe"
        {:ok, {comspec, ["/d", "/c", native(script)] ++ args}}

      arg ->
        {:error,
         "cannot pass #{inspect(arg)} to a .cmd or .bat script: it holds one of cmd's " <>
           "metacharacters (\" % ^ & | < > ! or a newline), which cmd would read as a command"}
    end
  end

  @doc "Whether `arg` holds a character cmd.exe reads as syntax. Public for the tests."
  @spec metacharacter?(String.t()) :: boolean()
  def metacharacter?(arg), do: String.contains?(arg, @cmd_metacharacters)

  # Windows PowerShell where Windows keeps it, by its whole path when the system root is known: the
  # program is then the one that ships with the machine and not the first `powershell.exe` a search
  # finds (`forge-job.exe` looks a bare name up on PATH only, never in the job's directory).
  defp powershell do
    case Config.system_env("SystemRoot") do
      root when is_binary(root) and root != "" ->
        native(Path.join([root, "System32", "WindowsPowerShell", "v1.0", "powershell.exe"]))

      _unknown ->
        "powershell.exe"
    end
  end

  defp native(path), do: String.replace(path, "/", "\\")
end
