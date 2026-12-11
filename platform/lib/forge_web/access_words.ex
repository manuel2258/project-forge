defmodule ForgeWeb.AccessWords do
  @moduledoc """
  Every word the access screens say (`docs/design/ui.md` § Access): the queue's sentence, *what it
  asks for*, *what it holds now*, how a grant was decided and what a refusal says. One module, so
  the queue item, the grant sheet, the job page's Access section, the chat's details and Talk cannot
  come to say different things — and built on `ForgeWeb.TokenWords`, so that a grant and a token read
  alike.

  Pure: nothing here reads the database. **Every value a job or a person typed — a reason, a
  project's name, a ticket's, a comment — is returned as text and drawn through a template, never
  as markup.** Names a job wrote are given as it wrote them (`docs/design/tokens.md` § A job's
  access): they were never resolved for the job and are shown as written.
  """

  alias Forge.Grants.{Grant, Request}
  alias Forge.Tokens.Areas
  alias ForgeWeb.TokenWords

  @doc "The words the queue's item says, aloud: *The job asks to reach sundive and write documents.*"
  @spec sentence(Request.t()) :: String.t()
  def sentence(%Request{} = request) do
    case asks(request) do
      [] -> "The job asks for more access."
      parts -> "The job asks to " <> join(parts) <> "."
    end
  end

  @doc "The same, for a conversation: *This chat asks to reach sundive.*"
  @spec chat_sentence(Request.t()) :: String.t()
  def chat_sentence(%Request{} = request) do
    case asks(request) do
      [] -> "This chat asks for more access."
      parts -> "This chat asks to " <> join(parts) <> "."
    end
  end

  defp asks(%Request{} = request) do
    reach =
      case reach_names(request) do
        nil -> []
        names -> ["reach " <> names]
      end

    write = for {area, :write} <- Areas.held(asked_areas(request)), do: Areas.label(area)

    reach ++
      if(write == [], do: [], else: ["write " <> Enum.join(write, ", ")]) ++ git_asks(request)
  end

  defp git_asks(%Request{git_access: :none}), do: []

  defp git_asks(%Request{} = request),
    do: [git_words(request)]

  defp git_words(%Request{git_access: :reader}), do: "read every branch"

  defp git_words(%Request{git_access: :branch, git_ticket: ticket}) when is_binary(ticket),
    do: "write #{ticket_words(ticket)}'s branch"

  defp git_words(%Request{git_access: :branch}), do: "write one ticket's branch"
  defp git_words(%Request{git_access: :developer}), do: "push any open ticket's branch"
  defp git_words(%Request{git_access: :admin}), do: "push any open ticket's branch and main"

  defp reach_names(%Request{reach: :project}), do: nil
  defp reach_names(%Request{reach: :every_project}), do: "every project"
  defp reach_names(%Request{reach: :projects, projects: names}), do: Enum.join(names, ", ")

  defp reach_names(%Request{reach: :tickets, tickets: tickets}),
    do: Enum.map_join(tickets, ", ", &ticket_words/1)

  @doc """
  A ticket as the job named it (`sundive#12`), said as the product says a ticket of a project
  (`#12 in sundive`); a name in any other shape is drawn as written.
  """
  @spec ticket_words(String.t()) :: String.t()
  def ticket_words(name) do
    case Regex.run(~r/\A(.+)#(\d+)\z/, name) do
      [_all, project, number] -> "##{number} in #{project}"
      nil -> name
    end
  end

  defp join([one]), do: one
  defp join(parts), do: Enum.join(Enum.drop(parts, -1), ", ") <> " and " <> List.last(parts)

  defp asked_areas(%Request{} = request), do: Forge.Grants.asked_areas(request)

  @doc """
  *What it asks for*, in the token list's words: `%{reach, write, read, git}`, each a string or nil
  where the request said nothing of it. A reach the request left out is its own project's.
  """
  @spec asked(Request.t()) :: %{
          reach: String.t(),
          may: String.t(),
          git: String.t() | nil
        }
  def asked(%Request{} = request) do
    areas = asked_areas(request)

    %{
      reach: reach_names(request) || "its own project",
      may: TokenWords.capability(%{areas: areas, git_access: :none}, %{}),
      git: if(request.git_access == :none, do: nil, else: git_words(request))
    }
  end

  @doc """
  *What it asks for* as one line, the token list's words: *Reaches game, sundive · Write:
  documents · Read: tickets · Git: read every branch*.
  """
  @spec asked_line(Request.t()) :: String.t()
  def asked_line(%Request{} = request) do
    %{reach: reach, may: may, git: git} = asked(request)

    Enum.join(
      ["Reaches " <> reach, may] ++ if(git, do: ["Git: " <> git], else: []),
      " · "
    )
  end

  @doc """
  *What it holds now*: *Today it reads game only. Granting replaces nothing: it holds no grant yet.*
  or *It holds Bo's grant: Reaches … · …*. `project` is the job's own project's name.
  """
  @spec holds(String.t(), Grant.t() | nil) :: String.t()
  def holds(project, nil),
    do: "Today it reads #{project} only. Granting replaces nothing: it holds no grant yet."

  def holds(project, %Grant{} = grant),
    do: "It holds #{granter(grant)}'s grant: #{grant_line(project, grant)}."

  @doc "What a grant gives, in the one line: *Reaches game · Write: documents · Git: …*."
  @spec grant_line(String.t(), Grant.t()) :: String.t()
  def grant_line(project, %Grant{} = grant) do
    Enum.join(
      [
        "Reaches " <> Forge.Grants.Words.reach(project, grant),
        TokenWords.capability(%{areas: grant.areas, git_access: :none}, %{})
      ] ++ git_line(grant),
      " · "
    )
  end

  defp git_line(%Grant{git_access: :none}), do: []
  defp git_line(%Grant{} = grant), do: ["Git: " <> grant_git(grant)]

  defp grant_git(%Grant{git_access: :branch, git_ticket: %{number: number}}),
    do: "write ##{number}'s branch"

  defp grant_git(%Grant{git_access: :admin}), do: "push any open ticket's branch and main"

  defp grant_git(%Grant{} = grant),
    do: TokenWords.git(%{git_access: grant.git_access}, %{})

  @doc """
  What a job holds now as three facts, `%{reach, may, git}`: a grant's, or what every job holds
  before one. `project` is the job's own project's name.
  """
  @spec facts(String.t(), Grant.t() | nil) :: %{
          reach: String.t(),
          may: String.t(),
          git: String.t()
        }
  def facts(project, grant) do
    %{"reach" => reach, "may" => may, "git" => git} = Forge.Grants.Words.access(project, grant)
    %{reach: reach, may: may, git: git}
  end

  @doc "What every job holds before a grant: *game, its own project · Read: everything · …*."
  @spec default_line(String.t()) :: String.t()
  def default_line(project) do
    Enum.join(
      [
        "Reaches #{project}, its own project",
        TokenWords.capability(%{areas: Areas.all(:read), git_access: :none}, %{}),
        "Git: its own branch"
      ],
      " · "
    )
  end

  @doc "How a grant was decided: *as it asked*, *changed from what it asked* or *unasked*."
  @spec how(Grant.t() | atom()) :: String.t()
  def how(%Grant{how: how}), do: how(how)
  def how(:as_asked), do: "as it asked"
  def how(:changed), do: "changed from what it asked"
  def how(:unasked), do: "unasked"

  @doc "Who granted, by the address (the person's name is not recorded here)."
  @spec granter(Grant.t()) :: String.t()
  def granter(%Grant{granter: %{email: email}}), do: email

  @doc """
  The sentence a job's decision is drawn in: *Granted by ana@x as it asked.* or *Refused by ana@x:
  <comment>*.
  """
  @spec decided(Request.t(), String.t()) :: String.t()
  def decided(%Request{status: :refused, comment: comment}, by) when is_binary(comment),
    do: "Refused by #{by}: #{comment}"

  def decided(%Request{status: :refused}, by), do: "Refused by #{by}."
  def decided(%Request{status: :granted}, by), do: "Granted by #{by}."
  def decided(%Request{status: :replaced}, by), do: "Replaced by #{by}."
  def decided(%Request{status: :open}, _by), do: "Not decided yet."

  @doc "The line saying what the job does through a grant is recorded as the granter, via the job."
  @spec recorded(Grant.t(), String.t()) :: String.t()
  def recorded(%Grant{} = grant, words),
    do:
      "What it does through this is recorded as #{granter(grant)} via #{words}, and it ends " <>
        "with the job. If #{granter(grant)} leaves the job's own project, the job loses its " <>
        "reads there too, until someone changes the grant or withdraws it."

  @doc "The row's name for a level in the grant sheet."
  @spec level_label(atom()) :: String.t()
  def level_label(:none), do: "none"
  def level_label(:read), do: "read"
  def level_label(:write), do: "write"

  @doc "The five git rows of the sheet as `{value, label}`, nothing that writes first."
  @spec git_rows(String.t() | nil) :: [{String.t(), String.t()}]
  def git_rows(default_branch) do
    branch = default_branch || "main"

    [
      {"none", "Nothing beyond its own branch"},
      {"reader", "Read every branch"},
      {"branch", "Write one ticket's branch"},
      {"developer", "Push any open ticket's branch"},
      {"admin", "Also push #{branch}"}
    ]
  end

  @doc """
  The warning on the *also push main* row: it can merge to the default branch, and it applies only
  where the decider is a project admin.
  """
  @spec admin_warning(String.t() | nil) :: String.t()
  def admin_warning(default_branch) do
    branch = default_branch || "the default branch"

    "This lets the job move #{branch}: what it pushes there is merged, with no review. It applies " <>
      "only to a project where you are an administrator; in any other the job pushes any open " <>
      "ticket's branch."
  end

  @doc "The word for a request a person decided elsewhere while it is drawn."
  @spec gone() :: String.t()
  def gone, do: "This request was decided already: nothing was sent."
end
