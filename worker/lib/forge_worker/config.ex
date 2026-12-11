defmodule ForgeWorker.Config do
  @moduledoc """
  What the config disk or metadata service said (`forge-worker-config.service` in the image)
  and what the machine can see about itself. The worker learns its identity
  and the platform's address from its environment, because that is what a provider can inject
  at creation and what `docs/design/worker-tier.md` § The worker image relies on.
  """

  @reserve 2 * 1024 * 1024 * 1024

  # The folders Git for Windows puts its tools in beside `bin/`, under its root.
  @mingw ~w(mingw64 mingw32 clangarm64)

  # `config :forge_worker, :test_overlay, ForgeTest.Config` is set in `:test` only (`config/config.exs`),
  # so a release compiles the plain read and does not have the module (`docs/design/testing.md` §
  # No global state). With it, a test sets a value for **its own processes** and a unit test with
  # nothing set reads the code's default, never the application's or the system's environment.
  @overlay Application.compile_env(:forge_worker, :test_overlay)

  # What the node remembers in `:persistent_term` (the update's state for the join payload). In
  # `:test` each test keeps its own, in the overlay; a process no test owns keeps it in
  # `:persistent_term` as a release does.
  if @overlay do
    @doc "What the worker remembered under `key`."
    def remembered(key, default \\ nil) do
      case @overlay.get_cache(key) do
        {:ok, value} -> value
        :unset -> default
        :global -> :persistent_term.get({__MODULE__, key}, default)
      end
    end

    @doc "Remembers `value` under `key`."
    def remember(key, value) do
      if @overlay.put_cache(key, value) == :global,
        do: :persistent_term.put({__MODULE__, key}, value)

      :ok
    end

    @doc "Forgets what was remembered under `key`."
    def forget(key) do
      if @overlay.erase_cache(key) == :global, do: :persistent_term.erase({__MODULE__, key})
      :ok
    end
  else
    @doc "What the worker remembered under `key`."
    def remembered(key, default \\ nil), do: :persistent_term.get({__MODULE__, key}, default)

    @doc "Remembers `value` under `key`."
    def remember(key, value) do
      :persistent_term.put({__MODULE__, key}, value)
      :ok
    end

    @doc "Forgets what was remembered under `key`."
    def forget(key) do
      :persistent_term.erase({__MODULE__, key})
      :ok
    end
  end

  if @overlay do
    @doc """
    One key of `:forge_worker`'s application environment, as `Application.get_env/3` gives it:
    in `:test` the calling test's own value first (`ForgeTest.Config`).
    """
    @spec get_env(atom(), term()) :: term()
    def get_env(key, default \\ nil) do
      case @overlay.lookup(:forge_worker, key) do
        {:ok, value} -> value
        :default -> default
        :global -> Application.get_env(:forge_worker, key, default)
      end
    end

    # A test that wants the worker's *system environment* to say something sets
    # `:system_env` (a map of name to value) for its own processes, so the VM's is never written.
    defp lookup_system(key, env) do
      case @overlay.lookup(:forge_worker, :system_env) do
        {:ok, vars} ->
          Map.get(vars, env)

        _none ->
          case @overlay.lookup(:forge_worker, key) do
            :default -> nil
            _set_or_global -> System.get_env(env)
          end
      end
    end
  else
    @doc """
    One key of `:forge_worker`'s application environment, as `Application.get_env/3` gives it.
    """
    @spec get_env(atom(), term()) :: term()
    def get_env(key, default \\ nil), do: Application.get_env(:forge_worker, key, default)

    defp lookup_system(_key, env), do: System.get_env(env)
  end

  @doc """
  A variable of the worker's own environment, as `System.get_env/1` gives it: in `:test` the calling
  test's `:system_env` first, so that a test gives a process the worker starts a `PATH` of its own
  without writing the VM's (`docs/design/testing.md` § No global state).
  """
  @spec system_env(String.t()) :: String.t() | nil
  def system_env(name), do: lookup_system(:system_env, name)

  # Which implementation of a seam is in force (`docs/design/testing.md` § Seams). **A release
  # compiles the default and reads nothing**: no environment can select a fake there. In `:test` the
  # calling test's own value (`ForgeTest.Config`) is read first, so a test says what it wants for
  # its own processes.
  if @overlay do
    @doc "The module in force for the seam `key`: the test's own, or `default`."
    @spec seam(atom(), module()) :: module()
    def seam(key, default), do: get_env(key, default)
  else
    @doc "The module in force for the seam `key`: `default`, always, in a release."
    @spec seam(atom(), module()) :: module()
    def seam(_key, default), do: default
  end

  # What a process the worker starts inherits from the worker's own environment, over and above the
  # VM's: `Port.open/2` and `System.cmd/3` hand a child the VM's variables plus their `:env`, so a
  # test cannot make "the worker was started with FORGE_X set" true by writing the VM's environment
  # (`docs/design/testing.md` § No global state). It sets `:spawn_env` for its own processes instead.
  # **A release compiles `[]`**: nothing reads the application's environment for it there.
  if @overlay do
    @doc "The variables a child inherits from the worker, as `[{name, value}]`: nothing outside a test."
    @spec spawn_env() :: [{String.t(), String.t()}]
    def spawn_env, do: get_env(:spawn_env, [])
  else
    @doc "The variables a child inherits from the worker, as `[{name, value}]`: nothing outside a test."
    @spec spawn_env() :: [{String.t(), String.t()}]
    def spawn_env, do: []
  end

  @doc "`spawn_env/0` as the `:env` option of `Port.open/2` takes it."
  @spec port_env() :: [{:env, [{charlist(), charlist()}]}]
  def port_env do
    case spawn_env() do
      [] -> []
      vars -> [{:env, for({k, v} <- vars, do: {String.to_charlist(k), String.to_charlist(v)})}]
    end
  end

  @doc """
  `env` for `System.cmd/3` with the worker's own variables beneath it: what the call sets (or
  removes, with `nil`) wins over what the worker held.
  """
  @spec with_spawn_env([{String.t(), String.t() | nil}]) :: [{String.t(), String.t() | nil}]
  def with_spawn_env(env), do: Enum.uniq_by(env ++ spawn_env(), &elem(&1, 0))

  @doc """
  The `GenServer.start_link/3` options for a process whose `name:` is an option of its own: the
  default name when the caller gave none, nothing at all for `name: nil`. A test starts one that
  belongs to it and holds its pid, because a registered name is global state
  (`docs/design/testing.md` § No global state).
  """
  @spec gen_opts(keyword(), GenServer.name()) :: keyword()
  def gen_opts(opts, default) do
    case Keyword.get(opts, :name, default) do
      nil -> []
      name -> [name: name]
    end
  end

  @doc "Whether this machine has been told what it is. Nothing starts until it has."
  @spec configured?() :: boolean()
  def configured?, do: worker_id() != nil and token() != nil and platform_url() != nil

  @spec worker_id() :: String.t() | nil
  def worker_id, do: get(:worker_id, "FORGE_WORKER_ID")

  @spec token() :: String.t() | nil
  def token, do: get(:token, "FORGE_WORKER_TOKEN")

  @doc "The platform, as `http://host:port`. The socket and the store are both under it."
  @spec platform_url() :: String.t() | nil
  def platform_url, do: get(:platform_url, "FORGE_PLATFORM_URL")

  @doc """
  The platform's door for a running job's pages' stores (`docs/design/pages.md`): `/job/pages`
  under `platform_url/0`, or nil on a worker that has no platform to name.
  """
  @spec pages_url() :: String.t() | nil
  def pages_url, do: under_platform("/job/pages")

  @doc """
  The platform's MCP server (`docs/design/api-and-ui.md` § MCP): `/mcp` under `platform_url/0`, or
  nil on a worker that has no platform to name. The URL is built from the platform's internal
  address, the one the worker itself dials, so that a machine on an internal network never depends
  on the public one.
  """
  @spec mcp_url() :: String.t() | nil
  def mcp_url, do: under_platform("/mcp")

  @doc """
  The platform's JSON API: `/api/v1` under `platform_url/0`, or nil, as `mcp_url/0` is. Named to a
  job as `$FORGE_API_URL`, which is what an address an MCP answer gives (`api_path`) is relative to.
  """
  @spec api_url() :: String.t() | nil
  def api_url, do: under_platform("/api/v1")

  defp under_platform(path) do
    case platform_url() do
      url when is_binary(url) -> String.trim_trailing(url, "/") <> path
      _none -> nil
    end
  end

  @doc """
  The websocket URI. Carries `worker_id` and no credential.

  The token goes in a header (`socket_headers/0`) and never in the URL: a URL is recorded by
  every proxy, access log and tracing span on the path, and this token is long lived and grants
  the channel for the life of the machine. See `docs/design/worker-channel.md` § Authentication.
  """
  @spec socket_uri() :: String.t()
  def socket_uri do
    uri = URI.parse(platform_url())
    scheme = if uri.scheme == "https", do: "wss", else: "ws"
    query = URI.encode_query(%{"worker_id" => worker_id()})

    %URI{uri | scheme: scheme, path: "/worker/websocket", query: query} |> URI.to_string()
  end

  @doc """
  The credential, as the headers the websocket handshake carries.

  `x-forge-worker-token` rather than `authorization`, because Phoenix's socket transport passes
  only `x-` prefixed headers through to `connect/3` — `:x_headers` in the endpoint's
  `connect_info` is literally "headers with an x- prefix". The store, which is an ordinary HTTP
  request and not a socket handshake, uses `Authorization: Bearer`.
  """
  @spec socket_headers() :: [{String.t(), String.t()}]
  def socket_headers, do: [{"x-forge-worker-token", token() || ""}]

  @doc """
  Where job directories and worktrees live on this machine: `FORGE_ROOT`, else `/var/lib/forge`,
  and on a Windows machine `C:/forge/work`, which is where `forge-worker.cmd` points it anyway
  (`docs/design/worker-windows.md` § Installing).
  """
  @spec root() :: String.t()
  def root do
    get(:root, "FORGE_ROOT") ||
      if(ForgeWorker.Host.windows?(), do: "C:/forge/work", else: "/var/lib/forge")
  end

  @doc """
  The bash a `.sh` command and Claude Code's own shell commands run with, on a Windows machine:
  `FORGE_BASH`, else `bin/bash.exe` under the Git for Windows that `git --exec-path` names
  (`docs/design/worker-windows.md` § Prerequisites and their minimums). Nil where there is none to be found, and
  always nil on Linux, where `/bin/sh` is the shell and nothing reads this.

  The answer is remembered (`remember/2`): finding it runs git.
  """
  @spec bash() :: String.t() | nil
  def bash do
    cond do
      not ForgeWorker.Host.windows?() ->
        nil

      configured = get(:bash, "FORGE_BASH") ->
        configured

      true ->
        case remembered(:bash, :unknown) do
          :unknown ->
            found = bash_from_git(System.find_executable("git"))
            remember(:bash, found)
            found

          found ->
            found
        end
    end
  end

  # `git --exec-path` is `<root>/mingw64/libexec/git-core` on Git for Windows (`<root>/libexec/git-core`
  # on a 32-bit install), and the bash that came with that git is `<root>/bin/bash.exe`.
  defp bash_from_git(nil), do: nil

  defp bash_from_git(git) do
    case System.cmd(git, ["--exec-path"], stderr_to_stdout: true) do
      {out, 0} -> bash_in_git_root(out)
      {_out, _status} -> nil
    end
  rescue
    _error in ErlangError -> nil
  end

  @doc """
  The `bin/bash.exe` of the Git for Windows whose `git --exec-path` printed `exec_path`: the
  folder above `libexec/git-core`, with or without the `mingw64` or `mingw32` folder between.
  Pure, so that it is tested against the text a real machine prints.
  """
  @spec bash_in_git_root(String.t()) :: String.t() | nil
  def bash_in_git_root(exec_path) do
    text = String.trim(exec_path)
    parts = text |> String.replace("\\", "/") |> String.split("/", trim: true)

    case Enum.find_index(parts, &(&1 == "libexec")) do
      nil ->
        nil

      index ->
        root = Enum.take(parts, index)
        root = if List.last(root) in @mingw, do: Enum.drop(root, -1), else: root
        lead = if String.starts_with?(text, "/"), do: "/", else: ""
        lead <> Enum.join(root ++ ["bin", "bash.exe"], "/")
    end
  end

  @doc """
  Memory this machine offers to jobs: what it has, less a reserve for the system and the Nix
  daemon. The platform schedules against this figure, so a machine that overstates it is one
  that lets a build kill its neighbours.
  """
  @spec memory_budget() :: non_neg_integer()
  def memory_budget do
    case get(:memory_budget, "FORGE_MEMORY_BUDGET") do
      nil -> max(total_memory() - reserve(), 0)
      value when is_integer(value) -> value
      value -> String.to_integer(value)
    end
  end

  defp reserve, do: get_env(:memory_reserve, @reserve)

  # MemTotal is in kibibytes. A machine that cannot tell us offers nothing rather than
  # guessing high: the platform then assigns it nothing, which is visible, rather than
  # overcommitting it, which is not.
  defp total_memory do
    if ForgeWorker.Host.windows?(),
      do: ForgeWorker.Stats.windows_memory_total(),
      else: linux_memory()
  end

  defp linux_memory do
    with {:ok, meminfo} <- File.read("/proc/meminfo"),
         [_line, kb] <- Regex.run(~r/MemTotal:\s+(\d+) kB/, meminfo) do
      String.to_integer(kb) * 1024
    else
      _other -> 0
    end
  end

  @doc """
  Cores this machine offers to jobs.

  **No reserve, unlike memory, and that is a decision rather than an omission.** A core held
  back is a core the busiest job on the machine cannot borrow, and the slice hands out
  proportional CPU *shares* rather than quotas precisely so that an agent idle on inference
  donates to whoever is compiling (`docs/decisions.md`). Holding one back for the system would
  be the quota this design refused, paid on every machine whether or not anything is waiting.
  `docs/design/provisioning.md` § Open records that this is unmeasured and says to measure
  before moving it.

  **A machine that cannot tell reports nil, not zero, and the two are opposite instructions.**
  Nil means *unknown*: the platform does not gate it on cores at all
  (`Forge.Workers.fits?/2`), which is what keeps every machine built before this field existed
  taking work. Zero would mean *no capacity*, and a machine that merely could not count its own
  processors would silently stop accepting anything.

  This is the reverse of `memory_budget/0`, which reports zero for the same ignorance and means
  it: overstating memory lets a build kill its neighbours, so not knowing is a reason to offer
  nothing. Overstating cores costs contention, and stranding a machine costs all of it.
  """
  @spec cores() :: pos_integer() | nil
  def cores do
    # A setting that is not a count (`four`, `0`) is not read as one: the machine then reports
    # what it has, and on Windows `ForgeWorker.Cores` makes it a failed prerequisite, so it takes no
    # job and its row says why. Raising here, as `String.to_integer/1` did, killed the join.
    case core_limit() do
      {:ok, count} -> count
      _unset_or_unusable -> online_cores()
    end
  end

  @doc """
  The owner's core limit as a count: `{:ok, n}` for a whole number above zero (a string is
  trimmed, a hand-edited `worker.env` leaves spaces), `:unset` when nobody said, `:invalid` for
  anything else. **The one place `FORGE_CORES` is parsed**: `cores/0`, `ForgeWorker.Cores`, the
  job's process and the self test all read it here.
  """
  @spec core_limit() :: {:ok, pos_integer()} | :unset | :invalid
  def core_limit do
    case cores_setting() do
      nil ->
        :unset

      count when is_integer(count) and count > 0 ->
        {:ok, count}

      text when is_binary(text) ->
        case Integer.parse(String.trim(text)) do
          {count, ""} when count > 0 -> {:ok, count}
          _not_a_count -> :invalid
        end

      _other ->
        :invalid
    end
  end

  @doc """
  Whether a job whose workflow names an `env` is run in that Nix devshell: yes on a Linux worker
  and never on a Windows one, which has no Nix (`docs/design/worker-windows.md`). A test (or the
  image) sets `:nix_env` to say otherwise.
  """
  @spec nix_env?() :: boolean()
  def nix_env?, do: get_env(:nix_env, not ForgeWorker.Host.windows?())

  @doc """
  What the owner set as the core limit (`FORGE_CORES`), as it was written: an integer, a string,
  or nil for none. `cores/0` falls back to the machine's own count; this does not, because on
  Windows a limit is something that is *applied* (`ForgeWorker.Cores`), and none set is none to
  apply.
  """
  @spec cores_setting() :: integer() | String.t() | nil
  def cores_setting, do: get(:cores, "FORGE_CORES")

  # `:erlang.system_info(:logical_processors_online)` is what the VM was actually given, which
  # on a machine with an affinity mask is smaller than the socket's count and is the honest
  # figure. It returns `:unknown` where the OS will not say.
  #
  # **This whole clause is an equivalent mutant under test and must not have one written for
  # it** — the guard as well as the `:unknown` branch. A running VM always answers with a
  # positive integer, so `> 0`, `>= 0` and `> 1` are indistinguishable here, and so is `and`
  # read as `or`; a mutation pass confirmed all four survive. What the fallback must return is
  # nil, for the reason in `cores/0` above. A test asserting any of it would have to fake the
  # VM, and a test that passes against the broken version is worse than none.
  defp online_cores do
    case :erlang.system_info(:logical_processors_online) do
      count when is_integer(count) and count > 0 -> count
      _unknown -> nil
    end
  end

  @doc """
  The job kinds this machine will take, or nil for "anything".

  `FORGE_ACCEPTS` is a comma-separated list — the same shape as everything else on the config
  disk, which is `KEY=VALUE` lines and has no room for structure. Absent means the machine does
  not restrict itself, which is what every worker did before this existed and what a
  general-purpose machine still wants. A machine bought for one kind of work says so here, and
  the platform will not send it anything else
  (`docs/design/provisioning.md` § What a worker offers).

  Names are passed through rather than checked: the platform knows which kinds exist and drops
  the ones it does not recognise, and a worker that validated against its own list would refuse
  a kind the platform gained in a migration it has not been rebuilt for.
  """
  @spec accepts() :: [String.t()] | nil
  def accepts do
    case get(:accepts, "FORGE_ACCEPTS") do
      nil ->
        nil

      value when is_list(value) ->
        value

      value ->
        case value |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == "")) do
          [] -> nil
          kinds -> kinds
        end
    end
  end

  @doc """
  Whether a driver made this machine — `FORGE_MANAGED=1`, which `Forge.Provider.MachineConfig`
  writes for every machine a driver makes and `mix forge.worker.new` does not. The second key a
  reboot needs, beside the platform's yes: a machine somebody provisioned by hand is their own
  computer, and nothing the platform says reboots it (`docs/design/worker-tier.md` § What happens
  then). Anything but `1` or `true` is no — a copied, mistyped or absent line never reboots.
  """
  @spec managed?() :: boolean()
  def managed?, do: get(:managed, "FORGE_MANAGED") in [true, "1", "true"]

  @doc "The Nix store whose size the disk report names."
  @spec nix_store() :: String.t()
  def nix_store, do: get(:nix_store, "FORGE_NIX_STORE") || "/nix/store"

  @doc """
  Where the cleanups are recorded: under `/run`, which survives a restart of the worker and is
  gone at a reboot (`ForgeWorker.Disk`); on Windows, which has no `/run`, in the worker's root.
  """
  @spec cleanups_path() :: String.t()
  def cleanups_path do
    get(:cleanups_path, "FORGE_CLEANUPS_PATH") ||
      if(ForgeWorker.Host.windows?(),
        do: Path.join(root(), "cleanups.json"),
        else: "/run/forge-worker/cleanups.json"
      )
  end

  @doc """
  The script the image runs to update the machine (`nix/system-update.sh`), or nil on a worker
  that does not run on the image — a development node's, started by hand — which then says it
  cannot update itself and why.
  """
  @spec update_script() :: String.t() | nil
  def update_script, do: get(:update_script, "FORGE_UPDATE_SCRIPT")

  @doc "The root-only directory an update works in, and where its state is kept."
  @spec update_dir() :: String.t()
  def update_dir, do: get(:update_dir, "FORGE_UPDATE_DIR") || "/var/lib/forge-update"

  @doc "The file whose content `2` says this machine's boot partition holds two systems."
  @spec update_layout() :: String.t()
  def update_layout, do: get(:update_layout, "FORGE_UPDATE_LAYOUT") || "/etc/forge/layout"

  @doc "Where the running system is linked from."
  @spec running_system() :: String.t()
  def running_system, do: get(:running_system, "FORGE_UPDATE_RUNNING") || "/run/current-system"

  defp get(key, env) do
    case get_env(key) do
      nil -> lookup_system(key, env)
      value -> value
    end
  end
end
