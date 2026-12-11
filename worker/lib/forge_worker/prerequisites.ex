defmodule ForgeWorker.Prerequisites do
  @moduledoc """
  What a Windows machine must have before it takes a job, found and judged when the worker starts
  (`docs/design/worker-windows.md` § Prerequisites and their minimums, criterion 12 of ticket 101).

  **Four programs**, each asked for its version and held to a minimum the design note states:
  Git for Windows' `git` (2.47), its `git lfs` (3.4) and `bash` (5.2), and Claude Code (2.1) in
  its native build — **the npm `.cmd` wrapper is refused**: a script that is not a program cannot
  be started by the helper, and cmd's quoting is no way to hand an agent its prompt. The minimums
  were chosen, not measured.

  The result is `[%{"name", "version", "minimum", "problem"}]` (and `"detail"`, a reason, when a
  tool has a problem), with `problem` one of `nil`, `"missing"`, `"old"` and `"failed"` — the
  wire's own keys, because the list is sent in `ready` as it stands
  (`docs/design/worker-channel.md` § Protocol 20) and drawn by the platform on the machine's row. A
  machine with any `problem` takes no job: the platform keeps it out of placement.

  **The parsing and the comparison are pure**: `parse_version/2` takes what a tool printed,
  `judge/3` and `compare/2` what was found. Only `probe/1` runs anything, and it takes the way it
  runs and finds as options, which is how it is held without a Windows machine.

  **A Linux worker never probes**: `start/0` does nothing there and `report/0` is nil, so a Linux
  `ready` has no `prerequisites` key at all.
  """

  require Logger

  alias ForgeWorker.{Config, Host}

  @minimums [{"git", "2.47"}, {"git lfs", "3.4"}, {"bash", "5.2"}, {"claude", "2.1"}]

  # Each tool is given ten seconds to say its version: a git behind a credential prompt or an
  # antivirus scan that never ends must not hold the worker's start.
  @timeout_ms 10_000

  @type entry :: %{required(String.t()) => String.t() | nil}

  @doc "The minimum version of each tool, as the design note states them: `[{name, minimum}]`."
  @spec minimums() :: [{String.t(), String.t()}]
  def minimums, do: @minimums

  @doc """
  The version a tool printed, or `:error`: `git version 2.47.1.windows.1`, `git-lfs/3.4.0 (GitHub;
  windows amd64; go 1.21.1)`, `GNU bash, version 5.2.26(1)-release (x86_64-pc-msys)`, `2.1.3 (Claude
  Code)`. The first run of digits and dots after the tool's own marker, so a `go 1.21.1` later in
  the line is never taken for it.
  """
  @spec parse_version(String.t(), String.t()) :: {:ok, String.t()} | :error
  def parse_version(name, output) do
    pattern =
      case name do
        "git" -> ~r/git version (\d+(?:\.\d+)*)/
        "git lfs" -> ~r|git-lfs/(\d+(?:\.\d+)*)|
        "bash" -> ~r/version (\d+(?:\.\d+)*)/
        "claude" -> ~r/\A\s*(\d+(?:\.\d+)+)/
      end

    case Regex.run(pattern, output) do
      [_all, version] -> {:ok, version}
      nil -> :error
    end
  end

  @doc """
  `:ok` when `version` is at least `minimum`, `:old` when it is below, `:error` when either is not
  a dotted number. Component by component, as numbers (`3.10` is above `3.4`), a missing component
  counting as zero (`2.47` is `2.47.0`).
  """
  @spec compare(String.t(), String.t()) :: :ok | :old | :error
  def compare(version, minimum) do
    with {:ok, have} <- components(version), {:ok, need} <- components(minimum) do
      width = max(length(have), length(need))

      if pad(have, width) >= pad(need, width), do: :ok, else: :old
    end
  end

  defp pad(list, width), do: list ++ List.duplicate(0, width - length(list))

  defp components(version) do
    parts = String.split(version, ".")

    ints =
      Enum.map(parts, fn part ->
        case Integer.parse(part) do
          {int, ""} -> int
          _other -> nil
        end
      end)

    if nil in ints, do: :error, else: {:ok, ints}
  end

  @doc """
  The entry for a tool: what `found` says (`{:ok, version}`, `:missing`, `{:failed, detail}`)
  judged against the tool's minimum.
  """
  @spec judge(String.t(), String.t(), {:ok, String.t()} | :missing | {:failed, String.t()}) ::
          entry()
  def judge(name, minimum, found) do
    base = %{"name" => name, "version" => nil, "minimum" => minimum, "problem" => nil}

    case found do
      :missing ->
        Map.put(base, "problem", "missing")

      {:failed, detail} ->
        base |> Map.put("problem", "failed") |> Map.put("detail", clip(detail))

      {:ok, version} ->
        base = Map.put(base, "version", version)

        case compare(version, minimum) do
          :ok ->
            base

          :old ->
            Map.put(base, "problem", "old")

          :error ->
            base |> Map.put("problem", "failed") |> Map.put("detail", "unreadable version")
        end
    end
  end

  defp clip(text) when is_binary(text) do
    text |> String.replace(~r/[\r\n\t]+/, " ") |> String.trim() |> String.slice(0, 120)
  end

  @doc """
  Where Claude Code is, on a `PATH` of `;`-separated folders: `{:ok, exe}` for a `claude.exe`,
  `{:wrapper, path}` when the only `claude` found is a `.cmd` or `.bat` (the npm wrapper, which is
  refused), `:missing` otherwise. `exists?` is how a path is tested, so that this is pure.
  """
  @spec find_claude(String.t(), (String.t() -> boolean())) ::
          {:ok, String.t()} | {:wrapper, String.t()} | :missing
  def find_claude(path, exists?) do
    dirs = path |> String.split(";", trim: true) |> Enum.map(&String.trim(&1, "\""))

    find = &locate(dirs, &1, exists?)

    cond do
      exe = find.([".exe"]) -> {:ok, exe}
      wrapper = find.([".cmd", ".bat"]) -> {:wrapper, wrapper}
      true -> :missing
    end
  end

  # The first `claude<ext>` that exists, looking in each folder in order.
  defp locate(dirs, extensions, exists?) do
    candidates = for dir <- dirs, ext <- extensions, do: Path.join(dir, "claude" <> ext)
    Enum.find(candidates, exists?)
  end

  @doc """
  Finds and asks each tool. Options, all for a test: `:run` (`fn executable, args ->
  {:ok, output} | {:error, detail} | :missing end`), `:which` (`fn name -> path | nil end`, for git
  and bash), `:path` (the `PATH` Claude Code is looked for in), `:exists?`, and `:bash` (its path)
  and `:claude` (a configured executable, which is judged as it is and not looked for).
  """
  @spec probe(keyword()) :: [entry()]
  def probe(opts \\ []) do
    run = Keyword.get(opts, :run, &run/2)
    which = Keyword.get(opts, :which, &System.find_executable/1)
    versions = fn name, exe, args -> ask(name, run.(exe, args)) end

    git = which.("git")
    bash = Keyword.get_lazy(opts, :bash, &Config.bash/0)

    results = %{
      "git" => tool("git", git, ["--version"], versions),
      "git lfs" => tool("git lfs", git, ["lfs", "version"], versions),
      "bash" => tool("bash", bash, ["--version"], versions),
      "claude" => claude(opts, versions)
    }

    for {name, minimum} <- @minimums, do: judge(name, minimum, Map.fetch!(results, name))
  end

  defp tool(_name, nil, _args, _versions), do: :missing
  defp tool(name, exe, args, versions), do: versions.(name, exe, args)

  defp claude(opts, versions) do
    configured = Keyword.get(opts, :claude)
    path = Keyword.get(opts, :path) || Config.system_env("PATH") || ""
    exists? = Keyword.get(opts, :exists?, &File.regular?/1)

    located =
      case configured do
        nil -> find_claude(path, exists?)
        exe -> if wrapper?(exe), do: {:wrapper, exe}, else: {:ok, exe}
      end

    case located do
      {:ok, exe} ->
        versions.("claude", exe, ["--version"])

      {:wrapper, wrapper} ->
        {:failed,
         "#{Path.basename(wrapper)} is the npm wrapper; install Claude Code's native build " <>
           "(claude.exe)"}

      :missing ->
        :missing
    end
  end

  defp wrapper?(path), do: String.downcase(Path.extname(path)) in [".cmd", ".bat"]

  defp ask(name, {:ok, output}) do
    case parse_version(name, output) do
      {:ok, version} -> {:ok, version}
      :error -> {:failed, "no version in #{inspect(clip(output))}"}
    end
  end

  # `git lfs` that git does not know is a git without LFS: missing, not broken.
  defp ask("git lfs", {:error, "exited with status " <> _status}), do: :missing
  defp ask(_name, :missing), do: :missing
  defp ask(_name, {:error, detail}), do: {:failed, detail}

  # Runs a tool with a limit on its time, in a process of its own, so that a hang is a failed tool
  # and not a worker that never starts. A program that does not exist is `:missing`.
  defp run(exe, args) do
    task =
      Task.async(fn ->
        try do
          System.cmd(exe, args, stderr_to_stdout: true)
        rescue
          _error in ErlangError -> :enoent
        end
      end)

    case Task.yield(task, @timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, :enoent} -> :missing
      {:ok, {output, 0}} -> {:ok, output}
      {:ok, {_output, status}} -> {:error, "exited with status #{status}"}
      {:exit, reason} -> {:error, "crashed: #{inspect(reason)}"}
      nil -> {:error, "did not answer in #{div(@timeout_ms, 1000)} s"}
    end
  end

  @doc "Whether any entry has a problem: the machine takes no job."
  @spec blocked?([entry()]) :: boolean()
  def blocked?(entries), do: Enum.any?(entries, &(&1["problem"] != nil))

  @doc """
  Probes, applies the core limit, logs what was found once and remembers it. Nothing on a Linux
  machine. Called when the application starts, before the link is up, so that the first `ready`
  carries it.
  """
  @spec start() :: [entry()] | nil
  def start do
    if Host.windows?() do
      entries = probe(claude: claude_setting()) ++ ForgeWorker.Cores.apply()
      Config.remember(:prerequisites, entries)
      log(entries)
      entries
    end
  end

  defp claude_setting do
    opts = Config.get_env(:harness_opts, [])
    if is_list(opts), do: Keyword.get(opts, :executable)
  end

  @doc "What `start/0` found, or nil where it was not run (a Linux machine, a test)."
  @spec report() :: [entry()] | nil
  def report, do: Config.remembered(:prerequisites)

  defp log(entries) do
    for entry <- entries do
      Logger.info("prerequisite #{describe(entry)}")
    end

    if blocked?(entries),
      do: Logger.warning("this machine takes no job until its prerequisites are fixed"),
      else: :ok
  end

  @doc "One line for a tool: `git 2.47.1 ok (needs 2.47)`, or what is wrong."
  @spec describe(entry()) :: String.t()
  def describe(%{"name" => name, "problem" => nil} = entry),
    do: "#{name} #{entry["version"]} ok" <> minimum_text(entry)

  def describe(%{"name" => name, "problem" => problem} = entry) do
    "#{name} #{problem}" <>
      if(entry["version"], do: " (#{entry["version"]})", else: "") <>
      minimum_text(entry) <> if(entry["detail"], do: ": #{entry["detail"]}", else: "")
  end

  defp minimum_text(%{"minimum" => nil}), do: ""
  defp minimum_text(%{"minimum" => minimum}), do: " (needs #{minimum})"
end
