defmodule Forge.Actor do
  @moduledoc """
  Who did a thing, as the contexts below `Forge.Operator` take it.

  A person is `{:user, id}`, a person acting through one of their tokens is
  `{:user, id, {:via, token_id, token_name}}`, a person through a job or conversation they granted
  access to is `{:user, id, {:via_job, token_id, job_id, words}}` (`docs/design/tokens.md` § A job's
  access: `words` is `implementing #2` or `this chat`) and a project token using the API is
  `{:api, id, name}`; the engine itself is `:system`. The name is carried so an event or a version can say who without a lookup,
  and so a token that has since been revoked reads the same.

  Callers that only ever had a person used to pass a bare user id (or `nil` for nobody), and the
  engine's entry points still accept that shape: `of/1` is the one place it is turned into an actor.
  """

  alias Forge.Accounts.User
  alias Forge.Git.Token

  @type via ::
          {:via, String.t(), String.t()} | {:via_job, String.t(), String.t(), String.t()}
  @type t ::
          :system
          | {:user, String.t()}
          | {:user, String.t(), via()}
          | {:api, String.t(), String.t()}

  @doc "The actor for a user, a token, an id or nobody."
  @spec of(User.t() | Token.t() | String.t() | nil | t()) :: t()
  def of(nil), do: :system
  def of(:system), do: :system
  def of(id) when is_binary(id), do: {:user, id}
  def of({:user, id} = actor) when is_binary(id), do: actor

  def of({:user, id, {:via, tid, name}} = actor)
      when is_binary(id) and is_binary(tid) and is_binary(name),
      do: actor

  def of({:user, id, {:via_job, tid, job_id, words}} = actor)
      when is_binary(id) and is_binary(tid) and is_binary(job_id) and is_binary(words),
      do: actor

  def of({:api, id, name} = actor) when is_binary(id) and is_binary(name), do: actor
  def of(%User{id: id}), do: {:user, id}

  # A job's token acts as the person who granted it access, through the job; with no grant in force
  # it acts as nobody (`Forge.Tokens.Guard.person_id/1`), which its token name says.
  def of(%Token{job_id: job_id, id: id, grant: %{granter_id: granter_id}, job: %{} = job})
      when is_binary(job_id) and is_binary(granter_id),
      do: {:user, granter_id, {:via_job, id, job_id, Forge.Grants.words(job)}}

  def of(%Token{id: id, name: name, owner_id: owner_id}) when is_binary(owner_id),
    do: {:user, owner_id, {:via, id, name || "token"}}

  def of(%Token{id: id, name: name}), do: {:api, id, name}

  @doc """
  The person behind an actor with the token dropped: `{:user, id}`. For the places that compare who
  someone is (the holder of a take-over, the author of a page write) and not how they came.
  """
  @spec person(t() | String.t() | nil) :: t()
  def person(who) do
    case of(who) do
      {:user, id, {:via, _tid, _name}} -> {:user, id}
      {:user, id, {:via_job, _tid, _job, _words}} -> {:user, id}
      other -> other
    end
  end

  @doc """
  The token a person acted through, `{token_id, name}`, whether it is one of theirs (`{:via, …}`) or
  a job's (`{:via_job, …}`, named by its words): nil for anyone else. For the places that record
  the token beside the person.
  """
  @spec via_token(t() | String.t() | nil) :: {String.t(), String.t()} | nil
  def via_token(who) do
    case of(who) do
      {:user, _id, {:via, tid, name}} -> {tid, name}
      {:user, _id, {:via_job, tid, _job, words}} -> {tid, words}
      _other -> nil
    end
  end

  @doc """
  The two columns an answer, an approval or a proposal decision names its author in: exactly one of
  them is set, and the database says so too.
  """
  @spec columns(t() | String.t()) :: %{
          user_id: String.t() | nil,
          token_id: String.t() | nil,
          via_token_id: String.t() | nil
        }
  def columns(who) do
    case of(who) do
      {:user, id} ->
        %{user_id: id, token_id: nil, via_token_id: nil}

      {:user, id, {:via, tid, _name}} ->
        %{user_id: id, token_id: nil, via_token_id: tid}

      {:user, id, {:via_job, tid, _job, _words}} ->
        %{user_id: id, token_id: nil, via_token_id: tid}

      {:api, id, _name} ->
        %{user_id: nil, token_id: id, via_token_id: nil}
    end
  end

  @doc "The user behind an actor, or nil when it is not a person."
  @spec user_id(t() | String.t() | nil) :: String.t() | nil
  def user_id(who) do
    case of(who) do
      {:user, id} -> id
      {:user, id, {:via, _tid, _name}} -> id
      {:user, id, {:via_job, _tid, _job, _words}} -> id
      _other -> nil
    end
  end

  @doc """
  Refuses a changeset in which a person and a token both wrote a row, or neither did. The database
  says the same (`num_nonnulls(user_id, token_id) = 1`), because a changeset is not the only writer.
  """
  @spec validate_one_author(Ecto.Changeset.t()) :: Ecto.Changeset.t()
  def validate_one_author(changeset) do
    import Ecto.Changeset

    if is_nil(get_field(changeset, :user_id)) == is_nil(get_field(changeset, :token_id)),
      do: add_error(changeset, :user_id, "exactly one of a user and a token wrote this"),
      else: changeset
  end
end
