defmodule ForgeCore.Proposal do
  @moduledoc """
  A ticket proposal as an agent writes it: an H1 title and a body, and — optionally — the ticket
  type, the priority and the tickets it depends on that it suggests.

  See `docs/design/ticket-proposals.md`. The title and body are deliberately the same shape as the
  `ticket` document `Forge.Tickets.admit/3` writes — `"# title\\n\\nbody"` — because accepting
  a proposal *is* admitting it, and a shape that has to be converted is a shape that can be
  converted wrongly.

  **The only front matter is `type:`, `priority:` and `depends:`, and there is no question
  extraction; both limits are load-bearing.** A proposal is not in `produces`, so it carries no outcome. And a proposal is
  stored where a job's whole result is recorded, so anything that can refuse to parse can refuse
  the result with it: `Document.parse/1` rejects a malformed `question` block, and a proposal is
  not worth a job's outcome. So this parser is not `ForgeCore.Document.parse/2` with different
  options, and its front matter is not YAML: it reads one line of each of three keys, a title and
  a body, and cannot fail on anything between them. The type is a suggestion a person confirms at
  accept (`docs/design/ticket-types.md` § Proposals), and so are the priority and the dependencies
  (`docs/design/ticket-proposals.md` § Shape): **a priority or dependency that is not valid is
  ignored, and the proposal stays readable**, because a suggestion is not worth refusing the
  proposal that carries it. A type that is not a name still is refused, as it always was.

  Parsing is pure and never raises. Every problem comes back as a `ForgeCore.Error`, because a
  proposal the platform cannot read is kept and shown rather than dropped.
  """

  alias ForgeCore.{Error, Workflow}

  @enforce_keys [:title, :body, :raw]
  defstruct [:title, :body, :raw, ticket_type: nil, priority: nil, depends: []]

  @priorities ~w(high normal low)a

  # A ticket's number is a Postgres `integer`: a number past it names no ticket and would raise where
  # it is looked up, so a suggestion carrying one is dropped here like any other that is not a number.
  @max_ticket_number 2_147_483_647

  @typedoc """
  `raw` is the text as the agent wrote it, before `to_document/1` normalises the spacing.

  Nothing reads it back: what is stored is `to_document/1`, so that a proposal round-trips to
  the same two fields it will be admitted with. It is kept because it is what makes this a
  faithful record of the file rather than a summary of it, and because an unreadable proposal —
  which has no `Proposal` struct at all — is kept the same way, as the bytes that were written.
  """
  @type t :: %__MODULE__{
          title: String.t(),
          body: String.t(),
          raw: String.t(),
          ticket_type: String.t() | nil,
          priority: priority() | nil,
          depends: [pos_integer()]
        }

  @type priority :: :high | :normal | :low

  # CommonMark ATX: up to three spaces of indentation, one `#`, then whitespace and the text.
  # A closing sequence of `#`s is allowed and stripped, as CommonMark says.
  @h1 ~r/^ {0,3}#[ \t]+(.*?)[ \t]*#*[ \t]*$/

  @doc "The largest number a ticket can have (a Postgres `integer`); a dependency past it is no dependency."
  @spec max_ticket_number() :: pos_integer()
  def max_ticket_number, do: @max_ticket_number

  @doc """
  Parses `text` into a title, a body and the type it suggests.

  The first non-blank line must be an ATX H1, or `---` opening front matter that holds at most one
  line each of `type:`, `priority:` and `depends:` — nothing else — and is closed by `---`; the H1
  then comes after it. Everything after the H1 is the
  body. Title and body must be non-empty once trimmed.
  """
  @spec parse(String.t()) :: {:ok, t()} | {:error, [Error.t()]}
  def parse(text) when is_binary(text) do
    raw = String.replace_prefix(text, "\uFEFF", "")

    with {:ok, fields, rest} <- front_matter(raw),
         {:ok, title, body} <- split(rest) do
      build(raw, title, body, fields)
    else
      {:error, error} -> {:error, [error]}
    end
  end

  @doc "As `parse/1`, raising on anything it cannot read. For tests and fixtures."
  @spec parse!(String.t()) :: t()
  def parse!(text) do
    case parse(text) do
      {:ok, proposal} -> proposal
      {:error, errors} -> raise ArgumentError, "invalid proposal:\n" <> Error.format(errors)
    end
  end

  # `---`, up to three `key: value` lines, `---`: each line read with a pattern rather than as
  # YAML, because anything that can fail to parse here can fail the result the proposal rides in.
  @no_fields %{ticket_type: nil, priority: nil, depends: []}
  @field_line ~r/^([A-Za-z_]+):[ \t]*(.*?)[ \t]*$/

  defp front_matter(text) do
    lines = String.split(text, ["\r\n", "\n"])

    case Enum.split_while(lines, &blank?/1) do
      {_leading, [opening | rest]} ->
        if String.trim(opening) == "---", do: fields(rest), else: {:ok, @no_fields, text}

      {_leading, []} ->
        {:ok, @no_fields, text}
    end
  end

  defp fields(lines) do
    case Enum.split_while(lines, &(String.trim(&1) != "---")) do
      {_fields, []} ->
        {:error, Error.new("front_matter", "is not closed: a second --- line is missing")}

      {fields, [_closing | rest]} ->
        with {:ok, values} <- field_values(Enum.reject(fields, &blank?/1)),
             {:ok, ticket_type} <- type(Map.get(values, "type")),
             do:
               {:ok,
                %{
                  ticket_type: ticket_type,
                  priority: priority(Map.get(values, "priority")),
                  depends: depends(Map.get(values, "depends"))
                }, Enum.join(rest, "\n")}
    end
  end

  # Each key at most once, and no other: a line that is not one of the three, or a second one of the
  # same, makes the front matter unreadable, as a second type always did.
  defp field_values(lines) do
    Enum.reduce_while(lines, {:ok, %{}}, fn line, {:ok, acc} ->
      case field(line, acc) do
        {:ok, key, value} -> {:cont, {:ok, Map.put(acc, key, value)}}
        :error -> {:halt, {:error, only_fields()}}
      end
    end)
  end

  defp field(line, seen) do
    case Regex.run(@field_line, String.trim(line)) do
      [_line, key, value] when key in ~w(type priority depends) ->
        if Map.has_key?(seen, key), do: :error, else: {:ok, key, value}

      _other ->
        :error
    end
  end

  defp type(nil), do: {:ok, nil}

  defp type(value) do
    name = unquote_value(value)

    if Workflow.valid_name?(name),
      do: {:ok, name},
      else: {:error, Error.new("type", "must be a ticket type's name, like bug")}
  end

  defp priority(nil), do: nil

  defp priority(value) do
    name = value |> unquote_value() |> String.downcase()
    Enum.find(@priorities, &(Atom.to_string(&1) == name))
  end

  # `[44, 45]`, `44` or `#44`, each item read on its own: an item that is not a positive whole
  # number a ticket can have is dropped and the others stay.
  defp depends(nil), do: []

  defp depends(value) do
    value
    |> String.trim()
    |> String.trim_leading("[")
    |> String.trim_trailing("]")
    |> String.split(",", trim: true)
    |> Enum.map(&(&1 |> unquote_value() |> String.trim_leading("#")))
    |> Enum.flat_map(fn item ->
      case Integer.parse(item) do
        {number, ""} when number > 0 and number <= @max_ticket_number -> [number]
        _ -> []
      end
    end)
    |> Enum.uniq()
  end

  defp unquote_value(value),
    do: value |> String.trim() |> String.trim("\"") |> String.trim("'") |> String.trim()

  defp only_fields,
    do:
      Error.new(
        "front_matter",
        "may hold only type:, priority: and depends:, each once"
      )

  defp split(text) do
    lines = String.split(text, ["\r\n", "\n"])

    case Enum.split_while(lines, &blank?/1) do
      {_leading, []} ->
        {:error, Error.new("", "a proposal is empty")}

      {_leading, [heading | rest]} ->
        case Regex.run(@h1, heading) do
          [_whole, title] -> {:ok, title, Enum.join(rest, "\n")}
          nil -> {:error, Error.new("title", "must begin with a level-one heading (# Title)")}
        end
    end
  end

  defp build(raw, title, body, fields) do
    title = String.trim(title)
    body = String.trim(body)

    case Enum.reject(
           [
             title == "" && Error.new("title", "must not be empty"),
             body == "" && Error.new("body", "must say what the work is")
           ],
           &(&1 == false)
         ) do
      [] ->
        {:ok,
         %__MODULE__{
           title: title,
           body: body,
           raw: raw,
           ticket_type: fields.ticket_type,
           priority: fields.priority,
           depends: fields.depends
         }}

      errors ->
        {:error, errors}
    end
  end

  defp blank?(line), do: String.trim(line) == ""

  @doc """
  The stored form of a proposal: what it suggests as front matter — the type, the priority and the
  dependencies, each when it has one — then exactly what `admit/3` stores as the `ticket` artifact.

  Round-tripping through `parse/1` gives the same title, body and suggestions back, which is what
  makes accepting a proposal a matter of handing over fields rather than re-deriving them. They are
  kept in the text because the text is all that is stored; none of them reaches the ticket's body.
  """
  @spec to_document(t()) :: String.t()
  def to_document(%__MODULE__{title: title, body: body} = proposal) do
    lines =
      [
        proposal.ticket_type && "type: #{proposal.ticket_type}",
        proposal.priority && "priority: #{proposal.priority}",
        proposal.depends != [] && "depends: [#{Enum.join(proposal.depends, ", ")}]"
      ]
      |> Enum.filter(& &1)

    front = if lines == [], do: "", else: "---\n" <> Enum.join(lines, "\n") <> "\n---\n"
    front <> "# #{title}\n\n#{body}"
  end

  @doc """
  The body's first paragraph: what an item in the queue shows in full at reading size, and what a
  proposal is asked to say (`docs/design/ticket-proposals.md` § Shape). Nothing checks that it is
  short; a body that is one long paragraph is all lead.
  """
  @spec lead(t()) :: String.t()
  def lead(%__MODULE__{body: body}) do
    body |> String.split(~r/\R[ \t]*\R/, parts: 2) |> hd() |> String.trim()
  end
end
