defmodule Forge.Credentials.Credential do
  @moduledoc """
  A secret an agent authenticates with, and the person who owns it.
  `docs/design/credentials.md` § What a credential is.

  **The secret is never loaded by an ordinary query.** `load_in_query: false` means a struct from
  `Repo.all/1` or `Repo.get/2` does not carry even the ciphertext, and `redact: true` means
  `inspect/1` leaves the field out on the one path that does select it. A page listing
  credentials therefore holds nothing secret in its assigns as a consequence of the query rather
  than of anybody's care — which is the only kind of guarantee that survives the next edit.

  The plaintext never enters a changeset either: `create_changeset/2` seals it on the way in, so
  a changeset that is logged, returned or inspected carries ciphertext at worst, and `inspect/1`
  leaves even that out.
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias Forge.Provisioning.Vault

  # Associated data of this table's own, so a provider credential's ciphertext does not open here
  # and this table's does not open there (`Forge.Provisioning.Vault.seal/2`).
  @label "forge/credentials/v1"

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "credentials" do
    belongs_to :user, Forge.Accounts.User
    field :name, :string
    field :harness, :string
    field :kind, :string
    field :secret, :string, redact: true, load_in_query: false
    field :daily_limit, :integer
    # What a ChatGPT login names of itself, and when a returned one was last accepted; the date a
    # Codex access token's owner says it expires. None is a secret (`Forge.Harness.Codex`).
    field :account_id, :string
    field :plan, :string
    field :expires_on, :date
    field :renewed_at, :utc_datetime
    field :models, {:array, :map}
    field :checked_at, :utc_datetime
    field :check_error, :string
    field :revoked_at, :utc_datetime

    # The one ruleset of its owner's this credential follows, or none (`credentials.md` § Rules and
    # rulesets). Cleared when the credential is revoked.
    field :ruleset_id, :binary_id

    # The size its owner says it is (`credentials.md` § A credential's plan): null is *not set*,
    # which counts as Pro. The weights are set exactly when the plan is `custom`. **Not `plan`**,
    # which is what a ChatGPT login says of itself.
    field :weight_plan, :string
    field :weight_five_hour, :decimal
    field :weight_weekly, :decimal

    timestamps(type: :utc_datetime)
  end

  @type t :: %__MODULE__{}

  @plan_fields [:weight_plan, :weight_five_hour, :weight_weekly]

  # A custom weight: above 0, at most 100, two decimals (`credentials.md` § A credential's plan).
  @weight_max Decimal.new(100)

  @doc """
  A new credential, with its secret sealed.

  `secret` is the plaintext string a person typed and is never cast: it is sealed here and the
  ciphertext is the only form the changeset carries. A harness this node does not know, or a kind
  that harness does not take, is refused where it was chosen rather than at the first job that
  tries to use it.
  """
  @spec create_changeset(t(), map()) :: Ecto.Changeset.t()
  def create_changeset(credential, attrs) do
    {secret, attrs} = pop_secret(attrs)

    credential
    |> cast(attrs, [:user_id, :name, :harness, :kind, :daily_limit, :expires_on])
    |> cast_plan(attrs)
    |> update_change(:name, &String.trim/1)
    |> validate_required([:user_id, :name, :harness, :kind])
    |> validate_length(:name, min: 1, max: 100)
    |> validate_number(:daily_limit, greater_than: 0)
    |> validate_kind()
    |> validate_plan()
    |> put_secret(secret)
    |> unique_constraint(:name,
      name: :credentials_live_name_index,
      message: "is already one of your credentials"
    )
    |> check_constraint(:secret, name: :secret_until_revoked)
    |> foreign_key_constraint(:user_id)
  end

  @doc """
  A change of plan on a live credential: the plan, and for Custom its two weights. Anything the
  form would not offer is refused here with the reason on the field it is about, and nothing is
  written: a plan that is not one of the six, a named plan on a Codex credential, a Custom weight
  that is missing, not a number, not above 0, over 100 or with more than two decimals. A named plan
  clears the weights, so a row never holds a custom weight on a plan that does not use it.
  """
  @spec plan_changeset(t(), map()) :: Ecto.Changeset.t()
  def plan_changeset(credential, attrs) do
    credential
    |> change()
    |> cast_plan(attrs)
    |> validate_plan()
  end

  # An empty plan is *not set*: a select's blank option arrives as "", which `cast/4` reads as
  # nothing. The weights are cast as numbers, so text that is not one is refused in words on its own
  # field; what was typed is kept by whoever draws the form again.
  #
  # Weights typed beside a plan that is not Custom are not read at all — a form that still holds
  # them is not refused for numbers it will not store.
  defp cast_plan(changeset, attrs) do
    attrs = Map.new(attrs, fn {key, value} -> {to_string(key), value} end)

    attrs =
      if attrs["weight_plan"] == "custom",
        do: attrs,
        else: Map.drop(attrs, ["weight_five_hour", "weight_weekly"])

    cast(changeset, attrs, @plan_fields, message: fn _field, _value -> "must be a number" end)
  end

  defp validate_plan(changeset) do
    plan = get_field(changeset, :weight_plan)
    harness = get_field(changeset, :harness)

    changeset
    |> validate_inclusion(:weight_plan, Forge.Credentials.Plans.offered(harness) -- [nil],
      message: "is not a plan this credential may be on"
    )
    |> plan_weights(plan)
    |> check_constraint(:weight_plan, name: :weight_plan_known)
    |> check_constraint(:weight_five_hour, name: :weights_when_custom)
    |> check_constraint(:weight_five_hour, name: :weights_in_range)
    |> check_constraint(:weight_weekly, name: :weights_in_range)
  end

  defp plan_weights(changeset, "custom") do
    Enum.reduce([:weight_five_hour, :weight_weekly], changeset, fn field, changeset ->
      changeset
      |> validate_required(field, message: "is required for a custom plan")
      |> validate_weight(field)
    end)
  end

  # Any other plan uses no weights of its own, so none are kept.
  defp plan_weights(changeset, _plan) do
    changeset
    |> put_change(:weight_five_hour, nil)
    |> put_change(:weight_weekly, nil)
  end

  defp validate_weight(changeset, field) do
    validate_change(changeset, field, fn ^field, weight ->
      cond do
        Decimal.compare(weight, 0) != :gt ->
          [{field, "must be above 0"}]

        Decimal.compare(weight, @weight_max) == :gt ->
          [{field, "must be at most 100"}]

        Decimal.compare(Decimal.round(weight, 2), weight) != :eq ->
          [{field, "takes at most two decimals"}]

        true ->
          []
      end
    end)
  end

  # The kind is checked against the harness it is for, which is also how an unknown harness is
  # found: a harness this node has no driver for takes no kinds at all.
  defp validate_kind(changeset) do
    harness = get_field(changeset, :harness)

    case Forge.Harness.driver(harness) do
      {:error, :unknown_harness} ->
        add_error(changeset, :harness, "is not a harness this node knows")

      {:ok, driver} ->
        validate_inclusion(changeset, :kind, Enum.map(driver.kinds(), &elem(&1, 0)),
          message: "is not a kind of secret #{driver.label()} takes"
        )
    end
  end

  defp pop_secret(attrs) do
    case Map.pop(attrs, :secret) do
      {nil, attrs} -> Map.pop(attrs, "secret")
      {secret, attrs} -> {secret, attrs}
    end
  end

  # Whitespace is trimmed because a pasted token picks up a newline more often than not, and a
  # token with one in it is refused by the provider with a message that does not say why.
  defp put_secret(changeset, secret) when is_binary(secret) do
    case String.trim(secret) do
      "" -> add_error(changeset, :secret, "is required")
      token -> put_change(changeset, :secret, seal(token))
    end
  end

  defp put_secret(changeset, _secret), do: add_error(changeset, :secret, "is required")

  @doc "Seals a secret for this table."
  @spec seal(String.t()) :: String.t()
  def seal(token) when is_binary(token), do: Vault.seal(%{"token" => token}, @label)

  @doc """
  Opens a sealed secret, or `:error` when it cannot be — a rotated `secret_key_base`, a revoked
  row whose secret is gone, or ciphertext from another table.
  """
  @spec open(String.t() | nil) :: {:ok, map()} | :error
  def open(sealed), do: Vault.open(sealed, @label)
end
