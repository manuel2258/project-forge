defmodule ForgeCore.Workflow.Start do
  @moduledoc """
  How a return to a state starts: the value a state's `on_return`, `defaults`' `on_return` or a
  transition's `start` takes (`docs/design/workflow-grammar-v1.md` § How a return starts).

  `:auto` is the default and keeps today's conditions for carrying a session on at all, then
  compacts a large one instead of re-reading it; `:resume` carries the previous attempt's session
  on; `:compact` carries it on after compacting it; `:fresh` starts a new session; and
  `{:resume_below, tokens, otherwise}` resumes below a context size and takes `otherwise` — `:fresh`
  or `:compact` — at or above it, or when no size was recorded.
  """

  @type otherwise :: :fresh | :compact
  @type t :: :auto | :resume | :fresh | :compact | {:resume_below, pos_integer(), otherwise()}

  @typedoc "What chose it: where in the workflow the value was read, or `:auto` when none named one."
  @type source :: :transition | :state | :defaults | :auto

  # A literal table, never `String.to_existing_atom/1`: an atom that nothing loaded before the
  # parser names does not exist yet, and a `mix` run (unlike a release) loads modules lazily.
  @atoms %{auto: :auto, resume: :resume, compact: :compact, fresh: :fresh}
  @by_word Map.new(@atoms, fn {word, atom} -> {Atom.to_string(word), atom} end)

  @doc "The four words a person may pick when an act starts an attempt."
  @spec words() :: [String.t()]
  def words, do: ~w(auto resume compact fresh)

  @doc "The value a word names, or `:error` for anything that is not one of the four."
  @spec word(term()) :: {:ok, :auto | :resume | :compact | :fresh} | :error
  def word(word) when is_binary(word), do: Map.fetch(@by_word, word)
  def word(_other), do: :error

  @doc "The value in words, as the Workflow view and the notes say it."
  @spec describe(t()) :: String.t()
  def describe(:auto), do: "auto"
  def describe(:resume), do: "resumes on return"
  def describe(:fresh), do: "fresh on return"
  def describe(:compact), do: "compacts on return"

  def describe({:resume_below, tokens, otherwise}) do
    other = if otherwise == :fresh, do: "starts fresh", else: "compacts"
    "by size: below #{ForgeCore.Usage.format(tokens)} resumes, else #{other}"
  end
end
