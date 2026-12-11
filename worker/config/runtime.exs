import Config

# Read at boot, from the environment cloud-init wrote. `ForgeWorker.Config` reads the machine's
# identity — who it is, where the platform is — straight from `System.get_env`; what is here is
# everything that has to be an application setting because something takes it as an option.
#
# Tests configure themselves and never dial anything, so none of this applies to them.
if config_env() != :test do
  # **A `worker.env` the Windows launcher names comes first**, before anything below reads the
  # environment it fills (`docs/design/worker-windows.md` § Installing): a Windows PC has no
  # cloud-init to write the machine's variables and no systemd `EnvironmentFile`, so
  # `forge-worker.cmd` sets `FORGE_ENV_FILE` and this loads its `NAME=value` lines. A blank line and
  # a line starting `#` are skipped, a line is split at its first `=` (a value may hold more),
  # a trailing carriage return and a leading byte order mark — what Notepad writes — are not part
  # of anything, and **a variable that is already set is not overridden**: what the person set in
  # the shell beats the file. A value is literal: no quote is stripped. A line that is not
  # `NAME=value`, or a file that cannot be read, is an error that says which, rather than a machine
  # that starts without its token.
  #
  # Written here and not as a module of the worker: a release evaluates this file before it loads
  # the worker's own code, and nothing of it is there to call. `runtime_config_test.exs` holds the
  # rules, in a VM that reads this file as a release does.
  case System.get_env("FORGE_ENV_FILE") do
    path when path in [nil, ""] ->
      :ok

    path ->
      text =
        case File.read(path) do
          {:ok, text} ->
            text

          {:error, reason} ->
            raise "FORGE_ENV_FILE names #{path}, which cannot be read: #{:file.format_error(reason)}"
        end

      text
      |> String.trim_leading("\uFEFF")
      |> String.split("\n")
      |> Enum.with_index(1)
      |> Enum.each(fn {raw, number} ->
        line = String.trim(raw)

        if line != "" and not String.starts_with?(line, "#") do
          with [name, value] <- String.split(line, "=", parts: 2),
               name = String.trim(name),
               true <- name != "" do
            # A hand-edited file has `NAME = value` as often as `NAME=value`; the value is what is
            # after the spaces (the line's end is already trimmed).
            value = String.trim_leading(value)
            if System.get_env(name) in [nil, ""], do: System.put_env(name, value)
          else
            _not_name_equals_value ->
              raise "FORGE_ENV_FILE #{path}, line #{number}: expected NAME=value"
          end
        end
      end)
  end

  # **No credential.** A job brings its own in the assignment, sealed for this machine, and it is
  # opened only when the harness is spawned (docs/design/credentials.md § Delivery to the
  # machine). `ANTHROPIC_API_KEY` and `CLAUDE_CODE_OAUTH_TOKEN` in this machine's environment are
  # not read.
  harness_opts =
    Enum.reject(
      [
        executable: System.get_env("FORGE_CLAUDE_EXECUTABLE"),
        codex_executable: System.get_env("FORGE_CODEX_EXECUTABLE"),
        model: System.get_env("FORGE_CLAUDE_MODEL"),
        effort: System.get_env("FORGE_CLAUDE_EFFORT")
      ],
      # Unset and set-to-nothing are the same statement: this machine has no opinion.
      #
      # **`executable` is why this filter cannot be pruned**, and this is the file where that is
      # true. `ForgeWorker.Harness.ClaudeCode.command/3` reads it as
      # `Keyword.get(opts, :executable, "claude")`, which hands back `""` for a key that is
      # present and empty — so a machine booted with `FORGE_CLAUDE_EXECUTABLE=` spawned
      # `nix develop … --command "" …` and failed every job on it. The fallback to `claude` only
      # happens if the key is absent, which is what this line makes it.
      #
      # The two dials are refused again downstream (`flag_args/3`), so for them this is defence
      # in depth; `executable` has nothing after it. `runtime_config_test.exs` beside this
      # release holds the rule.
      fn {_key, value} -> value in [nil, ""] end
    )

  config :forge_worker, harness_opts: harness_opts

  # Left unset, `Config.nix_env?/0` decides: on for a Linux worker, off for a Windows one, which
  # has no Nix (`docs/design/worker-windows.md`). Setting the variable says otherwise.
  case System.get_env("FORGE_NIX_ENV") do
    nil -> :ok
    value -> config :forge_worker, nix_env: value in ["1", "true"]
  end

  # How a job's process is confined (docs/design/worker-tier.md § The job slice). The image
  # says `systemd`; a development machine where systemd is not PID 1 leaves this unset and gets
  # `Direct`, which is not a mock but is also not a ceiling.
  case System.get_env("FORGE_SLICE") do
    "systemd" -> config :forge_worker, slice: ForgeWorker.Slice.Systemd
    "direct" -> config :forge_worker, slice: ForgeWorker.Slice.Direct
    nil -> :ok
    other -> raise ~s(FORGE_SLICE must be "systemd" or "direct", got #{inspect(other)})
  end

  # Where a job's archive folder comes from (docs/design/archive.md § The worker's side). The image
  # says `9p`; unset, a job's archive is a README saying there is none on this machine.
  case System.get_env("FORGE_ARCHIVE") do
    "9p" -> config :forge_worker, archive_mount: ForgeWorker.Archive.Mount.NineP
    nil -> :ok
    other -> raise ~s(FORGE_ARCHIVE must be "9p", got #{inspect(other)})
  end

  # How the files people attached are shown to a job (docs/design/attachments.md § The folder). The
  # image says `bind`: a read-only bind mount of a directory the job cannot write to. Unset, they
  # are copied into a plain folder, which a job could write to.
  case System.get_env("FORGE_ATTACHMENTS") do
    "bind" -> config :forge_worker, attachments_mount: ForgeWorker.Archive.Mount.NineP
    nil -> :ok
    other -> raise ~s(FORGE_ATTACHMENTS must be "bind", got #{inspect(other)})
  end

  # Where a job's worktree comes from (docs/design/worker-tier.md § Volumes and the seed).
  # Btrfs on the image, whose root is btrfs for exactly this; Copy anywhere else, which is
  # correct without the sharing.
  case System.get_env("FORGE_VOLUME") do
    "btrfs" -> config :forge_worker, volume: ForgeWorker.Volume.Btrfs
    "copy" -> config :forge_worker, volume: ForgeWorker.Volume.Copy
    nil -> :ok
    other -> raise ~s(FORGE_VOLUME must be "btrfs" or "copy", got #{inspect(other)})
  end
end
