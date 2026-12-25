defmodule ForgeCore.Workflow.Parser do
  @moduledoc """
  Parses a workflow definition, as YAML text or an already decoded map, into a validated
  `ForgeCore.Workflow` — or, for a stored pin, builds one without validating (`from_pinned/1`). Every error found is returned, not only the first, so a project can
  fix its file in one round.

  Options:

    * `:prompt_exists` - a function from a prompt path to boolean. When given, every job
      state's prompt is checked with it (normally against the pinned commit).
    * `:read_library` - a function from a path under `.forge/` to `{:ok, text}` or `:error`, at
      the same commit. What `import` is resolved with (`ForgeCore.Workflow.Imports`); without it,
      a definition that imports anything is refused.
    * `:single_file` - true when the definition is `.forge/workflow.yml`, which has no types: a
      `release: true` there is refused (`ForgeCore.Workflow.Validator`).

  `load/2` is what admission calls: it returns the flattened definition beside the workflow,
  because that — with no `import` and no `extends` left in it — is what a ticket pins.
  `from_map/2` validates a decoded definition and resolves nothing; `from_pinned/1` reads a pinned
  one back as it was admitted, which the validator's later rules do not reach.
  """

  alias ForgeCore.Duration
  alias ForgeCore.Error
  alias ForgeCore.Usage
  alias ForgeCore.Workflow

  alias ForgeCore.Workflow.{
    Budget,
    Command,
    Defaults,
    Imports,
    Keys,
    Limits,
    Resources,
    Schedule,
    State,
    Transition,
    Validator
  }

  @top_keys ~w(version description initial states transitions limits defaults commands schedules
                release release_files release_notes)
  @state_keys ~w(prompt env model effort harness inputs produces optional outcomes budget on_enter
                 on_conflict resources os timeout invoke exit may_invoke secrets chat opens on_return
                 proposals)
  @command_keys ~w(run env produces timeout resources os secrets keep_build warm_start)
  @grant_keys ~w(max concurrent)
  @transition_keys ~w(from to when approve max queue start)
  @budget_keys ~w(turns tokens cost)
  @limit_keys ~w(ticket_tokens ticket_cost)
  @defaults_keys ~w(resources os timeout on_return)
  @resources_keys ~w(memory cpu)

  # Named here rather than left to `unknown_keys/3`, so the message says *why* the key is not
  # allowed. `disk` is the obvious third dimension and there is nothing to enforce it with yet
  # (`docs/design/commands.md` § Resources); "unknown key" would read as a typo.
  @reserved_resources_keys ~w(disk)

  @type result :: {:ok, Workflow.t()} | {:error, [Error.t()]}

  @spec parse(String.t(), keyword()) :: result()
  def parse(yaml, opts \\ []) when is_binary(yaml) do
    case load(yaml, opts) do
      {:ok, workflow, _flat} -> {:ok, workflow}
      {:error, errors} -> {:error, errors}
    end
  end

  @doc """
  Parses `yaml`, resolving its imports with `:read_library`, into the workflow and the flattened
  definition it was built from — the map a ticket pins. An error about a part a library supplied
  names that library.
  """
  @spec load(String.t(), keyword()) :: {:ok, Workflow.t(), map()} | {:error, [Error.t()]}
  def load(yaml, opts \\ []) when is_binary(yaml) do
    with {:ok, map} <- decode(yaml),
         {:ok, flat, origins} <- Imports.resolve(map, Keyword.get(opts, :read_library)) do
      case from_map(flat, opts) do
        {:ok, workflow} -> refuse_legacy(workflow, flat)
        {:error, errors} -> {:error, Imports.attribute(errors, origins)}
      end
    end
  end

  # Admission's rule, and `load/2`'s alone: the dollar keys parse (`from_map/2`, `from_pinned/1`), so
  # a stored pin and a job already pending run on, converted — but a workflow read to admit a ticket
  # that still names one is refused, naming the key that replaces it. The rate from dollars is a
  # guess, fine for finishing what is running and not for governing new work silently.
  defp refuse_legacy(workflow, flat) do
    case Workflow.legacy_keys(workflow) do
      [] -> {:ok, workflow, flat}
      keys -> {:error, Enum.map(keys, &Error.new(&1, Workflow.replacement(&1)))}
    end
  end

  @doc """
  Whether `yaml` is a workflow that declares itself the project's release: a top-level `release:
  true` and nothing less (`docs/design/ticket-types.md` § Releases). Reads the file's own decoded
  YAML and validates nothing, so a release that does not validate is still known to be the
  release and can be shown broken. Never raises: YAML that cannot be read, or whose top level is
  not a mapping, is not a release. Both the platform's listing and its admission ask this, so
  there is one model of "is this file the release".
  """
  @spec declares_release?(term()) :: boolean()
  def declares_release?(yaml) when is_binary(yaml) do
    match?({:ok, %{"release" => true}}, YamlElixir.read_from_string(yaml))
  rescue
    # Equivalent mutant: `read_from_string/1` returns `{:error, _}` for the YAML it cannot read,
    # which the `match?` above already calls false. The rescue is for a parser that raises instead.
    _ -> false
  catch
    _kind, _reason -> false
  end

  def declares_release?(_other), do: false

  defp decode(yaml) do
    case YamlElixir.read_from_string(yaml) do
      {:ok, map} when is_map(map) -> no_complex_keys(map)
      {:ok, _other} -> {:error, [Error.new("", "expected a mapping at the top level")]}
      {:error, %{message: message}} -> {:error, [Error.new("", "invalid YAML: #{message}")]}
    end
  end

  @spec parse!(String.t(), keyword()) :: Workflow.t()
  def parse!(yaml, opts \\ []) do
    case parse(yaml, opts) do
      {:ok, workflow} -> workflow
      {:error, errors} -> raise ArgumentError, "invalid workflow:\n" <> Error.format(errors)
    end
  end

  @doc "Builds and validates a workflow from a decoded YAML map (string keys)."
  @spec from_map(map(), keyword()) :: result()
  def from_map(map, opts \\ []) when is_map(map) do
    with {:ok, map} <- no_complex_keys(map) do
      case build(map) do
        {workflow, []} -> validate(workflow, opts)
        {_workflow, errors} -> {:error, sort(errors)}
      end
    end
  end

  @doc """
  Builds a workflow from a definition a ticket pinned, without validating it.

  A pinning is read as it was admitted (`docs/design/workflow-grammar-v1.md` § Pinning). Validation
  is how admission and re-pinning decide, and a rule added to it later binds the next admission,
  never a stored pin: running `from_map/2` on every read made 0.16.0's `commit-message` rule
  reject every ticket admitted before it. What still fails here is a pin the grammar can no longer
  build — a key it dropped or a value of a type it no longer takes.
  """
  @spec from_pinned(map()) :: result()
  def from_pinned(map) when is_map(map) do
    # `no_complex_keys` here is an equivalent mutant: a mapping or a sequence as a key cannot come
    # back from jsonb, where every key is a string. It is kept so that a map built in memory is
    # refused the way `from_map/2` refuses it, and `Keys` documents why the rest of the parser may
    # assume names.
    with {:ok, map} <- no_complex_keys(map) do
      case build(map) do
        {workflow, []} -> {:ok, normalise(workflow)}
        {_workflow, errors} -> {:error, sort(errors)}
      end
    end
  end

  defp no_complex_keys(map) do
    case Keys.errors(map) do
      [] -> {:ok, map}
      errors -> {:error, sort(errors)}
    end
  end

  defp validate(workflow, opts) do
    case Validator.validate(workflow, opts) do
      [] -> {:ok, normalise(workflow)}
      errors -> {:error, sort(errors)}
    end
  end

  # Fill in defaults that validation had to see as "absent".
  defp normalise(%Workflow{states: states} = workflow) do
    states =
      Map.new(states, fn
        {name, %State{prompt: nil} = human} ->
          {name, human}

        {name, %State{outcomes: nil} = job} ->
          {name, %{job | outcomes: [Workflow.default_outcome()]}}

        {name, job} ->
          {name, job}
      end)

    %{workflow | states: states}
  end

  defp sort(errors), do: Enum.sort_by(errors, &{&1.path, &1.message})

  # -- structure ----------------------------------------------------------------------------

  defp build(map) do
    {version, e1} = version(map)
    {initial, e2} = required_string(map, "initial", "")
    {states, e3} = states(map)
    {transitions, e4} = transitions(map)
    {limits, e5} = limits(map)
    {defaults, e6} = defaults(map)
    {commands, e7} = commands(map)
    {description, e8} = optional_string(map, "description", "")
    {release, e9} = boolean(map, "release", "")
    {release_files, e10} = string_list(map, "release_files", "")
    {release_notes, e11} = optional_string(map, "release_notes", "")
    {schedules, e12} = schedules(map)

    workflow = %Workflow{
      version: version,
      description: description,
      initial: initial,
      states: states,
      transitions: transitions,
      limits: limits,
      defaults: defaults,
      commands: commands,
      schedules: schedules,
      release: release,
      release_files: release_files || [],
      release_notes: release_notes
    }

    {workflow,
     unknown_keys(map, @top_keys, "") ++
       e1 ++
       e2 ++
       e3 ++
       e4 ++
       e5 ++
       e6 ++
       e7 ++
       e8 ++
       e9 ++
       e10 ++ e11 ++ e12}
  end

  # `docs/design/workflow-grammar-v1.md` § Schedules. A list, not a mapping, so that two of one name
  # reach the validator instead of being collapsed by YAML; absent is none, which is every workflow
  # written before they existed. The four keys are structural here and their *content* is the
  # validator's, so a stored pin is never refused for what a later rule says about a cron line.
  defp schedules(map) do
    case Map.get(map, "schedules") do
      nil ->
        {[], []}

      entries when is_list(entries) ->
        {built, errors} =
          entries
          |> Enum.with_index()
          |> Enum.map(fn {entry, index} -> schedule(entry, Error.join("schedules", index)) end)
          |> Enum.unzip()

        {Enum.reject(built, &is_nil/1), List.flatten(errors)}

      _ ->
        {[], [Error.new("schedules", "must be a list of schedules")]}
    end
  end

  defp schedule(entry, path) when is_map(entry) do
    {name, e1} = required_string(entry, "name", path)
    {cron, e2} = required_string(entry, "cron", path)
    {title, e3} = required_string(entry, "title", path)
    {body, e4} = required_string(entry, "body", path)
    errors = unknown_keys(entry, Schedule.keys(), path) ++ e1 ++ e2 ++ e3 ++ e4

    {%Schedule{name: name || "", cron: cron, title: title, body: body}, errors}
  end

  defp schedule(_entry, path), do: {nil, [Error.new(path, "must be a mapping")]}

  # `docs/design/workflow-grammar-v1.md` § Commands. A mapping of names, each a mapping of its own;
  # absent is no commands at all, which is every workflow written before they existed.
  defp commands(map) do
    case Map.get(map, "commands") do
      nil ->
        {%{}, []}

      commands when is_map(commands) ->
        commands
        |> Enum.map(fn {name, definition} -> command(to_string(name), definition) end)
        |> collect(%{}, fn command, acc -> Map.put(acc, command.name, command) end)

      _ ->
        {%{}, [Error.new("commands", "must be a mapping of command names")]}
    end
  end

  defp command(name, definition) when is_map(definition) do
    path = Error.join("commands", name)
    {run, e1} = required_string(definition, "run", path)
    {env, e2} = optional_string(definition, "env", path)
    {{produces, outputs}, e3} = command_produces(definition, path)
    {timeout_ms, e4} = duration(definition, "timeout", path)
    {resources, e5} = resources(definition, path)
    {secrets, e6} = string_list(definition, "secrets", path)
    {keep_build, e7} = keep_build(definition, path)
    {warm_start, e8} = warm_start(definition, path)
    {os, e9} = os(definition, path)

    command = %Command{
      name: name,
      run: run,
      env: env,
      produces: produces,
      outputs: outputs,
      timeout_ms: timeout_ms,
      resources: resources,
      os: os,
      secrets: secrets || [],
      keep_build: keep_build,
      warm_start: warm_start
    }

    errors = e1 ++ e2 ++ e3 ++ e4 ++ e5 ++ e6 ++ e7 ++ e8 ++ e9
    {command, unknown_keys(definition, @command_keys, path) ++ errors}
  end

  defp command(name, _definition) do
    {%Command{name: name}, [Error.new(Error.join("commands", name), "must be a mapping")]}
  end

  # The exit statuses whose tree is kept: a non-empty list of whole numbers from 0 to 255 (the
  # range a process's exit status has), written as numbers, not as `"*"` or digits in quotes — a
  # status the command is not to mistake for another (`docs/design/workflow-grammar-v1.md`
  # § Commands). Absent keeps nothing.
  defp keep_build(definition, path) do
    keep_path = Error.join(path, "keep_build")

    case Map.get(definition, "keep_build") do
      nil ->
        {[], []}

      [_ | _] = list ->
        if Enum.all?(list, &(is_integer(&1) and &1 in 0..255)),
          do: {Enum.uniq(list), []},
          else: {[], [Error.new(keep_path, "#{inspect(list)} is not a list of exit statuses")]}

      other ->
        {[],
         [
           Error.new(
             keep_path,
             "#{inspect(other)} must be a non-empty list of exit statuses, 0 to 255"
           )
         ]}
    end
  end

  # Absent starts from the ticket's command copy, which is what every command does by default.
  defp warm_start(definition, path) do
    case Map.get(definition, "warm_start") do
      nil ->
        {true, []}

      value when is_boolean(value) ->
        {value, []}

      other ->
        {true,
         [Error.new(Error.join(path, "warm_start"), "#{inspect(other)} must be true or false")]}
    end
  end

  # A name — the log — or a list of at most one name and any number of groups of files.
  defp command_produces(definition, path) do
    produces_path = Error.join(path, "produces")

    case Map.get(definition, "produces") do
      nil ->
        {{nil, []}, []}

      name when is_binary(name) and name != "" ->
        split_produces([name], produces_path)

      list when is_list(list) and list != [] ->
        if Enum.all?(list, &(is_binary(&1) and &1 != "")),
          do: split_produces(list, produces_path),
          else: {{nil, []}, [Error.new(produces_path, "must be a list of non-empty strings")]}

      _other ->
        {{nil, []},
         [Error.new(produces_path, "must be an artifact name, or a list of one and groups")]}
    end
  end

  defp split_produces(names, path) do
    case Enum.split_with(names, &Workflow.group?/1) do
      {groups, []} -> {{nil, groups}, []}
      {groups, [log]} -> {{log, groups}, []}
      {_groups, _many} -> {{nil, []}, [Error.new(path, "names at most one log")]}
    end
  end

  defp duration(map, key, path) do
    case Map.get(map, key) do
      nil ->
        {nil, [Error.new(Error.join(path, key), "is required")]}

      value ->
        case Command.parse_duration(value) do
          {:ok, ms} ->
            {ms, []}

          :error ->
            {nil,
             [
               Error.new(
                 Error.join(path, key),
                 "must be a duration of at most a day: a whole number and one of s, m or h, like 20m"
               )
             ]}
        end
    end
  end

  # An agent state's `timeout`, and the workflow's default for it: optional, written as a command's
  # is, and bounded only by what forge can time (`docs/design/workflow-grammar-v1.md` § Timeout).
  # Where a state may not have one is the validator's.
  defp agent_timeout(map, path) do
    key_path = Error.join(path, "timeout")

    case Map.get(map, "timeout") do
      nil ->
        {nil, []}

      value ->
        case Duration.parse(value, Duration.longest_ms()) do
          {:ok, ms} ->
            {ms, []}

          :error ->
            {nil,
             [
               Error.new(
                 key_path,
                 "must be a duration: a whole number and one of s, m or h, like 3h"
               )
             ]}

          :too_long ->
            {nil,
             [
               Error.new(
                 key_path,
                 "is longer than forge can time (at most #{Duration.format(Duration.longest_ms())})"
               )
             ]}
        end
    end
  end

  defp defaults(map) do
    case Map.get(map, "defaults") do
      nil ->
        {nil, []}

      defaults when is_map(defaults) ->
        {resources, e1} = resources(defaults, "defaults")
        {timeout_ms, e2} = agent_timeout(defaults, "defaults")
        {os, e3} = os(defaults, "defaults")
        {on_return, e4} = start_value(defaults, "on_return", "defaults")
        errors = unknown_keys(defaults, @defaults_keys, "defaults") ++ e1 ++ e2 ++ e3 ++ e4

        {if(errors == [],
           do: %Defaults{
             resources: resources,
             os: os,
             timeout_ms: timeout_ms,
             on_return: on_return
           }
         ), errors}

      _ ->
        {nil, [Error.new("defaults", "must be a mapping")]}
    end
  end

  defp version(map) do
    case Map.get(map, "version") do
      1 -> {1, []}
      nil -> {nil, [Error.new("version", "is required")]}
      _ -> {nil, [Error.new("version", "must be 1")]}
    end
  end

  defp states(map) do
    case Map.get(map, "states") do
      states when is_map(states) and map_size(states) > 0 ->
        states
        |> Enum.map(fn {name, definition} -> state(to_string(name), definition) end)
        |> collect(%{}, fn state, acc -> Map.put(acc, state.name, state) end)

      _ ->
        {%{}, [Error.new("states", "must be a non-empty mapping of state names")]}
    end
  end

  # `proposals: <0..5>`: how many ticket proposals one job of the state may write
  # (`docs/design/ticket-proposals.md` § Any job, and its limit). Where it may stand is the
  # validator's; what a number is, is this.
  defp proposals_limit(map, path) do
    case Map.get(map, "proposals") do
      nil ->
        {nil, []}

      value when is_integer(value) and value >= 0 and value <= 5 ->
        {value, []}

      _ ->
        {nil, [Error.new(Error.join(path, "proposals"), "must be a whole number from 0 to 5")]}
    end
  end

  defp state(name, definition) when is_map(definition) do
    path = Error.join("states", name)
    {prompt, e1} = optional_string(definition, "prompt", path)
    {env, e2} = optional_string(definition, "env", path)
    {inputs, e3} = string_list(definition, "inputs", path)
    {produces, e4} = string_list(definition, "produces", path)
    {outcomes, e5} = string_list(definition, "outcomes", path)
    {budget, e6} = budget(definition, path)
    {on_enter, e7} = on_enter(definition, path)
    {model, e8} = optional_string(definition, "model", path)
    {resources, e9} = resources(definition, path)
    {invoke, e10} = invoke(definition, path)
    {exit, e11} = exit_map(definition, path)
    {may_invoke, e12} = may_invoke(definition, path)
    {on_conflict, e13} = optional_string(definition, "on_conflict", path)
    {secrets, e14} = string_list(definition, "secrets", path)
    {optional, e15} = string_list(definition, "optional", path)
    {effort, e16} = optional_string(definition, "effort", path)
    {chat, e17} = boolean(definition, "chat", path)
    {harness, e18} = harness(definition, path)
    {opens, e19} = optional_string(definition, "opens", path)
    {timeout_ms, e20} = agent_timeout(definition, path)
    {os, e21} = os(definition, path)
    {on_return, e22} = start_value(definition, "on_return", path)
    {proposals, e23} = proposals_limit(definition, path)

    state = %State{
      name: name,
      prompt: prompt,
      env: env,
      model: model,
      effort: effort,
      harness: harness,
      inputs: inputs || [],
      produces: produces || [],
      optional: optional || [],
      outcomes: outcomes,
      budget: budget,
      resources: resources,
      os: os,
      timeout_ms: timeout_ms,
      on_enter: on_enter,
      invoke: invoke,
      exit: exit,
      may_invoke: may_invoke,
      on_conflict: on_conflict,
      secrets: secrets || [],
      chat: chat,
      opens: opens,
      on_return: on_return,
      proposals: proposals
    }

    {state,
     unknown_keys(definition, @state_keys, path) ++
       e1 ++
       e2 ++
       e3 ++
       e4 ++
       e5 ++
       e6 ++
       e7 ++
       e8 ++
       e9 ++
       e10 ++
       e11 ++ e12 ++ e13 ++ e14 ++ e15 ++ e16 ++ e17 ++ e18 ++ e19 ++ e20 ++ e21 ++ e22 ++ e23}
  end

  defp state(name, _definition) do
    {%State{name: name},
     [Error.new(Error.join("states", name), "must be a mapping ({} for a human state)")]}
  end

  # Each entry is a command's name, or a list whose head is the name and whose tail is the argument
  # vector. A whole number in the tail is taken as its digits — `[test, --jobs, 4]` is what anyone
  # writes — and anything else that is not a string is refused rather than guessed at, because the
  # vector reaches `exec` exactly as written.
  defp invoke(definition, path) do
    invoke_path = Error.join(path, "invoke")

    case Map.get(definition, "invoke") do
      nil ->
        {[], []}

      entries when is_list(entries) and entries != [] ->
        entries
        |> Enum.with_index()
        |> Enum.map(fn {entry, index} -> invocation(entry, Error.join(invoke_path, index)) end)
        |> collect([], fn invocation, acc -> acc ++ [invocation] end)

      _ ->
        {[], [Error.new(invoke_path, "must be a non-empty list of commands")]}
    end
  end

  defp invocation(name, _path) when is_binary(name) and name != "",
    do: {%{command: name, args: []}, []}

  defp invocation([name | args], path) when is_binary(name) and name != "" do
    if Enum.all?(args, &(is_binary(&1) or is_integer(&1))),
      do: {%{command: name, args: Enum.map(args, &to_string/1)}, []},
      else: {nil, [Error.new(path, "arguments must be strings")]}
  end

  defp invocation(_entry, path),
    do:
      {nil, [Error.new(path, "must be a command name, or a list of the name and its arguments")]}

  # Keys are exit statuses or `"*"`; values are outcome names. A status may arrive as its digits:
  # the pinned definition is stored as JSON, where every key is a string, and `{0: done}` comes
  # back as `{"0": done}` — refusing that would make every command state's pinning unreadable
  # the first time it is read back.
  defp exit_map(definition, path) do
    exit_path = Error.join(path, "exit")

    case Map.get(definition, "exit") do
      nil ->
        {nil, []}

      exit when is_map(exit) and map_size(exit) > 0 ->
        entries =
          exit
          |> Enum.sort_by(fn {key, _value} -> to_string(key) end)
          |> Enum.map(fn {key, value} -> exit_entry(key, value, exit_path) end)

        errors = Enum.flat_map(entries, &elem(&1, 1))
        {if(errors == [], do: Map.new(entries, &elem(&1, 0))), errors}

      _ ->
        {nil, [Error.new(exit_path, "must be a mapping of exit statuses to outcomes")]}
    end
  end

  defp exit_entry(key, value, path) do
    {status, key_errors} =
      case exit_key(key) do
        {:ok, status} -> {status, []}
        :error -> {key, [Error.new(path, "#{inspect(key)} is not an exit status or \"*\"")]}
      end

    value_errors =
      if is_binary(value) and value != "",
        do: [],
        else: [Error.new(Error.join(path, to_string(key)), "must name an outcome")]

    {{status, value}, key_errors ++ value_errors}
  end

  defp exit_key("*"), do: {:ok, "*"}
  defp exit_key(key) when is_integer(key) and key >= 0, do: {:ok, key}

  defp exit_key(key) when is_binary(key) do
    if Regex.match?(~r/\A[0-9]+\z/, key), do: {:ok, String.to_integer(key)}, else: :error
  end

  defp exit_key(_key), do: :error

  defp may_invoke(definition, path) do
    grants_path = Error.join(path, "may_invoke")

    case Map.get(definition, "may_invoke") do
      nil ->
        {%{}, []}

      grants when is_map(grants) ->
        grants
        |> Enum.map(fn {name, grant} -> grant(to_string(name), grant, grants_path) end)
        |> collect(%{}, fn {name, grant}, acc -> Map.put(acc, name, grant) end)

      _ ->
        {%{}, [Error.new(grants_path, "must be a mapping of command names")]}
    end
  end

  defp grant(name, grant, path) when is_map(grant) do
    path = Error.join(path, name)
    {max, e1} = positive_integer(grant, "max", path, required: true)
    {concurrent, e2} = positive_integer(grant, "concurrent", path, required: false)

    {{name, %{max: max, concurrent: concurrent}},
     unknown_keys(grant, @grant_keys, path) ++ e1 ++ e2}
  end

  defp grant(name, _grant, path),
    do: {{name, nil}, [Error.new(Error.join(path, name), "must be a mapping with max")]}

  # One action or a list of them. Unknown actions are named here rather than in the validator,
  # because the struct holds atoms and an unknown one has nowhere to go.
  defp on_enter(definition, path) do
    known = Enum.map(State.actions(), &Atom.to_string/1)
    action_path = Error.join(path, "on_enter")

    case Map.get(definition, "on_enter") do
      nil ->
        {[], []}

      value when is_binary(value) ->
        on_enter_actions([value], known, action_path)

      value when is_list(value) ->
        on_enter_actions(value, known, action_path)

      _other ->
        {[], [Error.new(action_path, "must be an action or a list of them")]}
    end
  end

  defp on_enter_actions(values, known, path) do
    case Enum.reject(values, &(is_binary(&1) and &1 in known)) do
      [] -> {Enum.map(values, &String.to_existing_atom/1), []}
      bad -> {[], Enum.map(bad, &Error.new(path, "unknown action #{inspect(&1)}"))}
    end
  end

  defp budget(definition, path) do
    budget_path = Error.join(path, "budget")

    case Map.get(definition, "budget") do
      nil ->
        {nil, []}

      budget when is_map(budget) ->
        {turns, e1} = positive_integer(budget, "turns", budget_path, required: true)
        {{tokens, legacy}, e2} = token_amount(budget, "tokens", "cost", budget_path)
        errors = unknown_keys(budget, @budget_keys, budget_path) ++ e1 ++ e2
        {if(errors == [], do: %Budget{turns: turns, tokens: tokens, legacy_cost: legacy}), errors}

      _ ->
        {nil, [Error.new(budget_path, "must be a mapping with turns and tokens")]}
    end
  end

  # Both fields are optional, and that is what makes `defaults:` worth having: a state wanting
  # more memory than the default should not have to restate the core count to get it.
  # `ForgeCore.Workflow.resources/2` is where the chain is walked.
  defp resources(definition, path) do
    resources_path = Error.join(path, "resources")

    case Map.get(definition, "resources") do
      nil ->
        {nil, []}

      resources when is_map(resources) ->
        {memory, e1} = memory(resources, "memory", resources_path)
        {cpu, e2} = positive_integer(resources, "cpu", resources_path, required: false)

        errors =
          unknown_keys(resources, @resources_keys ++ @reserved_resources_keys, resources_path) ++
            reserved_keys(resources, @reserved_resources_keys, resources_path) ++ e1 ++ e2

        {if(errors == [], do: %Resources{memory: memory, cpu: cpu}), errors}

      _ ->
        {nil, [Error.new(resources_path, "must be a mapping of memory and cpu")]}
    end
  end

  # The operating system a job needs: `linux` or `windows`, nil when the key is absent, which
  # resolves to Linux (`ForgeCore.Workflow.os/2`). Parsed to an atom so nothing downstream
  # compares strings; a value of any other kind is refused with the person's own words after the
  # colon (`docs/design/workflow-grammar-v1.md` § Operating system).
  defp os(definition, path) do
    case Map.get(definition, "os") do
      nil -> {nil, []}
      "linux" -> {:linux, []}
      "windows" -> {:windows, []}
      _ -> {nil, [Error.new(Error.join(path, "os"), "`os` must be `linux` or `windows`")]}
    end
  end

  # How a return starts: a state's `on_return`, `defaults`', or a transition's `start`
  # (`docs/design/workflow-grammar-v1.md` § How a return starts). A word, or the by-size map
  # `{resume_below: <tokens>, otherwise: fresh | compact}`, which needs both keys. Nil when the key is
  # absent. Where it may be written is the validator's.
  @start_help "must be one of auto, resume, fresh or compact, or " <>
                "{ resume_below: <tokens>, otherwise: fresh | compact }"

  defp start_value(definition, key, path) do
    key_path = Error.join(path, key)

    case Map.fetch(definition, key) do
      :error ->
        {nil, []}

      {:ok, nil} ->
        {nil, []}

      {:ok, %{} = map} ->
        by_size(map, key_path)

      {:ok, word} ->
        case ForgeCore.Workflow.Start.word(word) do
          {:ok, value} -> {value, []}
          :error -> {nil, [Error.new(key_path, @start_help)]}
        end
    end
  end

  defp by_size(map, key_path) do
    keys = map |> Map.keys() |> Enum.map(&to_string/1)
    unknown = Enum.reject(keys, &(&1 in ~w(resume_below otherwise)))
    below = Map.get(map, "resume_below")
    otherwise = Map.get(map, "otherwise")

    unknown_errors =
      Enum.map(unknown, fn key ->
        Error.new(
          Error.join(key_path, key),
          "unknown key (a by-size start takes resume_below and otherwise)"
        )
      end)

    {tokens, below_errors} =
      case ForgeCore.Usage.parse(below) do
        {:ok, tokens} when tokens > 0 ->
          {tokens, []}

        _ ->
          {nil,
           [
             Error.new(
               Error.join(key_path, "resume_below"),
               "must be a positive number of tokens such as 200k"
             )
           ]}
      end

    {other, other_errors} =
      case ForgeCore.Workflow.Start.word(otherwise) do
        {:ok, word} when word in [:fresh, :compact] ->
          {word, []}

        _ ->
          {nil, [Error.new(Error.join(key_path, "otherwise"), "must be fresh or compact")]}
      end

    errors = unknown_errors ++ below_errors ++ other_errors
    {if(errors == [], do: {:resume_below, tokens, other}), errors}
  end

  defp transitions(map) do
    case Map.get(map, "transitions") do
      transitions when is_list(transitions) ->
        transitions
        |> Enum.with_index()
        |> Enum.map(fn {definition, index} ->
          transition(definition, Error.join("transitions", index))
        end)
        |> collect([], fn transition, acc -> acc ++ [transition] end)

      _ ->
        {[], [Error.new("transitions", "must be a list")]}
    end
  end

  defp transition(definition, path) when is_map(definition) do
    {from, e1} = required_string(definition, "from", path)
    {to, e2} = required_string(definition, "to", path)
    {when_outcome, e3} = optional_string(definition, "when", path)
    {approve, e4} = string_list(definition, "approve", path)
    {max, e5} = positive_integer(definition, "max", path, required: false)
    {queue, e6} = boolean(definition, "queue", path)
    {start, e7} = start_value(definition, "start", path)

    transition = %Transition{
      from: from,
      to: to,
      when: when_outcome,
      approve: approve || [],
      max: max,
      queue: queue,
      start: start
    }

    {transition,
     unknown_keys(definition, @transition_keys, path) ++ e1 ++ e2 ++ e3 ++ e4 ++ e5 ++ e6 ++ e7}
  end

  defp transition(_definition, path) do
    {%Transition{from: nil, to: nil}, [Error.new(path, "must be a mapping")]}
  end

  defp limits(map) do
    case Map.get(map, "limits") do
      limits when is_map(limits) ->
        {{ticket_tokens, legacy}, errors} =
          token_amount(limits, "ticket_tokens", "ticket_cost", "limits")

        errors = unknown_keys(limits, @limit_keys, "limits") ++ errors

        {if(errors == [],
           do: %Limits{ticket_tokens: ticket_tokens, legacy_ticket_cost: legacy}
         ), errors}

      _ ->
        {nil, [Error.new("limits", "must be a mapping with ticket_tokens")]}
    end
  end

  # -- field helpers ------------------------------------------------------------------------

  defp collect(results, initial, put) do
    Enum.reduce(results, {initial, []}, fn {value, errors}, {acc, acc_errors} ->
      {put.(value, acc), acc_errors ++ errors}
    end)
  end

  defp unknown_keys(map, allowed, path) do
    map
    |> Map.keys()
    |> Enum.map(&to_string/1)
    |> Enum.reject(&(&1 in allowed))
    |> Enum.sort()
    |> Enum.map(&Error.new(Error.join(path, &1), "unknown key"))
  end

  defp reserved_keys(map, reserved, path) do
    map
    |> Map.keys()
    |> Enum.map(&to_string/1)
    |> Enum.filter(&(&1 in reserved))
    |> Enum.sort()
    |> Enum.map(&Error.new(Error.join(path, &1), "is reserved"))
  end

  # A memory ceiling: a byte size, and no smaller than the least a job can run in. Refused by name
  # below it, not as "must be a byte size" — `2` is one, and it is the one that took a machine
  # down (`docs/design/workflow-grammar-v1.md` § Resources).
  defp memory(map, key, path) do
    case Map.get(map, key) do
      nil -> {nil, []}
      value -> value |> Resources.parse_bytes() |> ceiling(Error.join(path, key))
    end
  end

  defp ceiling({:ok, bytes}, path) do
    if Resources.enough_memory?(bytes),
      do: {bytes, []},
      else: {nil, [Error.new(path, Resources.too_little_memory())]}
  end

  # Named rather than lumped in with "must be a byte size": `4GB` is what somebody who meant
  # `4GiB` writes, and the two differ by enough to matter to a memory ceiling.
  defp ceiling({:error, {:decimal_unit, binary}}, path),
    do: {nil, [Error.new(path, "must use a binary unit; did you mean #{binary}?")]}

  defp ceiling(:error, path) do
    units = Enum.join(Resources.units(), ", ")
    {nil, [Error.new(path, "must be a positive number of bytes or a size in #{units}")]}
  end

  defp required_string(map, key, path) do
    case Map.get(map, key) do
      value when is_binary(value) and value != "" -> {value, []}
      nil -> {nil, [Error.new(Error.join(path, key), "is required")]}
      _ -> {nil, [Error.new(Error.join(path, key), "must be a non-empty string")]}
    end
  end

  # Named against the registry rather than left to a free string: a state that says `codx` would
  # otherwise run on whatever the project's harness is, which is a quiet substitution.
  defp harness(map, path) do
    case Map.get(map, "harness") do
      nil ->
        {nil, []}

      value when is_binary(value) ->
        if value in ForgeCore.Harness.names(),
          do: {value, []},
          else: {nil, [Error.new(Error.join(path, "harness"), unknown_harness(value))]}

      _ ->
        {nil, [Error.new(Error.join(path, "harness"), unknown_harness(nil))]}
    end
  end

  defp unknown_harness(value) do
    named = if value, do: "#{inspect(value)} is not a harness; ", else: ""
    named <> "must be one of " <> Enum.join(ForgeCore.Harness.names(), ", ")
  end

  defp optional_string(map, key, path) do
    case Map.get(map, key) do
      nil -> {nil, []}
      value when is_binary(value) and value != "" -> {value, []}
      _ -> {nil, [Error.new(Error.join(path, key), "must be a non-empty string")]}
    end
  end

  # Absent reads as false: a pin made before `queue`, `chat` or `release` existed has no key.
  defp boolean(map, key, path) do
    case Map.get(map, key) do
      nil -> {false, []}
      value when is_boolean(value) -> {value, []}
      _ -> {false, [Error.new(Error.join(path, key), "must be true or false")]}
    end
  end

  defp string_list(map, key, path) do
    value = Map.get(map, key)

    cond do
      is_nil(value) -> {nil, []}
      is_list(value) and Enum.all?(value, &(is_binary(&1) and &1 != "")) -> {value, []}
      true -> {nil, [Error.new(Error.join(path, key), "must be a list of non-empty strings")]}
    end
  end

  defp positive_integer(map, key, path, required: required) do
    case Map.get(map, key) do
      value when is_integer(value) and value > 0 -> {value, []}
      nil when required -> {nil, [Error.new(Error.join(path, key), "is required")]}
      nil -> {nil, []}
      _ -> {nil, [Error.new(Error.join(path, key), "must be a positive integer")]}
    end
  end

  # A budget in weighted tokens (`800k`) under `key`, or the older dollar figure under `legacy_key`,
  # converted at `ForgeCore.Usage.per_dollar/0` and remembered as `legacy` so that admission can
  # refuse it by name while a stored spec still runs. Exactly one of the two.
  defp token_amount(map, key, legacy_key, path) do
    case {Map.fetch(map, key), Map.fetch(map, legacy_key)} do
      {{:ok, _}, {:ok, _}} ->
        {{nil, nil},
         [Error.new(Error.join(path, legacy_key), "is replaced by #{key}; give one, not both")]}

      {{:ok, value}, :error} when not is_nil(value) ->
        case Usage.parse(value) do
          {:ok, tokens} -> {{tokens, nil}, []}
          {:error, why} -> {{nil, nil}, [Error.new(Error.join(path, key), why)]}
        end

      {:error, {:ok, dollars}} when is_number(dollars) and dollars >= 0 ->
        {{Usage.from_dollars(dollars), dollars}, []}

      {:error, {:ok, _}} ->
        {{nil, nil}, [Error.new(Error.join(path, legacy_key), "must be a non-negative number")]}

      _ ->
        {{nil, nil}, [Error.new(Error.join(path, key), "is required")]}
    end
  end
end
