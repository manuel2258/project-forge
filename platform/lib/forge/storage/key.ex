defmodule Forge.Storage.Key do
  @moduledoc """
  Storage keys: `<prefix>/<rest>`, built here and opaque everywhere else. Nothing parses a
  key to recover a job id; the database already knows. See `docs/design/storage.md`.
  """

  @max_bytes 512
  @segment ~r/\A[a-z0-9][a-z0-9._-]*\z/

  @doc "A per-job blob: transcripts and anything else tied to one run."
  @spec job(String.t(), String.t()) :: String.t()
  def job(job_id, name), do: "job/#{job_id}/#{name}"

  @doc """
  A short random suffix for a key minted per assignment: a resumed run's transcript, a command's
  log, a run's groups of files each get their own, and the store refuses to overwrite a key.
  Lower case, so it reads as one in a listing.
  """
  @spec nonce() :: String.t()
  def nonce,
    do: :crypto.strong_rand_bytes(6) |> Base.url_encode64(padding: false) |> String.downcase()

  @doc """
  Whether `key` is one of `job_id`'s own — what a worker reports for a job is recorded only if so.
  Validated first, as the store validates it, so `job/<id>/../<other>` is not under `job/<id>/`
  as a string and somewhere else as a key.
  """
  @spec job?(term(), String.t()) :: boolean()
  def job?(key, job_id),
    do: match?({:ok, _key}, validate(key)) and String.starts_with?(key, job(job_id, ""))

  @doc """
  The job a key was minted for: the id in `job/<id>/…`, or nil for any other prefix. **Used for
  one thing only** — adding a put's bytes to the subject that holds them
  (`Forge.Archiving.add_bytes/2`) — by a caller whose token was already verified for this very key,
  which is why it is not a way to learn whose a key is.
  """
  @spec owner_job(String.t()) :: String.t() | nil
  def owner_job("job/" <> rest) do
    with [id, _name] <- String.split(rest, "/", parts: 2),
         {:ok, _uuid} <- Ecto.UUID.cast(id) do
      id
    else
      _other -> nil
    end
  end

  def owner_job(_key), do: nil

  @doc """
  A prefix under a job's own keys, ending in `/`, for a token that may `put` beneath it: a run's
  groups of files (`docs/design/storage.md` § Keys).
  """
  @spec job_prefix(String.t(), String.t()) :: String.t()
  def job_prefix(job_id, name), do: "job/#{job_id}/#{name}/"

  @doc "A worker seed. `seed_id` identifies the contents, not the time it was made."
  @spec seed(String.t(), String.t()) :: String.t()
  def seed(project, seed_id), do: "seed/#{project}/#{seed_id}"

  @doc "A content-addressed blob not tied to one job. `hash` is `sha256:<hex>`."
  @spec artifact(String.t()) :: String.t()
  def artifact("sha256:" <> hex), do: "artifact/#{hex}"

  @doc """
  A file a person uploaded, by the id of its staging row. **Not content-addressed**, on purpose:
  two identical files would share one object, and withdrawing one would delete the other's bytes;
  the hash is also unknown until the bytes have arrived and the key has to exist before that
  (`docs/design/storage.md` § Keys).
  """
  @spec upload(String.t()) :: String.t()
  def upload(id), do: "upload/#{String.downcase(id)}"

  @doc """
  An archive's pack: every packed file of one ticket or chat, `generation` counting the times it was
  archived. **No token is ever minted for it** (`Forge.Storage.Token`) and no door serves it: only an
  unpack and the archive's own run read it (`docs/design/storage.md` § Retention and archiving).
  """
  @spec pack(String.t(), pos_integer()) :: String.t()
  def pack(subject_id, generation), do: "pack/#{subject_id}/#{generation}.tar.zst"

  @doc "Whether `key` is in the pack namespace."
  @spec pack?(term()) :: boolean()
  def pack?("pack/" <> _rest), do: true
  def pack?(_key), do: false

  @doc """
  Checks a prefix for `Forge.Storage.list/1`: whole segments, then either a `/` or the start of one
  more segment. Validated with the key's own segment rule, so `job/../x/` is no more a prefix than
  it is a key.
  """
  @spec validate_prefix(term()) :: {:ok, String.t()} | {:error, :invalid_key}
  def validate_prefix(prefix) when is_binary(prefix) do
    segments = String.split(prefix, "/")
    {last, whole} = List.pop_at(segments, -1)

    if byte_size(prefix) <= @max_bytes and whole != [] and
         Enum.all?(whole, &Regex.match?(@segment, &1)) and
         (last == "" or Regex.match?(@segment, last)) do
      {:ok, prefix}
    else
      {:error, :invalid_key}
    end
  end

  def validate_prefix(_prefix), do: {:error, :invalid_key}

  @doc """
  Checks a key before it reaches an implementation, so no implementation has to. Lowercase
  segments, no traversal, no leading or trailing slash, at most #{@max_bytes} bytes.
  """
  @spec validate(term()) :: {:ok, String.t()} | {:error, :invalid_key}
  def validate(key) when is_binary(key) do
    segments = String.split(key, "/")

    if byte_size(key) <= @max_bytes and length(segments) >= 2 and
         Enum.all?(segments, &Regex.match?(@segment, &1)) do
      {:ok, key}
    else
      {:error, :invalid_key}
    end
  end

  def validate(_key), do: {:error, :invalid_key}
end
