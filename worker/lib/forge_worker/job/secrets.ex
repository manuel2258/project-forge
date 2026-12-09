defmodule ForgeWorker.Job.Secrets do
  @moduledoc """
  A job's project secrets on the worker (`docs/design/secrets.md` § Delivery, § Masking).

  The assignment carries them sealed for this worker, this job and the purpose `:secrets`
  (`ForgeCore.Job.Credential`), and **this holds nothing but that ciphertext**: every use opens it
  again — once for the file a process is spawned to load (`ForgeWorker.Job.Exec`), and once for
  each piece of text masked before it leaves the machine. Opening a few kilobytes is cheap, and a
  value opened inside one call is gone when the call returns, so no process — the link, the job's
  task, the runner, a conversation — holds the opened secrets in its state or mailbox. What the
  harness *prints* of one is another matter: it passes through those processes unmasked until it
  leaves the machine, as all its output does (`secrets.md` § Masking). The key is this machine's
  own token, read from `ForgeWorker.Config` when it is needed, as the credential's is.

  **The worker refuses a reserved name again** (`ForgeCore.Secret`), whatever the platform sent:
  a row written around the platform's changeset, or a platform older than the list, cannot put
  `ANTHROPIC_BASE_URL` in front of a harness. A refused name is left out of the environment and
  said in the machine's log; its value is still masked.

  **Masking is the exact value and its JSON-escaped forms**, replaced with `[secret NAME]` — what
  an `env` dump or an echoed configuration file shows, in an event, a transcript, a session file, a
  command's log, a document or a failure's reason. A value encoded, split or reversed passes; masking is against
  accidents, not against an agent that means it (§ Masking).
  """

  alias ForgeCore.Job.Credential, as: Sealed
  alias ForgeWorker.{Config, Log}

  @enforce_keys [:job_id]
  # `sealed` is the project's secrets and may be absent; `credential` is the job's own inference
  # credential, sealed as it was delivered, which **is masked and never put in the environment by
  # this module** — it reaches the harness by its driver (`docs/design/secrets.md` § Masking a
  # job's own credential).
  #
  # `job_dir`, when given, is where to look for a login Codex rewrote: its refreshed tokens are
  # not in the sealed credential, so they are read from `auth.json` as it is when something is
  # masked, and a log line quoting one is masked like the delivered ones.
  #
  # `swapped` is every credential the run was swapped *to* (`add_credential/3`), sealed as each was
  # delivered, **masked exactly as the first is**: a run that holds a credential it no longer runs on
  # may still print it (`docs/design/credentials.md` § Swapping a credential in place).
  defstruct [:job_id, :sealed, :credential, :job_dir, swapped: []]

  @type t :: %__MODULE__{
          job_id: String.t(),
          sealed: String.t() | nil,
          credential: String.t() | nil,
          job_dir: String.t() | nil,
          swapped: [String.t()]
        }

  @doc "The sealed secrets an assignment carries, or nil for a job that holds none."
  @spec from_assignment(map()) :: t() | nil
  # `is_binary(job_id)` is an **equivalent mutant** as far as the suite goes: the platform always
  # sends one. It stays because this reads the wire, and a job id that is not a string would raise
  # in the seal's associated data rather than read as no secrets.
  def from_assignment(assignment, job_dir \\ nil)

  def from_assignment(%{"job_id" => job_id} = assignment, job_dir) when is_binary(job_id) do
    sealed = if is_binary(assignment["secrets"]), do: assignment["secrets"]

    credential =
      case assignment["credential"] do
        %{"sealed" => credential} when is_binary(credential) -> credential
        _none -> nil
      end

    if sealed || credential,
      do: %__MODULE__{job_id: job_id, sealed: sealed, credential: credential, job_dir: job_dir}
  end

  def from_assignment(_assignment, _job_dir), do: nil

  @doc """
  `secrets` with a credential the run was swapped to added to what is masked: the map the platform
  answered with (`%{"sealed" => …}`). A job that held nothing before holds this now.
  """
  @spec add_credential(t() | nil, String.t(), map()) :: t() | nil
  def add_credential(secrets, job_id, %{"sealed" => sealed}) when is_binary(sealed) do
    case secrets do
      nil -> %__MODULE__{job_id: job_id, swapped: [sealed]}
      %__MODULE__{} = held -> %{held | swapped: held.swapped ++ [sealed]}
    end
  end

  def add_credential(secrets, _job_id, _no_credential), do: secrets

  @doc """
  The login Codex last wrote in this job's `HOME`, sealed as a credential is, or nil when there is
  none. Masking knows a login's *refreshed* tokens only by reading `auth.json` when it masks, and a
  swap replaces or removes that file: so the file as it stands when the run is about to be swapped
  is added to what is masked (`add_credential/3`), and the tokens Codex refreshed before the swap
  stay masked in a transcript and a session that are masked after it
  (`docs/design/credentials.md` § Swapping a credential in place).
  """
  @spec retire(String.t(), String.t()) :: %{String.t() => String.t()} | nil
  def retire(job_dir, job_id) do
    with {:ok, text} <- ForgeWorker.Job.Dir.read_auth(job_dir),
         {:ok, hash} <- Sealed.token_hash(Config.token()) do
      %{"sealed" => Sealed.seal(text, hash, job_id)}
    else
      _none -> nil
    end
  end

  @doc """
  The secrets, opened: a map of name to value. `:error` when they will not open — another worker's
  key, another job's, another purpose's, a byte changed — or are not a map of strings.
  """
  @spec open(t() | nil) :: {:ok, %{String.t() => String.t()}} | :error
  def open(nil), do: {:ok, %{}}

  def open(%__MODULE__{sealed: nil}), do: {:ok, %{}}

  def open(%__MODULE__{job_id: job_id, sealed: sealed}) do
    with {:ok, token_hash} <- Sealed.token_hash(Config.token()),
         {:ok, json} <- Sealed.open(sealed, token_hash, job_id, :secrets),
         {:ok, %{} = secrets} <- Jason.decode(json),
         true <- Enum.all?(secrets, fn {name, value} -> is_binary(name) and is_binary(value) end) do
      {:ok, secrets}
    else
      _unopened -> :error
    end
  end

  @doc """
  Whether a job may start: its secrets open, or it has none. A job that names a secret and cannot
  read it does not run without it — it fails here, before anything is spawned.
  """
  @spec check(t() | nil) :: :ok | {:error, :secrets_unopened}
  def check(secrets) do
    case open(secrets) do
      {:ok, _secrets} -> :ok
      :error -> {:error, :secrets_unopened}
    end
  end

  @doc """
  The environment entries for a spawn: `{name, {:secret, value}}` for every name the job may be
  given, which the runner and a command put in the process's environment and never its arguments.
  A reserved name, or one no secret could have, is left out and said once in the machine's log.
  """
  @spec env(t() | nil) :: [{String.t(), {:secret, String.t()}}]
  def env(nil), do: []

  def env(%__MODULE__{job_id: job_id} = secrets) do
    case open(secrets) do
      {:ok, opened} ->
        {allowed, refused} =
          Enum.split_with(opened, fn {name, _value} ->
            ForgeCore.Secret.validate_name(name) == :ok
          end)

        refuse(refused, job_id)
        Enum.map(allowed, fn {name, value} -> {name, {:secret, value}} end)

      :error ->
        Log.line("secrets.unopened", :error, "the job's secrets would not open; none were set",
          job_id: job_id
        )

        []
    end
  end

  defp refuse([], _job_id), do: :ok

  defp refuse(refused, job_id) do
    names = Enum.map_join(refused, ", ", fn {name, _value} -> name end)

    Log.line(
      "secrets.refused",
      :error,
      "#{names} may not be a secret's name and was not set: a job's environment needs it",
      job_id: job_id
    )
  end

  @doc """
  `term` with every value of `secrets` replaced by `[secret NAME]`, in every binary it contains —
  a string, or the strings in a list, a tuple, or a map's keys and values, however deep. A struct
  is left as it is: nothing a job writes arrives as one.
  """
  @spec mask(t() | nil, term()) :: term()
  def mask(nil, term), do: term

  def mask(secrets, term) do
    case replacements(secrets) do
      [] -> term
      replacements -> mask_term(term, Enum.map(replacements, &compile/1))
    end
  end

  @doc "`event` with its payload masked: what a harness event carries out to the platform."
  @spec mask_event(t() | nil, map()) :: map()
  def mask_event(nil, event), do: event

  def mask_event(secrets, %{payload: payload} = event),
    do: %{event | payload: mask(secrets, payload)}

  @doc """
  Masks the file at `path` in place, before it is uploaded. Read and written whole: the files
  this is for — a transcript, a session, a command's log — are the job's own and bounded by its
  run, and a value split across two reads of a stream is the kind of value masking does not
  claim to catch anyway.
  """
  @spec mask_file(t() | nil, String.t() | nil) :: :ok
  def mask_file(nil, _path), do: :ok
  def mask_file(_secrets, nil), do: :ok

  def mask_file(secrets, path) do
    with {:ok, contents} <- File.read(path),
         masked when masked != contents <- mask(secrets, contents) do
      File.write!(path, masked)
    end

    :ok
  end

  # Each value and, where they differ, its JSON-escaped forms — a value with a quote, a backslash or
  # a line break is written escaped in an event or a transcript line — each pointing at its name.
  # Two escaped forms, because a control character is `\u001B` from Jason and `\u001b` from the
  # harness's own JSON (Node's and Bun's), and a transcript line is the harness's.
  defp replacements(secrets) do
    case open(secrets) do
      {:ok, opened} ->
        (Enum.to_list(opened) ++ credential_values(secrets))
        |> Enum.reject(fn {_name, value} -> value == "" end)
        |> Enum.flat_map(fn {name, value} ->
          encoded = Jason.encode!(value)
          escaped = binary_part(encoded, 1, byte_size(encoded) - 2)
          lower = Regex.replace(~r/\\u[0-9A-F]{4}/, escaped, &String.downcase/1)
          Enum.uniq([{value, name}, {escaped, name}, {lower, name}])
        end)

      :error ->
        []
    end
  end

  # The job's own credential: a token or key as it was, and for a ChatGPT login each of the three
  # tokens it holds and the file whole, so a log line quoting either is masked. A credential that
  # will not open masks nothing, as secrets that will not open mask nothing.
  defp credential_values(%__MODULE__{credential: nil, swapped: []}), do: []

  defp credential_values(%__MODULE__{
         job_id: job_id,
         credential: first,
         swapped: swapped,
         job_dir: dir
       }) do
    sealed = Enum.reject([first | swapped], &is_nil/1)

    Enum.flat_map(sealed, &opened_credential(&1, job_id)) ++ rewritten_tokens(dir)
  end

  defp opened_credential(sealed, job_id) do
    with {:ok, token_hash} <- Sealed.token_hash(Config.token()),
         {:ok, secret} <- Sealed.open(sealed, token_hash, job_id) do
      [{"credential", secret} | login_tokens(secret)]
    else
      _unopened -> []
    end
  end

  # The tokens of the `auth.json` as Codex has left it, which a refresh changes. Nothing for a job
  # that holds no login, or whose file is not one.
  defp rewritten_tokens(nil), do: []

  defp rewritten_tokens(job_dir) do
    case ForgeWorker.Job.Dir.read_auth(job_dir) do
      {:ok, text} -> login_tokens(text)
      :error -> []
    end
  end

  # `OPENAI_API_KEY` is the file's own field for a key and is null in a ChatGPT login; a file
  # that holds one has a secret the three tokens do not cover, and it is masked on its own.
  defp login_tokens(text) do
    case Jason.decode(text) do
      {:ok, %{"tokens" => %{} = tokens} = login} ->
        for {value, _key} <-
              Enum.map(~w(access_token refresh_token id_token), &{tokens[&1], &1}) ++
                [{login["OPENAI_API_KEY"], "OPENAI_API_KEY"}],
            is_binary(value) and value != "",
            do: {"credential", value}

      _not_a_login ->
        []
    end
  end

  defp compile({value, name}), do: {:binary.compile_pattern(value), name}

  # **Every match of every value, then the spans they cover.** One combined pattern took the
  # longest match at each place and moved on, so where two values overlapped without one holding
  # the other the second's tail was left in the clear. Each value is found on its own, overlapping
  # matches are merged into one span, and the span is named by every value in it that is not
  # inside a longer one — so a value that contains another is still named once, and two secrets
  # holding the same value are both named.
  defp mask_term(text, compiled) when is_binary(text) do
    case for(
           {pattern, name} <- compiled,
           {at, length} <- :binary.matches(text, pattern),
           do: {at, at + length, name}
         ) do
      [] -> text
      matches -> matches |> Enum.sort() |> spans([]) |> splice(text, 0, [])
    end
  end

  defp mask_term(list, compiled) when is_list(list), do: Enum.map(list, &mask_term(&1, compiled))

  defp mask_term(tuple, compiled) when is_tuple(tuple),
    do: tuple |> Tuple.to_list() |> mask_term(compiled) |> List.to_tuple()

  defp mask_term(%_{} = struct, _compiled), do: struct

  defp mask_term(%{} = map, compiled),
    do:
      Map.new(map, fn {key, value} -> {mask_term(key, compiled), mask_term(value, compiled)} end)

  defp mask_term(other, _compiled), do: other

  # Sorted matches into spans: one that starts inside the current span extends it.
  defp spans([], acc), do: Enum.reverse(acc)

  defp spans([{from, to, _name} = match | rest], [{span_from, span_to, matches} | acc])
       when from < span_to,
       do: spans(rest, [{span_from, max(to, span_to), [match | matches]} | acc])

  defp spans([{from, to, _name} = match | rest], acc),
    do: spans(rest, [{from, to, [match]} | acc])

  defp splice([], text, at, acc),
    do: IO.iodata_to_binary(Enum.reverse([binary_part(text, at, byte_size(text) - at) | acc]))

  defp splice([{from, to, matches} | rest], text, at, acc),
    do: splice(rest, text, to, [label(matches), binary_part(text, at, from - at) | acc])

  defp label(matches) do
    matches
    |> Enum.reject(fn {from, to, _name} ->
      Enum.any?(matches, fn {f, t, _n} -> f <= from and to <= t and t - f > to - from end)
    end)
    |> Enum.sort()
    |> Enum.map_join(fn {_from, _to, name} -> "[secret #{name}]" end)
  end
end
