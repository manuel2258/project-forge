defmodule ForgeWeb.WholeFile.Rows do
  @moduledoc """
  The rows of the whole-file view, as arithmetic on the hunks of `git diff -U0` and nothing else
  (`docs/design/ui.md` § Changes). Pure: it reads no repository, so it can be exact and tested.

  A file has two sides to read it on:

  - **File** is the file as the change leaves it: one row per line of the new file, the lines the
    change added tinted. A row's index is its line number minus one.
  - **Diff** is the same file with the lines the change removed put back in place between the rest:
    each hunk's removed lines come **before** the lines it added (as `git diff` prints them) and
    sit at the line the hunk's new side starts at — after the line before it for a hunk that adds
    nothing. A row's index is its place in that sequence, so switching from File to Diff only shows
    the removed rows between the rows that were there, and `index_for_new_line/3` says where a
    line of the file is on either side.

  A hunk is `{old_start, old_count, new_start, new_count}` as git prints it: a count of 0 names the
  line *before* the place, so an insertion's `old_start` and a deletion's `new_start` are the line
  above the change.

  `slice/4` says which rows a window holds and which lines of the two blobs they need; the caller reads
  those (`Forge.Git.blob_lines/5`) and `assemble/3` puts the text in. The window never has to know how
  long the file is: a row past its end is dropped when the lines come back short.
  """

  @typedoc "The model of a file's change that the functions below take: build it with `new/1`."
  @type t :: %{adds: tuple(), dels: tuple(), removed: non_neg_integer()}

  @typedoc "A row before its text is read: the new line it is, or the old line it puts back."
  @type row :: {:new, pos_integer(), boolean()} | {:old, pos_integer()}

  @doc "The model of `hunks`."
  @spec new([Forge.Git.Backend.hunk()]) :: t()
  def new(hunks) do
    adds = for {_os, _oc, ns, nc} <- hunks, nc > 0, do: {ns, nc}

    # `{anchor, old_start, count, removed_before}`: the new line the block is put back before, the
    # first old line it holds, how many rows it has, and how many removed rows are above it.
    {dels, removed} =
      hunks
      |> Enum.filter(fn {_os, oc, _ns, _nc} -> oc > 0 end)
      |> Enum.map_reduce(0, fn {os, oc, ns, nc}, before ->
        anchor = if nc == 0, do: ns + 1, else: ns
        {{anchor, os, oc, before}, before + oc}
      end)

    %{adds: List.to_tuple(adds), dels: List.to_tuple(dels), removed: removed}
  end

  @doc "Whether the change removes any line."
  @spec removes?(t()) :: boolean()
  def removes?(%{removed: removed}), do: removed > 0

  @doc "Whether new line `number` is one the change added."
  @spec added?(t(), pos_integer()) :: boolean()
  def added?(%{adds: adds}, number) do
    case last_at_or_before(adds, number, 0) do
      nil ->
        false

      index ->
        {start, count} = elem(adds, index)
        number < start + count
    end
  end

  # The index of the last element whose start is at or before `number`, or nil.
  defp last_at_or_before(tuple, number, position) do
    find(tuple, 0, tuple_size(tuple) - 1, nil, fn index ->
      elem(elem(tuple, index), position) <= number
    end)
  end

  # Binary search for the last index of a sorted tuple where `fun` holds.
  defp find(_tuple, low, high, found, _fun) when low > high, do: found

  defp find(tuple, low, high, found, fun) do
    middle = div(low + high, 2)

    if fun.(middle),
      do: find(tuple, middle + 1, high, middle, fun),
      else: find(tuple, low, middle - 1, found, fun)
  end

  @doc """
  The row index of new line `number` on `side` (`:file` or `:diff`): on File the line less one, on
  Diff that and every removed row put back above it.
  """
  @spec index_for_new_line(t(), :file | :diff, pos_integer()) :: non_neg_integer()
  def index_for_new_line(_model, :file, number), do: number - 1

  def index_for_new_line(%{dels: dels}, :diff, number) do
    case last_at_or_before(dels, number, 0) do
      nil ->
        number - 1

      index ->
        {_anchor, _os, oc, before} = elem(dels, index)
        number - 1 + before + oc
    end
  end

  @doc """
  The index of the first row the change touches on `side`: the first removed row or the first added
  line, whichever comes first, which is where a Files row opens the view.
  """
  @spec first_change(t(), :file | :diff) :: non_neg_integer()
  def first_change(%{adds: adds, dels: dels} = model, side) do
    candidates =
      [
        if(tuple_size(adds) > 0, do: index_for_new_line(model, side, elem(elem(adds, 0), 0))),
        if(side == :diff and tuple_size(dels) > 0,
          do: elem(elem(dels, 0), 0) - 1 + elem(elem(dels, 0), 3)
        )
      ]
      |> Enum.reject(&is_nil/1)

    if candidates == [], do: 0, else: Enum.min(candidates)
  end

  @doc """
  The rows of the window `from..from + count - 1` (0-based row indices) on `side`: a list of
  `{:new, number, added?}` and, on Diff, `{:old, number}` for each removed line put back, in order.
  A new line past the end of the file is included and dropped by `assemble/3` when it is not there.
  """
  @spec slice(t(), :file | :diff, non_neg_integer(), pos_integer()) :: [row()]
  def slice(model, :file, from, count) do
    for index <- from..(from + count - 1), do: new_row(model, index + 1)
  end

  def slice(%{dels: dels} = model, :diff, from, count) do
    walk(model, dels, first_block(dels, from), from, from + count - 1, [])
  end

  # The first block that has a row at or after `index`.
  defp first_block(dels, index) do
    case find(dels, 0, tuple_size(dels) - 1, nil, fn k -> block_end(dels, k) <= index end) do
      nil -> 0
      last_before -> last_before + 1
    end
  end

  defp block_start({anchor, _os, _oc, before}), do: anchor - 1 + before
  defp block_end(dels, k), do: block_start(elem(dels, k)) + elem(elem(dels, k), 2)

  defp walk(_model, _dels, _k, index, last, acc) when index > last, do: Enum.reverse(acc)

  defp walk(model, dels, k, index, last, acc) do
    if k < tuple_size(dels) do
      block = {_anchor, os, oc, before} = elem(dels, k)
      start = block_start(block)

      cond do
        index >= start + oc ->
          walk(model, dels, k + 1, index, last, acc)

        index >= start ->
          walk(model, dels, k, index + 1, last, [{:old, os + index - start} | acc])

        true ->
          walk(model, dels, k, index + 1, last, [new_row(model, index - before + 1) | acc])
      end
    else
      walk(model, dels, k, index + 1, last, [new_row(model, index - model.removed + 1) | acc])
    end
  end

  defp new_row(model, number), do: {:new, number, added?(model, number)}

  @doc """
  The lines of the two blobs a window of `rows` needs, as `{new, old}`, each `{first, count}` or nil.
  """
  @spec ranges([row()]) ::
          {{pos_integer(), pos_integer()} | nil, {pos_integer(), pos_integer()} | nil}
  def ranges(rows) do
    news = for {:new, number, _added} <- rows, do: number
    olds = for {:old, number} <- rows, do: number
    {range(news), range(olds)}
  end

  defp range([]), do: nil
  defp range(numbers), do: {Enum.min(numbers), Enum.max(numbers) - Enum.min(numbers) + 1}

  @doc """
  The window's rows with their text: `{:ctx | :add, number, text}` for a line of the new file and
  `{:del, number, text}` for a removed one, from `new` and `old` — the lines `Forge.Git.blob_lines/5`
  gave for the ranges `ranges/1` named, as `{first_number, [text]}`. A row whose line is not there is
  dropped, which is how a window that ran past the end of the file comes out short.
  """
  @spec assemble(
          [row()],
          {pos_integer(), [String.t()]} | nil,
          {pos_integer(), [String.t()]} | nil
        ) ::
          [{:ctx | :add | :del, pos_integer(), String.t()}]
  def assemble(rows, new, old) do
    Enum.flat_map(rows, fn
      {:new, number, added?} ->
        case line(new, number) do
          nil -> []
          text -> [{if(added?, do: :add, else: :ctx), number, text}]
        end

      {:old, number} ->
        case line(old, number) do
          nil -> []
          text -> [{:del, number, text}]
        end
    end)
  end

  defp line(nil, _number), do: nil

  defp line({first, lines}, number) when number >= first, do: Enum.at(lines, number - first)
  defp line(_range, _number), do: nil

  @doc """
  Whether a removed row at or after `index` exists on Diff: what keeps *more* true for a window that
  ends inside the removed lines after the last line of the file.
  """
  @spec removed_beyond?(t(), non_neg_integer()) :: boolean()
  def removed_beyond?(%{dels: dels}, index) do
    size = tuple_size(dels)
    size > 0 and block_end(dels, size - 1) > index
  end
end
