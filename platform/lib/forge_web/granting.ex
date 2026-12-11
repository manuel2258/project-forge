defmodule ForgeWeb.Granting do
  @moduledoc """
  The page's side of granting access (`docs/design/ui.md` § Access), shared by `ForgeWeb.QueueLive`,
  `ForgeWeb.JobLive` and `ForgeWeb.ChatLive`, as `ForgeWeb.Snoozing` is shared by two pages: the
  open sheet, the word typed for a refusal, and what a press asks of `Forge.Operator`.

  The sheet is `socket.assigns.grant_sheet`: nil while folded, else the job it is for, the request
  it decides (if one is open), the grant it would replace, the form as typed, a nonce and the words
  of the last refusal. **A press names its job and the operation resolves it against the viewer**
  (`Forge.Grants.visible_job/3`, then `Forge.Operator`, which asks for their standing as it is now;
  only a withdrawal also resolves the job for the granter who has left its project):
  nothing here decides that a job exists, is the viewer's, or may be granted what is asked.

  A reconnect replays the open form's `phx-change` into a page that mounted with the sheet folded
  (`docs/design/ui.md` § A reconnect is not a reload): `handle/3` then opens it again for the job
  the form names, with what was typed. **A second Grant of the same sheet grants once**: the sheet's
  nonce is spent by the first, and a press carrying a spent one does nothing.
  """

  import Phoenix.Component, only: [assign: 3]

  alias Forge.{Grants, Operator, Projects}
  alias ForgeWeb.{GrantParams, TokenRows}

  @type outcome :: :state | :decided

  @doc "The page's initial assigns: no sheet, no words typed, no refusal."
  @spec init(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def init(socket) do
    socket
    |> assign(:grant_sheet, nil)
    |> assign(:access_words, %{})
    |> assign(:access_error, nil)
  end

  @doc """
  What a page says of a job's access (`docs/design/ui.md` § Access): the grant it holds, a request
  waiting, whether the viewer is an admin of its project (who may withdraw any grant) and the
  words it is named in. Nil for a job that is not live: a command has no MCP and a finished job's
  grant ended with it.
  """
  @spec view(Forge.Jobs.Job.t(), Forge.Projects.Project.t(), Forge.Accounts.User.t()) ::
          map() | nil
  def view(job, project, user) do
    if Grants.live?(job) do
      %{
        request: Grants.open_request(job),
        grant: Grants.in_force(job),
        admin: Projects.role(project, user) == :admin,
        words: Grants.words(job)
      }
    end
  end

  @doc """
  Handles one event of the sheet or of a request's decision, returning the socket and whether it
  **decided** something (a grant made, a request refused, a grant withdrawn), which the queue moves
  its pass on for.
  """
  @spec handle(String.t(), map(), Phoenix.LiveView.Socket.t()) ::
          {outcome(), Phoenix.LiveView.Socket.t()}
  def handle("grant:open", %{"job" => job_id} = params, socket) do
    user = socket.assigns.current_scope.user

    case Grants.visible_job(job_id, user) do
      nil -> {:state, assign(socket, :access_error, GrantParams.message(:forbidden))}
      job -> {:state, open_from(socket, job, params["from"])}
    end
  end

  def handle("grant:close", _params, socket),
    do: {:state, socket |> assign(:grant_sheet, nil) |> assign(:access_error, nil)}

  # The form's own `phx-change`: it keeps what was typed, and **opens the sheet again after a
  # reconnect**, for the job and request its hidden fields name.
  def handle("grant:change", %{"grant" => %{"job" => job_id} = params}, socket)
      when is_binary(job_id) do
    case socket.assigns.grant_sheet do
      %{job: %{id: ^job_id}} = sheet ->
        {:state, assign(socket, :grant_sheet, retyped(sheet, params))}

      _folded_or_other ->
        user = socket.assigns.current_scope.user

        case Grants.visible_job(job_id, user) do
          nil ->
            {:state, socket}

          job ->
            restore(socket, job, user, params)
        end
    end
  end

  def handle("grant:submit", %{"grant" => %{"nonce" => nonce} = params}, socket) do
    case socket.assigns.grant_sheet do
      # A spent or forged nonce, or no sheet at all: a second Grant of the same sheet, which
      # grants once.
      %{nonce: ^nonce} = sheet -> submit(sheet, params, socket)
      _spent -> {:state, socket}
    end
  end

  def handle("access:word", %{"request" => request_id, "comment" => comment}, socket)
      when is_binary(request_id) and is_binary(comment) do
    {:state,
     assign(
       socket,
       :access_words,
       Map.put(socket.assigns.access_words, request_id, String.slice(comment, 0, 4_000))
     )}
  end

  def handle("access:refuse", %{"job" => job_id, "request" => request_id} = params, socket) do
    user = socket.assigns.current_scope.user

    with %{} = job <- Grants.visible_job(job_id, user),
         {:ok, _request} <-
           Operator.refuse_access(job, user, request_id, params["comment"]) do
      {:decided,
       socket
       |> assign(:access_words, Map.delete(socket.assigns.access_words, request_id))
       |> assign(:access_error, nil)}
    else
      nil -> {:state, assign(socket, :access_error, GrantParams.message(:forbidden))}
      {:error, reason} -> {:state, assign(socket, :access_error, error_words(reason))}
    end
  end

  def handle("access:withdraw", %{"job" => job_id}, socket) do
    user = socket.assigns.current_scope.user

    with %{} = job <- Grants.visible_job(job_id, user, withdrawing: true),
         {:ok, _grant} <- Operator.withdraw_access(job, user) do
      {:decided, assign(socket, :access_error, nil)}
    else
      nil -> {:state, assign(socket, :access_error, GrantParams.message(:forbidden))}
      {:error, reason} -> {:state, assign(socket, :access_error, error_words(reason))}
    end
  end

  def handle(_event, _params, socket), do: {:state, socket}

  # **The sheet comes back for the request its form names, or for none.** A form that named an
  # open request is restored only while that one is still open: decided meanwhile by somebody else,
  # a sheet drawn over whatever is open now would carry no request, or another one, and its Grant
  # would insert an *unasked* grant over their decision. A form that named none stays unasked, as it
  # was drawn, whatever has been asked since.
  defp restore(socket, job, user, params) do
    named = params["request"] || ""
    open = Grants.open_request(job)

    if named != "" and (open == nil or open.id != named) do
      {:state, assign(socket, :access_error, GrantParams.message(:decided))}
    else
      sheet = job |> sheet(user) |> retyped(params)
      request = if named == "", do: nil, else: open
      sheet = %{sheet | nonce: nonce_of(params, sheet), request: request}
      {:state, assign(socket, :grant_sheet, sheet)}
    end
  end

  # -- the sheet ----------------------------------------------------------------------------------

  # **A press on a request's own button opens a sheet only while the request is open.** Somebody else
  # may have decided it since the item was drawn; opened anyway, the sheet would carry no request, and
  # its Grant would insert an *unasked* grant over the one that person just made.
  defp open_from(socket, job, "request") do
    if Grants.open_request(job),
      do: open(socket, job, "request"),
      else: assign(socket, :access_error, GrantParams.message(:decided))
  end

  defp open_from(socket, job, from), do: open(socket, job, from)

  defp open(socket, job, from) do
    user = socket.assigns.current_scope.user
    assign(socket, :grant_sheet, job |> sheet(user, from) |> Map.put(:error, nil))
  end

  # Everything the sheet draws that the form does not hold: who it is for, what it decides and what
  # it replaces, what the decider may offer. Read again on each open, so it is current.
  defp sheet(job, user, from \\ nil) do
    project = Projects.get!(job.project_id)
    ctx = ctx(user)
    request = Grants.open_request(job)
    grant = Grants.in_force(job)

    form =
      cond do
        from == "request" and request != nil -> GrantParams.from_request(request, ctx)
        grant != nil -> GrantParams.from_grant(grant)
        request != nil -> GrantParams.from_request(request, ctx)
        true -> GrantParams.fresh()
      end

    %{
      job: job,
      words: Grants.words(job),
      project: project,
      request: request,
      grant: grant,
      form: form,
      ctx: ctx,
      nonce: nonce(),
      error: nil
    }
  end

  # The decider's own projects and the open tickets of them: what the sheet may offer, and what
  # `GrantParams.parse/2` holds a press to.
  defp ctx(user) do
    mine = Projects.list(user)

    tickets =
      mine
      |> TokenRows.offerable_tickets()
      |> Enum.map(&Map.put(&1, :name, "#{&1.project_name}##{&1.number}"))

    %{projects: Enum.map(mine, &%{id: &1.id, name: &1.name}), tickets: tickets}
  end

  defp retyped(sheet, params) do
    %{sheet | form: GrantParams.draw(params), error: nil}
  end

  defp nonce_of(%{"nonce" => nonce}, _sheet) when is_binary(nonce) and nonce != "", do: nonce
  defp nonce_of(_params, sheet), do: sheet.nonce

  defp nonce, do: Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)

  defp submit(sheet, params, socket) do
    user = socket.assigns.current_scope.user
    # What the sheet was drawn over is refreshed: a press is judged against the person as they are
    # now, and the offered projects and tickets may have moved since it opened.
    ctx = ctx(user)
    sheet = %{sheet | ctx: ctx, form: GrantParams.draw(params)}

    with {:ok, parsed} <- GrantParams.parse(Map.drop(params, ["nonce"]), ctx),
         %{} = job <- Grants.visible_job(sheet.job.id, user) || {:error, :forbidden},
         {:ok, _grant} <-
           Operator.grant_access(job, user, parsed, request_id: sheet.request && sheet.request.id) do
      {:decided, socket |> assign(:grant_sheet, nil) |> assign(:access_error, nil)}
    else
      {:error, reason} ->
        {:state, assign(socket, :grant_sheet, %{sheet | error: error_words(reason)})}
    end
  end

  defp error_words(reason), do: GrantParams.message(reason)
end
