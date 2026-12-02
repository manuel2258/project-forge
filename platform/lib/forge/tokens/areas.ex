defmodule Forge.Tokens.Areas do
  @moduledoc """
  The seven API areas a token may hold, each *none*, *read* or *write* (write includes read), and
  the words for them (`docs/design/tokens.md` § The areas).

  Decisions is only *none* or *write*: it adds nothing readable over the baseline and Tickets
  read. Pure: no process, no database.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @areas [:tickets, :decisions, :documents, :pages, :builds, :milestones, :schedules]
  @levels [:none, :read, :write]

  @labels %{
    tickets: "tickets",
    decisions: "decisions",
    documents: "documents",
    pages: "pages",
    builds: "build copies",
    milestones: "milestones",
    schedules: "schedules"
  }

  @type area :: :tickets | :decisions | :documents | :pages | :builds | :milestones | :schedules
  @type level :: :none | :read | :write
  @type need :: {area(), :read | :write}
  @type t :: %__MODULE__{}

  @primary_key false
  embedded_schema do
    field :tickets, Ecto.Enum, values: @levels, default: :none
    field :decisions, Ecto.Enum, values: @levels, default: :none
    field :documents, Ecto.Enum, values: @levels, default: :none
    field :pages, Ecto.Enum, values: @levels, default: :none
    field :builds, Ecto.Enum, values: @levels, default: :none
    field :milestones, Ecto.Enum, values: @levels, default: :none
    field :schedules, Ecto.Enum, values: @levels, default: :none
  end

  @doc "The areas, in the order a form draws them."
  @spec areas() :: [area()]
  def areas, do: @areas

  @doc "The levels an area offers: Decisions has no *read*."
  @spec levels(area()) :: [level()]
  def levels(:decisions), do: [:none, :write]
  def levels(_area), do: @levels

  @doc "The words for an area, as the form and a row say it."
  @spec label(area()) :: String.t()
  def label(area), do: Map.fetch!(@labels, area)

  @doc false
  def changeset(areas, attrs) do
    areas
    |> cast(attrs, @areas)
    |> validate_inclusion(:decisions, [:none, :write], message: "is none or write")
  end

  @doc "No area at all."
  @spec none() :: t()
  def none, do: %__MODULE__{}

  @doc "Every area at `level` (Decisions at *write* when `level` is *read* is not offered: *none*)."
  @spec all(:read | :write) :: t()
  def all(:write), do: struct!(__MODULE__, Map.new(@areas, &{&1, :write}))

  def all(:read),
    do: struct!(__MODULE__, Map.new(@areas, &{&1, if(&1 == :decisions, do: :none, else: :read)}))

  @doc """
  Builds areas from a keyword or map of `area => level` (levels as atoms or strings); unknown areas
  and levels are dropped, so a forged form key is no area. Decisions *read* is *none*.
  """
  @spec build(map() | keyword()) :: t()
  def build(levels) do
    levels = Map.new(levels, fn {k, v} -> {to_string(k), v} end)

    attrs =
      for area <- @areas,
          level = level(Map.get(levels, to_string(area))),
          level in levels(area),
          into: %{} do
        {area, level}
      end

    struct!(__MODULE__, attrs)
  end

  defp level(level) when level in @levels, do: level

  defp level(level) when is_binary(level),
    do: Enum.find(@levels, :none, &(Atom.to_string(&1) == level))

  defp level(_other), do: :none

  @doc "The level held in `area`."
  @spec level(t() | map() | nil, area()) :: level()
  def level(nil, _area), do: :none
  def level(areas, area), do: Map.get(areas, area) || :none

  @doc """
  Whether `areas` holds `need`: write includes read, and *none* holds nothing.
  """
  @spec allows?(t() | nil, need()) :: boolean()
  def allows?(areas, {area, needed}) do
    case {level(areas, area), needed} do
      {:write, _} -> true
      {:read, :read} -> true
      _other -> false
    end
  end

  @doc "Whether no area is held."
  @spec empty?(t() | nil) :: boolean()
  def empty?(areas), do: Enum.all?(@areas, &(level(areas, &1) == :none))

  @doc "Each area held, as `{area, level}`, in the form's order."
  @spec held(t() | nil) :: [{area(), :read | :write}]
  def held(areas), do: for(a <- @areas, (l = level(areas, a)) != :none, do: {a, l})

  @doc """
  The areas grouped by level, in words: `write: tickets, pages · read: documents`, or `none`.
  """
  @spec summary(t() | nil) :: String.t()
  def summary(areas) do
    held = held(areas)

    groups =
      for level <- [:write, :read], names = for({a, ^level} <- held, do: label(a)), names != [] do
        "#{level}: #{Enum.join(names, ", ")}"
      end

    if groups == [], do: "none", else: Enum.join(groups, " · ")
  end

  @doc "A need in words: `tickets: write`, `build copies: read`."
  @spec words(need()) :: String.t()
  def words({area, level}), do: "#{label(area)}: #{level}"

  @doc """
  The areas a project token's old API access becomes (`docs/design/tokens.md` § Existing tokens,
  converted): *read* is read on the six areas that offer it, *write* is write on all seven.
  """
  @spec from_api_access(:none | :read | :write) :: t()
  def from_api_access(:none), do: none()
  def from_api_access(:read), do: all(:read)
  def from_api_access(:write), do: all(:write)
end
