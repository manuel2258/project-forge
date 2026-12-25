defmodule Forge.Operator do
  @moduledoc """
  The human operations, each existing once and reachable from the API, the pages and the
  Mix tasks. Every function takes the acting user, returns `{:ok, ticket}` or
  `{:error, reason}`, and notifies subscribers of the ticket on success.

  ## The guard lives here

  This is the single place every human action passes, so it is where membership is checked and
  the only place it needs to be — `docs/design/identity.md` § Where the guard lives. A page that
  hides a button is cosmetics; a page that forgets to is not a hole, because the operation
  refuses anyway. `{:error, :forbidden}` is what a non-member gets, for every one of these.

  That was a claim before it was true. A review found seven human writes reaching their context
  directly — a conversation answered from the queue with an id off the wire, the settings
  handlers, admission — and their only guard was a LiveView mount, which is the page again. They
  live here now. The contexts keep their unguarded functions for the engine and for the command
  line, which is past every gate there is.
  """

  require Logger

  alias Ecto.Multi
  alias Forge.Access
  alias Forge.Accounts.Scope
  alias Forge.Accounts.User
  alias Forge.Actor
  alias Forge.Artifacts
  alias Forge.Attachments
  alias Forge.Attachments.Batch
  alias Forge.Conversations
  alias Forge.Engine
  alias Forge.Events
  alias Forge.Git.Token
  alias Forge.Grants
  alias Forge.Jobs
  alias Forge.Jobs.Job
  alias Forge.Milestones
  alias Forge.Projects
  alias Forge.Projects.Project
  alias Forge.Proposals
  alias Forge.Repo
  alias Forge.Tickets
  alias Forge.Tickets.Ticket
  alias Forge.Tokens.{Areas, Guard}

  @typedoc """
  Who acts. A token — a person's or a project's — may do the operations that name an API area it
  holds (`docs/design/tokens.md`), asked of `Forge.Tokens.Guard`; the rest take a `%User{}` only,
  so a token cannot reach them by construction (`docs/design/identity.md` § Where the guard
  lives).
  """
  @type actor :: User.t() | Token.t()

  @doc """
  Answers the open question `key`. The waiting job of the ticket's current state resumes in
  the same transaction once no blocking question on the ticket remains open, whoever wrote
  the document that carries it.
  """
  @spec answer(Ticket.t(), actor(), String.t(), map(), keyword()) ::
          {:ok, Ticket.t()} | {:error, term()}
  def answer(%Ticket{} = ticket, actor, key, attrs, opts \\ []) do
    with :ok <- allow(ticket, actor, :use, {:decisions, :write}),
         %{} = question <-
           Artifacts.find_open_question(ticket.id, key) || {:error, {:no_open_question, key}},
         {:ok, _answer} <- attached_answer(ticket, question, actor, attrs, opts) do
      notify(ticket)
    end
  end

  # **Files ride on the act they came with** (`docs/design/attachments.md` § Staging, claiming and
  # the sweep). The guard of the act has already run — a person who may not act never reaches the
  # claim. `opts[:attachments]` is a `Forge.Attachments.Batch`, or absent, in which case this is
  # `act` and nothing else, so a ticket with no files is exactly what it was.
  #
  # A whole request (the API's) is checked against the limits first (`Attachments.preflight/4`) and
  # refused before anything is done. After that there are two orders, because two things must hold:
  # the files are in the pool **before the job the act makes can be assigned** (a file attached to an
  # answer must reach the run that asked), and a refusal after the act's git work cannot take back
  # what it pushed (a merge pushed, then the approval rolled back):
  #
  # - **An act that makes the ticket** (`{:new, project_id}`: admit, accept) runs with its claim in
  #   one transaction. Nothing there pushes after commit, and the ticket does not exist until the
  #   transaction does, so the first job cannot be assigned before the files are in.
  # - **An act on a ticket** runs in its own transaction, as it always did, **under the ticket's
  #   assignment lock** (`Attachments.hold/2`), and the claim follows in a transaction of its own,
  #   lenient. The scheduler skips a pending job of a ticket whose lock is held, so the job the act
  #   makes is not assigned until the claim has committed — or the act has failed. A file that cannot
  #   be had because a race filled the pool in between is *not received* and the act stands.
  #
  # `target` is `{:ticket, id}`, the pool the files go into, or `{:new, project_id}` for an act that
  # makes the ticket (its pool is the new ticket's). `where` says what the act wrote that the files
  # are anchored to: `{:events, types}` — the first event of one of these types by this actor after
  # the act began — or `{:version, fun}`, a version `fun` finds in the result.
  defp attach(opts, actor, kind, target, where, act) do
    case Keyword.get(opts, :attachments) do
      %Batch{} = batch ->
        if Batch.empty?(batch),
          do: act.(),
          else: attach_files(batch, actor, kind, target, where, act)

      _none ->
        act.()
    end
  end

  # Files are Documents *write*, whatever the act they ride on: a token holding the act's area and
  # not this one is refused before the act runs (`docs/design/tokens.md` § The areas).
  defp attach_files(batch, actor, kind, target, where, act) do
    with :ok <- allow_files(actor, target),
         do: attach_batch(batch, actor, kind, target, where, act)
  end

  defp allow_files(%Token{} = token, {:ticket, ticket_id}),
    do: allow(Tickets.get!(ticket_id), token, :use, {:documents, :write})

  # A proposal that is not there is reported by the operation, as `:not_found`.
  defp allow_files(%Token{}, {:new, nil}), do: :ok

  defp allow_files(%Token{} = token, {:new, project_id}),
    do: allow(Projects.get!(project_id), token, :use, {:documents, :write})

  defp allow_files(_user, _target), do: :ok

  defp attach_batch(batch, actor, kind, {:new, project_id} = target, where, act) do
    with :ok <- Attachments.preflight(batch, actor, project_id, nil) do
      Repo.transact(fn -> act_and_claim(batch, actor, kind, target, where, act) end)
    end
  end

  defp attach_batch(batch, actor, kind, {:ticket, ticket_id} = pool, where, act) do
    Attachments.hold(ticket_id, fn ->
      with :ok <- Attachments.preflight(batch, actor, Attachments.project_of(pool), pool),
           mark = Attachments.mark(),
           {:ok, result} <- act.() do
        claim_after(batch, actor, kind, pool, anchor(where, result, mark))
        {:ok, result}
      end
    end)
  end

  defp pool_of({:new, _project_id}, %Ticket{id: id}), do: {:ticket, id}
  defp pool_of(pool, _result), do: pool

  # An act that makes the ticket: the act and the claim in the transaction the caller opened, so a
  # claim that fails — `{:error, _}` — rolls the admission or the acceptance back with it, and the
  # ticket (so its first job) does not exist until the files are in. Matching the claim's result is
  # an equivalent mutant for the suite: a claim fails inside a nested transaction (`record_version/5`),
  # which marks the caller's transaction rolled back, so the admission goes whether or not the result
  # is matched; it is matched so that the code says what happens.
  defp act_and_claim(batch, actor, kind, target, where, act) do
    mark = Attachments.mark()

    with {:ok, result} <- act.(),
         anchor = anchor(where, result, mark),
         {:ok, _claimed} <-
           Attachments.claim(
             pool_of(target, result),
             actor,
             %{batch | whole?: false},
             kind,
             anchor
           ) do
      {:ok, result}
    end
  end

  # The act has happened; what the files do now cannot undo it. A claim that fails is said in the log
  # and the files stay staged for the sweep, so a person is never told an act failed that did not.
  defp claim_after(batch, actor, kind, pool, anchor) do
    # Equivalent mutant: dropping `whole?: false` changes nothing the suite can see, because the
    # preflight has refused every whole request this claim would refuse but for a race with another
    # writer between the two, which needs two connections.
    lenient = %{batch | whole?: false}

    case Repo.transact(fn -> Attachments.claim(pool, actor, lenient, kind, anchor) end) do
      {:ok, _claimed} ->
        :ok

      {:error, reason} ->
        Logger.error("files not attached to #{inspect(pool)}: #{inspect(reason)}")
    end
  rescue
    error -> Logger.error("files not attached to #{inspect(pool)}: #{Exception.message(error)}")
  end

  defp anchor({:events, types}, _result, mark), do: {:events_after, mark, types}
  defp anchor({:version, fun}, result, _mark), do: {:version, fun.(result)}

  defp attached_answer(ticket, question, actor, attrs, opts) do
    answered = fn ->
      Forge.Repo.transact(fn -> answer_and_resume(ticket, question, actor, attrs) end)
    end

    attach(opts, actor, :answer, {:ticket, ticket.id}, {:events, ["question.answered"]}, answered)
  end

  defp answer_and_resume(ticket, question, actor, attrs) do
    with {:ok, answer} <- Artifacts.answer(question, Actor.of(actor), attrs),
         :ok <- resume_if_unblocked(ticket) do
      {:ok, answer}
    end
  end

  @doc """
  Answers a document's questions together: `answers` maps each key to `%{choice:, text:}`, for
  questions on the artifact version `version_id`. One transaction writes them all and resumes the
  waiting job once, so the job reads every answer the person gave rather than whichever landed
  first (`docs/design/job-prompt.md` § Answering a document's questions at once).

  Refused whole, writing nothing:

  - `{:error, :stale}` — a key is not an open question on that version: the document has a newer
    version, or someone answered it meanwhile. Half of what a person sent is not what they sent.
  - `{:error, {:unanswered, keys}}` — a blocking question on the version has no answer. The page
    disables Send until each is locked; this is the operation saying so as well.
  - `{:error, :no_answers}` — nothing to send.
  - whatever `Forge.Artifacts.answer_all/2` refuses: an empty answer, a choice that is no label.
  """
  @spec answer_all(Ticket.t(), actor(), String.t(), %{String.t() => map()}, keyword()) ::
          {:ok, Ticket.t()} | {:error, term()}
  def answer_all(%Ticket{} = ticket, actor, version_id, answers, opts \\ [])
      when is_map(answers) do
    with :ok <- allow(ticket, actor, :use, {:decisions, :write}),
         {:ok, _answers} <- attached_answers(ticket, actor, version_id, answers, opts) do
      notify(ticket)
    end
  end

  defp attached_answers(ticket, actor, version_id, answers, opts) do
    answered = fn ->
      Forge.Repo.transact(fn -> answer_all_and_resume(ticket, actor, version_id, answers) end)
    end

    attach(opts, actor, :answer, {:ticket, ticket.id}, {:events, ["question.answered"]}, answered)
  end

  # Read inside the transaction that writes, so what is checked is what is answered.
  defp answer_all_and_resume(ticket, actor, version_id, answers) do
    open =
      ticket.id
      |> Artifacts.open_questions()
      |> Enum.filter(&(&1.artifact_version_id == version_id))

    by_key = Map.new(open, &{&1.key, &1})

    with :ok <- all_open(answers, by_key),
         :ok <- blocking_answered(open, answers),
         {:ok, written} <-
           answers
           |> Enum.map(fn {key, attrs} -> {by_key[key], attrs} end)
           |> Enum.sort_by(fn {question, _attrs} -> question.line end)
           |> Artifacts.answer_all(Actor.of(actor)),
         :ok <- resume_if_unblocked(ticket) do
      {:ok, written}
    end
  end

  defp all_open(answers, _by_key) when answers == %{}, do: {:error, :no_answers}

  defp all_open(answers, by_key) do
    if Enum.all?(Map.keys(answers), &Map.has_key?(by_key, &1)), do: :ok, else: {:error, :stale}
  end

  defp blocking_answered(open, answers) do
    case for(q <- open, q.blocking, not Map.has_key?(answers, q.key), do: q.key) do
      [] -> :ok
      keys -> {:error, {:unanswered, keys}}
    end
  end

  # The two facts a waiting job is held by, from the functions `Forge.Conversations` asks too
  # when it refuses a chat the document holding one of those questions: the refusal and the
  # resume have to agree on what holds a job.
  # …and a request of its own nobody has decided (`Jobs.waiting_on/1`): answering a question never
  # resumes a job that still waits for access, nor the reverse.
  defp resume_if_unblocked(%Ticket{} = ticket) do
    case Jobs.waiting_job(ticket) do
      nil -> :ok
      waiting -> Jobs.resume_unblocked(waiting)
    end
  end

  @doc """
  Decides the pending transition — on exactly the versions in `seen` (`%{name => version}`) when
  the caller drew them, else on the latest (`Forge.Engine.decide/5`).
  """
  @spec decide(
          Ticket.t(),
          actor(),
          :approved | :rejected,
          String.t() | nil,
          %{String.t() => pos_integer()} | nil,
          keyword()
        ) :: {:ok, Ticket.t()} | {:error, term()}
  def decide(%Ticket{} = ticket, actor, decision, comment, seen \\ nil, opts \\ [])
      when decision in [:approved, :rejected] do
    with :ok <- allow(ticket, actor, :use, {:decisions, :write}),
         {:ok, ticket} <-
           attach(
             opts,
             actor,
             :note,
             {:ticket, ticket.id},
             {:events, ["approval.approved", "approval.rejected"]},
             fn -> Engine.decide(ticket, Actor.of(actor), decision, comment, seen) end
           ) do
      notify(ticket)
    end
  end

  @doc "Moves a ticket to a state by hand: a declared transition, or a jump when none leads there. Options: `:outcome`, `:comment`, `:approving`, `:jump`, and `:start`, how the attempt it makes begins (`Forge.Engine.choose/4`, `Forge.Jobs.Start`)."
  @spec transition(Ticket.t(), actor(), String.t(), keyword()) ::
          {:ok, Ticket.t()} | {:error, term()}
  def transition(%Ticket{} = ticket, actor, to, opts \\ []) do
    {files, opts} = Keyword.split(opts, [:attachments])

    with :ok <- allow(ticket, actor, :use, {:decisions, :write}),
         :ok <- unpack_if_reopening(ticket, actor, to, opts),
         {:ok, ticket} <-
           attach(
             files,
             actor,
             :note,
             {:ticket, ticket.id},
             {:events, ["transition.taken"]},
             fn ->
               Engine.choose(ticket, Actor.of(actor), to, opts)
             end
           ) do
      notify(ticket)
    end
  end

  @doc """
  Runs the ticket's current state again (`Forge.Engine.retry/3`): after a failure, or after a
  success whose documents a person wants done afresh. `opts` are the person's `:note` and `:raise`
  of the ticket's cap, and `:start`, how the attempt begins (it opens on fresh).

  **The guard is asked twice**: here, so a refusal costs nothing, and again inside the engine's
  transaction straight after it locks the ticket — what is checked is what is acted on
  (`docs/design/identity.md`).
  """
  @spec retry(Ticket.t(), actor(), keyword()) :: {:ok, Ticket.t()} | {:error, term()}
  def retry(%Ticket{} = ticket, actor, opts \\ []) do
    {files, opts} = Keyword.split(opts, [:attachments])

    with :ok <- allow(ticket, actor, :use, {:tickets, :write}),
         {:ok, ticket} <-
           attached_retry(ticket, actor, files, opts) do
      notify(ticket)
    end
  end

  defp attached_retry(ticket, actor, files, opts) do
    retried = fn ->
      Engine.retry(
        ticket,
        Actor.of(actor),
        Keyword.put(opts, :allow, fn -> allow(ticket, actor, :use, {:tickets, :write}) end)
      )
    end

    attach(files, actor, :note, {:ticket, ticket.id}, {:events, ["ticket.retried"]}, retried)
  end

  @doc """
  Reopens the job of `ticket` that ran out of budget with what the person gives it
  (`Forge.Engine.extend/5`): `attrs` are `tokens`, `turns`, `note` and `raise`; `opts` may carry
  `:start` — `auto`, `resume` or `compact`, how the reopened run begins, which opens on carrying on —
  and the attachments. Any project member may, or a token holding Tickets *write* — the guard every
  write passes — checked again inside the transaction that acts.
  """
  @spec extend(Ticket.t(), actor(), String.t(), map(), keyword()) ::
          {:ok, Ticket.t()} | {:error, term()}
  def extend(%Ticket{} = ticket, actor, job_id, attrs, opts \\ []) do
    {start, files} = Keyword.pop(opts, :start)

    with :ok <- allow(ticket, actor, :use, {:tickets, :write}),
         {:ok, ticket} <-
           attach(files, actor, :note, {:ticket, ticket.id}, {:events, ["job.extended"]}, fn ->
             Engine.extend(ticket, job_id, Actor.of(actor), attrs,
               start: start,
               allow: fn -> allow(ticket, actor, :use, {:tickets, :write}) end
             )
           end) do
      notify(ticket)
    end
  end

  @doc """
  Sends a ticket whose changeset no longer merges down its merging state's conflict route, before
  anybody approves it (`Forge.Engine.integrate/2`).
  """
  @spec integrate(Ticket.t(), User.t()) :: {:ok, Ticket.t()} | {:error, term()}
  def integrate(%Ticket{} = ticket, %User{} = user) do
    with :ok <- allow(ticket, user, :use),
         {:ok, ticket} <- Engine.integrate(ticket, user.id) do
      notify(ticket)
    end
  end

  @doc """
  Takes a ticket out of the merge queue (`Forge.Engine.take_out/2`): an unapproval, allowed to
  whoever may approve on the project, and a person only — a token cannot reach it.
  """
  @spec take_out(Ticket.t(), User.t()) :: {:ok, Ticket.t()} | {:error, term()}
  def take_out(%Ticket{} = ticket, %User{} = user) do
    with :ok <- allow(ticket, user, :use),
         {:ok, ticket} <- Engine.take_out(ticket, user.id) do
      notify(ticket)
    end
  end

  @doc "Re-pins a ticket's workflow to the default branch as it is now (`Forge.Engine.repin/2`)."
  @spec repin(Ticket.t(), User.t()) :: {:ok, Ticket.t()} | {:error, term()}
  def repin(%Ticket{} = ticket, %User{} = user) do
    with :ok <- allow(ticket, user, :use),
         {:ok, ticket} <- Engine.repin(ticket, user.id) do
      notify(ticket)
    end
  end

  @doc """
  Cancels a ticket (`Forge.Engine.cancel/2`): its live jobs end and it is hidden everywhere a ticket
  is listed. Not a deletion; `restore/2` undoes it.
  """
  @spec cancel(Ticket.t(), actor()) :: {:ok, Ticket.t()} | {:error, term()}
  def cancel(%Ticket{} = ticket, actor) do
    with :ok <- allow(ticket, actor, :use, {:tickets, :write}),
         {:ok, ticket} <- Engine.cancel(ticket, Actor.of(actor)) do
      notify(ticket)
    end
  end

  @doc "Brings a cancelled ticket back, stuck in the state it was in (`Forge.Engine.restore/2`)."
  @spec restore(Ticket.t(), actor()) :: {:ok, Ticket.t()} | {:error, term()}
  def restore(%Ticket{} = ticket, actor) do
    with :ok <- allow(ticket, actor, :use, {:tickets, :write}),
         :ok <- unpack_if_packed(ticket, actor),
         {:ok, ticket} <- Engine.restore(ticket, Actor.of(actor)) do
      notify(ticket)
    end
  end

  @doc """
  Unpacks an archived ticket (`Forge.Archiving.unpack/2`): its packed files are put back in the store
  and stay readable for seven days. **Guarded as `restore/2` is** — Tickets *write* for a token, `:use`
  on the project for a person — so a person who may bring the ticket back may read what it holds, and
  nobody else is offered it. A job's own token is read only and refused; a grant by a person lends it
  theirs (`docs/design/tokens.md` § A job's access). Each unpack is recorded on the ticket as who did
  it. `{:error, :not_archived}` for a ticket that has no archive.
  """
  @spec unpack(Ticket.t(), actor()) :: {:ok, Forge.Archiving.unpacked()} | {:error, term()}
  def unpack(%Ticket{} = ticket, actor) do
    with :ok <- allow(ticket, actor, :use, {:tickets, :write}),
         do: Forge.Archiving.unpack({:ticket, ticket.id}, Actor.of(actor))
  end

  @doc """
  Unpacks an archived project chat from its own page: **any member of its project** may, as they may
  open and end one (`docs/design/storage.md` § Retention and archiving). No token reaches
  conversations, so there is no API for it, and a chat on a ticket is unpacked with the ticket.
  """
  @spec unpack_chat(Job.t(), User.t()) :: {:ok, Forge.Archiving.unpacked()} | {:error, term()}
  def unpack_chat(%Job{kind: :chat, ticket_id: nil} = chat, %User{} = user) do
    with :ok <- allow(chat, user, :use),
         do: Forge.Archiving.unpack({:chat, chat.id}, {:user, user.id})
  end

  def unpack_chat(%Job{kind: :chat}, %User{}), do: {:error, :not_a_project_chat}

  # **Restoring or reopening an archived ticket unpacks it**, by the same person: its next job may
  # continue its last session, and what the dialog said is what the confirmation said
  # (`docs/design/ui.md` § The confirm). A ticket that is not packed is left alone.
  defp unpack_if_packed(%Ticket{id: id}, actor) do
    if Forge.Archiving.packed?({:ticket, id}) do
      with {:ok, _unpacked} <- Forge.Archiving.unpack({:ticket, id}, Actor.of(actor)), do: :ok
    else
      :ok
    end
  end

  # Only for a request the engine would not refuse at the door (`Engine.check_choose/3`), and only by
  # someone who may unpack (Tickets *write*, as `unpack/2` asks): a bearer with Decisions *write*
  # alone, which a reopening needs, may not unpack as a side effect of one, and is refused with
  # `:forbidden` where the ticket is packed.
  defp unpack_if_reopening(%Ticket{status: :done} = ticket, actor, to, opts) do
    if Forge.Archiving.packed?({:ticket, ticket.id}) do
      with :ok <- Engine.check_choose(ticket, to, opts),
           :ok <- allow(ticket, actor, :use, {:tickets, :write}),
           do: unpack_if_packed(ticket, actor)
    else
      :ok
    end
  end

  defp unpack_if_reopening(%Ticket{}, _actor, _to, _opts), do: :ok

  @doc """
  Writes a new version of a document, authored by the user.

  `base` is the version the writer had in front of them, as a string — `"0"` for a document with
  no version yet, and `nil` from a caller with no page that could have gone stale, which is the
  API and the mix task. A write whose base is not the latest version any more is refused whole
  rather than landing on top of whatever arrived in between (`docs/design/ui.md` § A reconnect is
  not a reload). It guards an accident, not a member who means it: anybody who may write here may
  reload and write the same content again.
  """
  @spec edit(Ticket.t(), actor(), String.t(), String.t(), String.t() | nil, keyword()) ::
          {:ok, Ticket.t()} | {:error, term()}
  def edit(%Ticket{} = ticket, actor, name, content, base \\ nil, opts \\ []) do
    with :ok <- allow(ticket, actor, :use, {:documents, :write}),
         :ok <- not_reserved(name),
         {:ok, _version} <-
           attached_version(ticket, actor, name, content, base, opts) do
      notify(ticket)
    end
  end

  # A person's document may not take a name the platform keeps for something else — the files
  # people attach, the proposals, the transcripts. `attachments/x.png` written as a document would
  # make attaching `x.png` fail on a kind mismatch ever after (`docs/design/attachments.md`
  # § The pool).
  defp not_reserved(name) do
    case ForgeCore.Workflow.reserved_name_error(name) do
      nil -> :ok
      why -> {:error, {:invalid_document, [ForgeCore.Error.new(name, why)]}}
    end
  end

  defp attached_version(ticket, actor, name, content, base, opts) do
    written = fn ->
      Forge.Repo.transact(fn -> write_version(ticket, actor, name, content, base) end)
    end

    attach(opts, actor, :document, {:ticket, ticket.id}, {:version, & &1.id}, written)
  end

  # Read inside the transaction that writes, so what is checked is what is overwritten.
  defp write_version(ticket, actor, name, content, base) do
    with :ok <- current?(ticket, name, base) do
      Artifacts.record_version(ticket.id, name, :document, Actor.of(actor), %{content: content})
    end
  end

  defp current?(_ticket, _name, nil), do: :ok

  defp current?(ticket, name, base) do
    case Artifacts.latest(ticket.id, name) do
      nil ->
        if base == "0", do: :ok, else: {:error, {:stale_document, name, 0}}

      %{version: v} ->
        if to_string(v) == base, do: :ok, else: {:error, {:stale_document, name, v}}
    end
  end

  @doc """
  Admits a ticket into a project. A member's write, like the rest of the work.

  **`attrs[:on_hold]` must be given, true or false**: a person admitting a ticket chooses between
  starting it now and putting it on hold, and there is no default at any person's door
  (`docs/design/ui.md` § Creating things). Missing, or anything but a boolean, is
  `{:error, :start_or_hold}`, and nothing is written. **`outside_work: true` is given in its
  place**: the ticket is admitted taken over by the actor (never `:system`) and runs nothing, and
  `start_commit` names the commit to start from (`Forge.Tickets.prepare_outside/3`); `on_hold:
  false` with it is `:outside_work_starts`, and a `start_commit` without it
  `:start_commit_without_outside_work`. `attrs[:via]` is the door (`:page`, `:api`, `:mcp`) the
  take-over is recorded under. `attrs[:milestone_id]` is optional: the
  ticket goes to the bottom of that open milestone of this project (`{:error, :milestone}` for
  any other), or of the no-milestone order. **`attrs[:priority]`** (`:high | :normal | :low`, normal
  when absent; `{:error, :invalid_priority}` otherwise) and **`attrs[:depends]`** (ticket numbers of
  this project; `{:error, :no_such_dependency}` for one that is not, another project's included) are
  optional, and **a ticket that would wait on an open ticket cannot be started**:
  `{:error, {:waits_on, numbers}}` unless it is admitted on hold.
  """
  @spec admit(Project.t(), actor(), map()) :: {:ok, Ticket.t()} | {:error, term()}
  def admit(%Project{} = project, actor, attrs) do
    {files, attrs} = Map.pop(attrs, :attachments)

    with :ok <- admit_switch(attrs, actor),
         :ok <- allow(project, actor, :use, {:tickets, :write}),
         {:ok, attrs} <- start_or_hold(attrs, actor),
         {:ok, attrs} <- sorting(attrs),
         {:ok, ticket} <-
           attach(
             [attachments: files],
             actor,
             :ticket,
             {:new, project.id},
             {:version, &ticket_version/1},
             fn -> Tickets.admit(project, attrs, Actor.of(actor)) end
           ) do
      # `Tickets.admit/3` told subscribers inside the transaction that holds the files, before they
      # were committed; this is the one they can read.
      Events.notify(ticket.id)
      {:ok, ticket}
    end
  end

  # A ticket may be admitted with its switch on, and the switch is a person's: the same refusal as
  # turning it on later (`set_workflow_edits/3`). Asking for it off, or not asking, asks nothing.
  defp admit_switch(%{workflow_edits: true}, actor), do: person_only(actor)
  defp admit_switch(_attrs, _actor), do: :ok

  # The version of the ticket's text the admission wrote: files attached to a ticket are attached to it.
  defp ticket_version(%Ticket{id: id}),
    do: Artifacts.latest(id, ForgeCore.Workflow.ticket_artifact()).id

  # What the admission is: outside work (`docs/design/outside-work.md` § Outside work), which is
  # taken over by the one who opens it and so needs someone to name — never `:system` — and is
  # on hold by being that, or a start or a hold the caller said. `start_commit` belongs to outside
  # work alone; an empty field of a form is none.
  defp start_or_hold(%{outside_work: true} = attrs, actor) do
    cond do
      Actor.of(actor) == :system -> {:error, :outside_work_needs_a_name}
      Map.get(attrs, :on_hold) == false -> {:error, :outside_work_starts}
      true -> {:ok, Map.merge(attrs, %{on_hold: true, start_commit: start_commit(attrs)})}
    end
  end

  defp start_or_hold(attrs, _actor) do
    cond do
      start_commit(attrs) != nil -> {:error, :start_commit_without_outside_work}
      is_boolean(Map.get(attrs, :on_hold)) -> {:ok, Map.delete(attrs, :outside_work)}
      true -> {:error, :start_or_hold}
    end
  end

  # The priority and dependencies a person says for a ticket or a proposal being sorted: a priority
  # that is not one of the three, or a dependency that is not a positive number, is refused. Absent
  # is absent. Whether a number is a ticket of this project is `Tickets.put_admit/5`'s to say, under
  # the project's lock.
  defp sorting(attrs) do
    with {:ok, priority} <- priority_of(Map.get(attrs, :priority)),
         {:ok, depends} <- depends_of(Map.get(attrs, :depends)) do
      {:ok,
       attrs
       |> Map.delete(:priority)
       |> Map.delete(:depends)
       |> put_if(:priority, priority)
       |> put_if(:depends, depends)}
    end
  end

  defp put_if(map, _key, nil), do: map
  defp put_if(map, key, value), do: Map.put(map, key, value)

  defp priority_of(nil), do: {:ok, nil}
  defp priority_of(""), do: {:ok, nil}
  defp priority_of(value) when value in [:high, :normal, :low], do: {:ok, value}

  defp priority_of(value) when value in ["high", "normal", "low"],
    do: {:ok, String.to_existing_atom(value)}

  defp priority_of(_other), do: {:error, :invalid_priority}

  defp depends_of(nil), do: {:ok, nil}

  defp depends_of(list) when is_list(list) do
    if Enum.all?(list, &(is_integer(&1) and &1 > 0)),
      do: {:ok, Enum.uniq(list)},
      else: {:error, :no_such_dependency}
  end

  defp depends_of(_other), do: {:error, :no_such_dependency}

  # A proposal is accepted started or on hold, and never as outside work: a start commit for a
  # proposal the reader may bulk-accept means nothing (`docs/design/outside-work.md`).
  defp proposal_start_or_hold(%{on_hold: on_hold}) when is_boolean(on_hold), do: :ok
  defp proposal_start_or_hold(_opts), do: {:error, :start_or_hold}

  defp start_commit(attrs) do
    case Map.get(attrs, :start_commit) do
      "" -> nil
      other -> other
    end
  end

  ## Schedules

  @doc """
  Switches a project's schedule on (`docs/design/schedules.md`): from now on it admits tickets in
  the name of the person, who must be an admin of the project. **A project admin's own act, by
  session or by their own token holding Schedules *write*, and no project's token's, whatever its
  areas**: the capability asked is `:manage`, which a member does not hold and a project's token
  never does, so a person's token is "more than a member" only where the person is an admin. `type`
  is the ticket type whose file declares it, nil for the single `.forge/workflow.yml`. A token's
  acts are recorded as the person via the token.

  Refused with `:schedule_gone`, `:schedule_unreadable` or `:already_on`, writing nothing.
  """
  @spec switch_schedule_on(Project.t(), User.t() | Token.t(), String.t() | nil, String.t()) ::
          {:ok, Forge.Schedules.Schedule.t()} | {:error, term()}
  def switch_schedule_on(%Project{} = project, actor, type, name) do
    with :ok <- allow(project, actor, :manage, {:schedules, :write}),
         {:ok, user} <- person_of(actor) do
      Forge.Schedules.switch_on(project, user, type, name, Actor.of(actor))
    end
  end

  @doc "Switches a schedule off. A project admin's, on the same terms as switching it on."
  @spec switch_schedule_off(Project.t(), User.t() | Token.t(), String.t() | nil, String.t()) ::
          {:ok, Forge.Schedules.Schedule.t()} | {:error, term()}
  def switch_schedule_off(%Project{} = project, actor, type, name) do
    with :ok <- allow(project, actor, :manage, {:schedules, :write}),
         {:ok, user} <- person_of(actor) do
      Forge.Schedules.switch_off(project, user, type, name, Actor.of(actor))
    end
  end

  @doc """
  Dismisses the queue item of a schedule that failed or switched itself off. Any member may, as
  anyone may answer a question, and so may a token holding Schedules *write*: `:use`. Recorded with
  who.
  """
  @spec dismiss_schedule(Project.t(), actor(), String.t() | nil, String.t()) ::
          {:ok, Forge.Schedules.Schedule.t()} | {:error, term()}
  def dismiss_schedule(%Project{} = project, actor, type, name) do
    with :ok <- allow(project, actor, :use, {:schedules, :write}) do
      Forge.Schedules.dismiss(project, Actor.of(actor), type, name)
    end
  end

  ## Snoozing an item of one's own queue

  # `docs/design/ui.md` § Snoozing. **A person's own, for a `%User{}` only**: no token, job or
  # conversation agent can reach these by construction, and there is no API, MCP or CLI for them. The
  # item is never taken from the wire: `ref` is resolved against `Forge.Queue.read/2` of that
  # person, scoped by membership, so another project's item, one that stopped waiting and a held
  # ticket's are all `:not_waiting`.

  @doc """
  Snoozes the item `ref` names in `user`'s queue: `choice` is one of the six names and `until` the
  moment the device worked out, which `Forge.Queue.Snoozes.parse/3` checks is a real one in the
  future (and ignores for *until I bring it back*). `{:ok, 1}`, or `{:error, :bad_choice |
  :bad_time | :not_waiting}`; nothing is saved on an error.

  One `queue.snoozed` event is logged for an item of a ticket or a conversation, in the same
  transaction, and none for a schedule's alert or the accounts item, which have no Activity.
  """
  @spec snooze(User.t(), term(), term(), term()) :: {:ok, pos_integer()} | {:error, atom()}
  def snooze(%User{} = user, ref, choice, until) do
    now = DateTime.utc_now(:second)

    with {:ok, user} <- fresh(user),
         {:ok, choice, until} <- Forge.Queue.Snoozes.parse(choice, until, now),
         [_ | _] = items <- snoozable(user, ref) do
      snoozed(user, items, choice, until)
    else
      [] -> {:error, :not_waiting}
      {:error, _reason} = refusal -> refusal
    end
  end

  @doc """
  Snoozes every item of `ticket` that waits on `user`, as `snooze/4` snoozes one — one already
  snoozed is set to the new time. The ticket is read through the person's own queue
  (`Forge.Queue.read/2`'s `:ticket`), so a ticket of a project they do not reach, or a held one, has
  nothing and is `{:error, :not_waiting}`. `{:ok, n}`, one event per item.
  """
  @spec snooze_ticket(User.t(), Ticket.t(), term(), term()) ::
          {:ok, pos_integer()} | {:error, atom()}
  def snooze_ticket(%User{} = user, %Ticket{} = ticket, choice, until) do
    now = DateTime.utc_now(:second)

    with {:ok, user} <- fresh(user),
         {:ok, choice, until} <- Forge.Queue.Snoozes.parse(choice, until, now),
         [_ | _] = items <- ticket_items(user, ticket, :both) do
      snoozed(user, items, choice, until)
    else
      [] -> {:error, :not_waiting}
      {:error, _reason} = refusal -> refusal
    end
  end

  @doc """
  Snoozes the proposals among `refs` that are still waiting proposals in `user`'s **own** queue, as
  `snooze/4` snoozes one — for "all N proposals" on a proposal's Later menu. The refs are what the
  page drew; one decided meanwhile is no longer an item and is passed over, and nobody else's queue
  is read or changed. `{:error, :not_waiting}` when none of them is. A proposal's snooze logs no
  Activity line: it is not its ticket's decision.
  """
  @spec snooze_proposals(User.t(), [term()], term(), term()) ::
          {:ok, pos_integer()} | {:error, atom()}
  def snooze_proposals(%User{} = user, refs, choice, until) when is_list(refs) do
    now = DateTime.utc_now(:second)

    with {:ok, user} <- fresh(user),
         {:ok, choice, until} <- Forge.Queue.Snoozes.parse(choice, until, now),
         [_ | _] = items <- proposal_items(user, refs) do
      snoozed(user, items, choice, until)
    else
      [] -> {:error, :not_waiting}
      {:error, _reason} = refusal -> refusal
    end
  end

  defp proposal_items(user, refs) do
    read = Forge.Queue.read(user)

    (read.items ++ read.snoozed)
    |> Enum.filter(&(&1.kind == :proposal and &1.ref in refs))
    |> Enum.uniq_by(& &1.ref)
  end

  @doc """
  Ends `user`'s snooze of the item `ref` names, at once. `{:ok, 1}`, or `{:error, :not_snoozed}`
  when it is not snoozed — ended by its time, brought back on another device, or the item stopped
  waiting — and nothing moves. Logs `queue.brought_back` as `snooze/4` logs.
  """
  @spec bring_back(User.t(), term()) :: {:ok, pos_integer()} | {:error, atom()}
  def bring_back(%User{} = user, ref) do
    with {:ok, user} <- fresh(user),
         [_ | _] = items <- snoozed_items(user, ref) do
      brought_back(user, items)
    else
      [] -> {:error, :not_snoozed}
      {:error, _reason} = refusal -> refusal
    end
  end

  @doc "Ends every snooze `user` has of `ticket`'s items, as `bring_back/2` ends one."
  @spec bring_back_ticket(User.t(), Ticket.t()) :: {:ok, pos_integer()} | {:error, atom()}
  def bring_back_ticket(%User{} = user, %Ticket{} = ticket) do
    with {:ok, user} <- fresh(user),
         [_ | _] = items <- ticket_items(user, ticket, :snoozed) do
      brought_back(user, items)
    else
      [] -> {:error, :not_snoozed}
      {:error, _reason} = refusal -> refusal
    end
  end

  # The person as the database has them now, not as the page's socket mounted with: a suspension or
  # a demotion since the page drew is read here, so a node admin demoted since cannot write the
  # accounts item's snooze from a page left open (what `Queue.read/2` reads of the user is the
  # struct's `node_admin`).
  defp fresh(%User{id: id}) do
    case Forge.Accounts.get_user(id) do
      %User{} = user -> if User.active?(user), do: {:ok, user}, else: {:error, :forbidden}
      nil -> {:error, :forbidden}
    end
  end

  # Awake and, for setting a time again, snoozed items alike; one entry per reference, because a
  # document's questions are many items and one wait.
  defp snoozable(user, ref) when is_binary(ref) do
    read = Forge.Queue.read(user)

    (read.items ++ read.snoozed)
    |> Enum.filter(&(Forge.Queue.waiting?(&1) and &1.ref == ref))
    |> Enum.uniq_by(& &1.ref)
    |> Kernel.++(accounts_item(read, ref, :both))
  end

  defp snoozable(_user, _not_a_reference), do: []

  defp snoozed_items(user, ref) when is_binary(ref) do
    read = Forge.Queue.read(user)

    Enum.filter(read.snoozed, &(&1.ref == ref)) ++ accounts_item(read, ref, :snoozed)
  end

  defp snoozed_items(_user, _not_a_reference), do: []

  defp accounts_item(%{accounts: accounts}, "accounts", which) do
    case {accounts, which} do
      {%{count: 0}, _which} -> []
      {%{snooze: nil}, :snoozed} -> []
      {_accounts, _which} -> [%{kind: :accounts, ref: "accounts", ticket: nil, project: nil}]
    end
  end

  defp accounts_item(_read, _ref, _which), do: []

  defp ticket_items(user, ticket, which) do
    read = Forge.Queue.read(user, ticket: ticket)
    items = if which == :both, do: read.items ++ read.snoozed, else: read.snoozed

    items |> Enum.filter(&Forge.Queue.waiting?/1) |> Enum.uniq_by(& &1.ref)
  end

  defp snoozed(user, items, choice, until) do
    Multi.new()
    |> put_each(items, fn multi, item, i ->
      multi
      |> Forge.Queue.Snoozes.put_snooze({:snooze, i}, user, item, choice, until)
      |> log_snooze({:event, i}, "queue.snoozed", user, item, %{
        "until" => until && DateTime.to_iso8601(until)
      })
    end)
    |> finish_snoozes(user, items)
  end

  defp brought_back(user, items) do
    now = DateTime.utc_now(:second)

    Multi.new()
    |> put_each(items, fn multi, item, i ->
      multi
      |> Forge.Queue.Snoozes.put_bring_back({:snooze, i}, user, item.ref, now)
      |> log_snooze({:event, i}, "queue.brought_back", user, item, %{})
    end)
    |> finish_snoozes(user, items)
  end

  defp put_each(multi, items, fun) do
    items
    |> Enum.with_index()
    |> Enum.reduce(multi, fn {item, i}, multi -> fun.(multi, item, i) end)
  end

  # The line in Activity, on the ticket and on the conversation: a schedule's alert and the accounts
  # item have neither, and record nothing (`docs/design/ui.md` § Snoozing). The payload names the kind of item and,
  # for questions, the document: never a title or a question, which another person reads.
  defp log_snooze(multi, name, type, user, item, extra) do
    case snooze_subject(item) do
      nil ->
        multi

      {attrs, payload} ->
        Events.log(multi, name, type, {:user, user.id}, %{
          ticket_id: attrs.ticket_id,
          job_id: attrs.job_id,
          payload: Map.merge(payload, extra)
        })
    end
  end

  defp snooze_subject(%{kind: :chat, detail: %{chat_id: chat_id}, ticket: ticket}),
    do: {%{ticket_id: ticket && ticket.id, job_id: chat_id}, %{"item" => "conversation"}}

  defp snooze_subject(%{kind: kind, ticket: %Ticket{} = ticket})
       when kind in [:approval, :review, :stuck],
       do: {%{ticket_id: ticket.id, job_id: nil}, %{"item" => Atom.to_string(kind)}}

  defp snooze_subject(%{kind: :access, ticket: %Ticket{} = ticket, detail: %{job_id: job_id}}),
    do: {%{ticket_id: ticket.id, job_id: job_id}, %{"item" => "access"}}

  defp snooze_subject(%{kind: :question, ticket: %Ticket{} = ticket, question: question}) do
    version = question.artifact_version

    {%{ticket_id: ticket.id, job_id: nil},
     %{
       "item" => "questions",
       "document" => version.artifact.name,
       "version" => version.version
     }}
  end

  defp snooze_subject(_schedule_or_accounts), do: nil

  # After the commit: the ticket's pages and the conversation's redraw their Activity, and every
  # page this person has open — on any device — recounts, and the three that draw what is snoozed
  # (the queue, the ticket, the project; `ForgeWeb.Frame.hear_snoozes/1`) read it again. Nothing is
  # pushed.
  defp finish_snoozes(multi, user, items) do
    case Repo.transaction(multi) do
      {:ok, _changes} ->
        for item <- items, do: announce_snooze(item)
        Forge.Queue.Snoozes.broadcast(user)
        {:ok, length(items)}

      {:error, _step, reason, _changes} ->
        {:error, reason}
    end
  end

  defp announce_snooze(%{kind: :chat, detail: %{chat_id: chat_id}}),
    do: Events.notify_chat(Jobs.get!(chat_id), queue: false)

  defp announce_snooze(%{ticket: %Ticket{id: id}}), do: Events.notify(id)
  defp announce_snooze(_no_activity), do: :ok

  ## Hold, titles and milestones

  @doc """
  Puts an open ticket on hold (`Forge.Engine.hold/2`). A member's write, a release ticket's
  included; a token holding Tickets *write* may too.
  """
  @spec hold(Ticket.t(), actor()) :: {:ok, Ticket.t()} | {:error, term()}
  def hold(%Ticket{} = ticket, actor) do
    with :ok <- allow(ticket, actor, :use, {:tickets, :write}),
         {:ok, held} <- Engine.hold(ticket, Actor.of(actor)) do
      notify(held)
    end
  end

  @doc """
  Releases a ticket on hold (`Forge.Engine.release/2`). **A taken-over ticket is handed back**, to
  the step it rests in and with no note. `opts` are `:via` only.
  """
  @spec release(Ticket.t(), actor(), keyword()) :: {:ok, Ticket.t()} | {:error, term()}
  def release(%Ticket{} = ticket, actor, opts \\ []) do
    with :ok <- allow(ticket, actor, :use, {:tickets, :write}),
         {:ok, released} <-
           Engine.release(
             ticket,
             Actor.of(actor),
             Keyword.put(Keyword.take(opts, [:via]), :allow, fn ->
               allow(ticket, actor, :use, {:tickets, :write})
             end)
           ) do
      notify(released)
    end
  end

  @doc """
  Takes an open ticket over to work on outside forge (`Forge.Engine.take_over/3`,
  `docs/design/outside-work.md`): a hold with the taker's name on it. A member's write, and a
  token's holding Tickets *write*; asked here and again inside the transaction that acts.

  Options: `:running` — `:stop` or `:finish` (`"stop"` and `"finish"` too), required while a run of
  the ticket's state is going and refused as missing otherwise, never defaulted — and `:via`.
  """
  @spec take_over(Ticket.t(), actor(), keyword()) :: {:ok, Ticket.t()} | {:error, term()}
  def take_over(%Ticket{} = ticket, actor, opts \\ []) do
    with :ok <- allow(ticket, actor, :use, {:tickets, :write}),
         {:ok, running} <- running_choice(Keyword.get(opts, :running)),
         {:ok, taken} <-
           Engine.take_over(
             ticket,
             Actor.of(actor),
             opts
             |> Keyword.take([:via])
             |> Keyword.put(:running, running)
             |> Keyword.put(:allow, fn -> allow(ticket, actor, :use, {:tickets, :write}) end)
           ) do
      notify(taken)
    end
  end

  defp running_choice(nil), do: {:ok, nil}
  defp running_choice(choice) when choice in [:stop, :finish], do: {:ok, choice}
  defp running_choice("stop"), do: {:ok, :stop}
  defp running_choice("finish"), do: {:ok, :finish}
  defp running_choice(_other), do: {:error, :bad_running}

  @doc """
  Hands a taken-over ticket back (`Forge.Engine.hand_back/3`): any member of the project, or a
  token holding Tickets *write*, whoever took it over; who did it is recorded. **A hand-back to a step
  other than the one the ticket rests in is a transition** — it approves the documents of the edge or
  jumps — **so a token needs Decisions *write* for that too**, asked here and again under the engine's
  lock (`:allow_move`) against the state the ticket is in then.

  Options: `:to` — the step to continue from, default the one it rests in — `:note` and `:via`. The
  note is at most `Forge.Tickets.Takeover.note_limit/0` codepoints of valid UTF-8 without NUL, **and
  is refused with `{:handback_note_too_long, limit}` or `:bad_note`, never cut**.
  """
  @spec hand_back(Ticket.t(), actor(), keyword()) :: {:ok, Ticket.t()} | {:error, term()}
  def hand_back(%Ticket{} = ticket, actor, opts \\ []) do
    to = Keyword.get(opts, :to)
    moves? = is_binary(to) and to != ticket.state

    with :ok <- allow(ticket, actor, :use, {:tickets, :write}),
         :ok <- if(moves?, do: allow(ticket, actor, :use, {:decisions, :write}), else: :ok),
         {:ok, note} <- clean_note(Keyword.get(opts, :note)),
         :ok <- clean_step(to),
         {:ok, back} <-
           Engine.hand_back(
             ticket,
             Actor.of(actor),
             opts
             |> Keyword.take([:via, :to, :start])
             |> Keyword.put(:note, note)
             |> Keyword.put(:allow, fn -> allow(ticket, actor, :use, {:tickets, :write}) end)
             |> Keyword.put(:allow_move, fn ->
               allow(ticket, actor, :use, {:decisions, :write})
             end)
           ) do
      notify(back)
    end
  end

  @doc """
  Keeps the work of the job a moved-branch stop names (`Forge.Engine.keep_work/4`): merges what the
  job kept onto the branch and carries on as the job's own outcome would have. A member's write and
  a token's holding Tickets *write*. **The guard is asked first** — a refused actor merges nothing — and
  again inside the transaction that records it.
  """
  @spec keep_work(Ticket.t(), actor(), String.t(), keyword()) ::
          {:ok, Ticket.t()} | {:error, term()}
  def keep_work(%Ticket{} = ticket, actor, job_id, opts \\ []) when is_binary(job_id) do
    with :ok <- allow(ticket, actor, :use, {:tickets, :write}),
         {:ok, kept} <-
           Engine.keep_work(
             ticket,
             Actor.of(actor),
             job_id,
             opts
             |> Keyword.take([:via])
             |> Keyword.put(:allow, fn -> allow(ticket, actor, :use, {:tickets, :write}) end)
           ) do
      notify(kept)
    end
  end

  # The step to continue from is a name, or nothing for the one the ticket rests in: anything else
  # is refused before a thing is written, where the database would refuse it after phase one had.
  defp clean_step(nil), do: :ok

  defp clean_step(step) when is_binary(step),
    do:
      if(String.valid?(step) and not String.contains?(step, <<0>>),
        do: :ok,
        else: {:error, :bad_step}
      )

  defp clean_step(_other), do: {:error, :bad_step}

  # A blank note is no note. Anything over the limit is refused with the limit, and what is not
  # text (invalid UTF-8, a NUL) is refused: the database refuses both, and a note is never cut.
  defp clean_note(nil), do: {:ok, nil}

  defp clean_note(note) when is_binary(note) do
    limit = Forge.Tickets.Takeover.note_limit()

    cond do
      not String.valid?(note) or String.contains?(note, <<0>>) -> {:error, :bad_note}
      length(String.to_charlist(note)) > limit -> {:error, {:handback_note_too_long, limit}}
      String.trim(note) == "" -> {:ok, nil}
      true -> {:ok, note}
    end
  end

  defp clean_note(_other), do: {:error, :bad_note}

  @doc "Stops the run a held ticket is still finishing (`Forge.Engine.stop_now/2`)."
  @spec stop_now(Ticket.t(), actor()) :: {:ok, Ticket.t()} | {:error, term()}
  def stop_now(%Ticket{} = ticket, actor) do
    with :ok <- allow(ticket, actor, :use, {:tickets, :write}),
         {:ok, stopped} <- Engine.stop_now(ticket, Actor.of(actor)) do
      notify(stopped)
    end
  end

  @doc """
  Clears the ticket's warm build (`Forge.WarmBuilds.clear/2`): no command of the ticket starts from
  a copy kept before it, wherever it runs. Any member of the ticket's project may, and so may a
  token holding Build copies *write*; a job's own token is refused before it gets here.
  """
  @spec clear_warm_build(Ticket.t(), actor()) :: {:ok, Ticket.t()} | {:error, term()}
  def clear_warm_build(%Ticket{} = ticket, actor) do
    with :ok <- allow(ticket, actor, :use, {:builds, :write}),
         {:ok, cleared} <- Forge.WarmBuilds.clear(ticket, Actor.of(actor)) do
      notify(cleared)
    end
  end

  @doc """
  Turns on or off a ticket's switch for changing its own workflow (`Forge.Tickets.set_workflow_edits/4`,
  `docs/design/own-workflow.md` § The switch). **Only a person turns it**: a person at the page, or
  one of their own tokens holding Tickets *write* — never a job's token (granted or not), which
  reaches no door that does, and never a project's token. Any member of the ticket's project may.
  """
  @spec set_workflow_edits(Ticket.t(), actor(), boolean()) :: {:ok, Ticket.t()} | {:error, term()}
  def set_workflow_edits(%Ticket{} = ticket, actor, on?) when is_boolean(on?) do
    with :ok <- person_only(actor),
         :ok <- allow(ticket, actor, :use, {:tickets, :write}),
         {:ok, changed} <- Tickets.set_workflow_edits(ticket, on?, Actor.of(actor), door(actor)) do
      notify(changed)
    end
  end

  # What the switch asks of whoever turns it: a person's own act. A job's token is refused whether or
  # not it was granted more, and a project's token — which is nobody (`Guard.person_id/1`) — too.
  defp person_only(%User{}), do: :ok
  defp person_only(%Token{job_id: job_id}) when is_binary(job_id), do: {:error, :forbidden}

  defp person_only(%Token{} = token),
    do: if(Guard.person_id(token), do: :ok, else: {:error, :forbidden})

  defp person_only(_nobody), do: {:error, :forbidden}

  defp door(%User{}), do: "page"
  defp door(%Token{}), do: "api"

  @doc "Changes a ticket's title (`Forge.Tickets.retitle/3`); a release's is refused."
  @spec retitle(Ticket.t(), actor(), String.t()) :: {:ok, Ticket.t()} | {:error, term()}
  def retitle(%Ticket{} = ticket, actor, title) when is_binary(title) do
    with :ok <- allow(ticket, actor, :use, {:tickets, :write}),
         {:ok, retitled} <- Tickets.retitle(ticket, title, Actor.of(actor)) do
      notify(retitled)
    end
  end

  @doc """
  Puts an open ticket in an open milestone of its project, or in none (`nil`)
  (`Forge.Milestones.set_ticket_milestone/3`).
  """
  @spec set_milestone(Ticket.t(), actor(), String.t() | nil) ::
          {:ok, Ticket.t()} | {:error, term()}
  def set_milestone(%Ticket{} = ticket, actor, milestone_id) do
    with :ok <- allow(ticket, actor, :use, {:tickets, :write}),
         {:ok, placed} <-
           Milestones.set_ticket_milestone(ticket, milestone_id, Actor.of(actor)) do
      notify(placed)
    end
  end

  @doc "Moves an open ticket in its order (`Forge.Milestones.move_ticket/3`)."
  @spec move_ticket(Ticket.t(), actor(), Milestones.to()) :: {:ok, Ticket.t()} | {:error, term()}
  def move_ticket(%Ticket{} = ticket, actor, to) do
    with :ok <- allow(ticket, actor, :use, {:tickets, :write}),
         {:ok, _moved} <- Milestones.move_ticket(ticket, to, Actor.of(actor)) do
      notify(ticket)
    end
  end

  @doc """
  Sets an open ticket's priority (`Forge.Milestones.set_priority/3`): a member's write, or a token
  with Tickets *write*. `{:error, :invalid_priority}` for anything but high, normal or low.
  """
  @spec set_priority(Ticket.t(), actor(), term()) :: {:ok, Ticket.t()} | {:error, term()}
  def set_priority(%Ticket{} = ticket, actor, priority) do
    with :ok <- allow(ticket, actor, :use, {:tickets, :write}),
         {:ok, priority} when priority != nil <- priority_of(priority),
         {:ok, _changed} <- Milestones.set_priority(ticket, priority, Actor.of(actor)) do
      notify(ticket)
    else
      {:ok, nil} -> {:error, :invalid_priority}
      other -> other
    end
  end

  @doc """
  Makes `ticket` depend on the ticket of its project numbered `on`
  (`Forge.Tickets.Dependencies.add/3`): `{:error, :no_such_dependency}` for another project's,
  `{:error, {:cycle, numbers}}` for a loop. A member's write, or a token with Tickets *write*.
  """
  @spec add_dependency(Ticket.t(), actor(), term()) :: {:ok, Ticket.t()} | {:error, term()}
  def add_dependency(%Ticket{} = ticket, actor, on) do
    with :ok <- allow(ticket, actor, :use, {:tickets, :write}),
         {:ok, _added} <- Forge.Tickets.Dependencies.add(ticket, on, Actor.of(actor)) do
      notify(ticket)
    end
  end

  @doc "Removes a ticket's dependency on the ticket numbered `on`; guarded as `add_dependency/3` is."
  @spec remove_dependency(Ticket.t(), actor(), term()) :: {:ok, Ticket.t()} | {:error, term()}
  def remove_dependency(%Ticket{} = ticket, actor, on) do
    with :ok <- allow(ticket, actor, :use, {:tickets, :write}),
         {:ok, _removed} <- Forge.Tickets.Dependencies.remove(ticket, on, Actor.of(actor)) do
      notify(ticket)
    end
  end

  @doc "Creates a milestone of the project."
  @spec create_milestone(Project.t(), actor(), map()) ::
          {:ok, Milestones.Milestone.t()} | {:error, term()}
  def create_milestone(%Project{} = project, actor, attrs) do
    with :ok <- allow(project, actor, :use, {:milestones, :write}) do
      Milestones.create(project, attrs, Actor.of(actor))
    end
  end

  @doc "Renames and describes a milestone of the project."
  @spec update_milestone(Project.t(), actor(), String.t(), map()) ::
          {:ok, Milestones.Milestone.t()} | {:error, term()}
  def update_milestone(%Project{id: project_id} = project, actor, id, attrs) do
    with :ok <- allow(project, actor, :use, {:milestones, :write}) do
      Milestones.update(project_id, id, attrs, Actor.of(actor))
    end
  end

  @doc "Marks a milestone as the project's current one, or `nil` unmarks."
  @spec set_current_milestone(Project.t(), actor(), String.t() | nil) ::
          {:ok, Milestones.Milestone.t() | nil} | {:error, term()}
  def set_current_milestone(%Project{id: project_id} = project, actor, id) do
    with :ok <- allow(project, actor, :use, {:milestones, :write}) do
      Milestones.set_current(project_id, id, Actor.of(actor))
    end
  end

  @doc "Closes a milestone of the project."
  @spec close_milestone(Project.t(), actor(), String.t()) ::
          {:ok, Milestones.Milestone.t()} | {:error, term()}
  def close_milestone(%Project{id: project_id} = project, actor, id) do
    with :ok <- allow(project, actor, :use, {:milestones, :write}) do
      Milestones.close(project_id, id, Actor.of(actor))
    end
  end

  @doc "Reopens a closed milestone of the project."
  @spec reopen_milestone(Project.t(), actor(), String.t()) ::
          {:ok, Milestones.Milestone.t()} | {:error, term()}
  def reopen_milestone(%Project{id: project_id} = project, actor, id) do
    with :ok <- allow(project, actor, :use, {:milestones, :write}) do
      Milestones.reopen(project_id, id, Actor.of(actor))
    end
  end

  @doc "Moves a milestone in the project's order."
  @spec move_milestone(Project.t(), actor(), String.t(), Milestones.to()) ::
          {:ok, term()} | {:error, term()}
  def move_milestone(%Project{id: project_id} = project, actor, id, to) do
    with :ok <- allow(project, actor, :use, {:milestones, :write}) do
      Milestones.move(project_id, id, to, Actor.of(actor))
    end
  end

  @doc """
  Starts the project's release (`docs/design/ticket-types.md` § Releases), with `note`, which may
  be empty, as its body. A project admin's: there is no token clause, so the page is the one door.
  """
  @spec start_release(Project.t(), User.t(), String.t() | nil) ::
          {:ok, Ticket.t()} | {:error, term()}
  def start_release(%Project{} = project, %User{} = user, note) do
    with :ok <- allow(project, user, :manage) do
      Forge.ReleaseTickets.start(project, note, Actor.of(user))
    end
  end

  ## Conversations

  @doc "Opens a conversation on a project."
  @spec open_chat(Project.t(), User.t(), String.t(), keyword()) ::
          {:ok, Job.t()} | {:error, term()}
  def open_chat(%Project{} = project, %User{} = user, text, opts \\ []) do
    with :ok <- allow(project, user, :use) do
      # Set outright, not `put_new`: this function has just checked who the person is, and an
      # actor a caller proposed would be the one thing in the event nobody verified. No path
      # reaches it with one today — `chat_new_live.ex` is the only caller and builds these opts
      # from literals — which is why this is a principle rather than a fix.
      Conversations.open(project, text, Keyword.put(opts, :actor, {:user, user.id}))
    end
  end

  @doc """
  Sends the next message in a conversation.

  The chat carries its own project, so a caller holding nothing but an id off the wire — which
  is what the queue's answer buttons send — still has to be a member of the project that chat
  belongs to.
  """
  @spec send_chat(Job.t(), User.t(), String.t(), keyword()) :: {:ok, term()} | {:error, term()}
  def send_chat(%Job{kind: :chat} = chat, %User{} = user, text, opts \\ []) do
    with :ok <- allow(chat, user, :use),
         do: Conversations.send(chat, text, Keyword.put(opts, :actor, {:user, user.id}))
  end

  @doc """
  Answers the questions of a conversation's last reply, as one message
  (`Forge.Conversations.answer_text/2`). `reply` is the `Forge.Conversations.reply_ref/1` of the
  reply the form was drawn for: when the last reply is another one, nothing is sent and the
  answer is `{:error, :stale}`, because the conversation moved on while the form was open.
  """
  @spec answer_chat(Job.t(), User.t(), String.t(), %{String.t() => map()}, keyword()) ::
          {:ok, term()} | {:error, term()}
  def answer_chat(%Job{kind: :chat} = chat, %User{} = user, reply, answers, opts \\ []) do
    with :ok <- allow(chat, user, :use),
         messages = List.wrap(Conversations.last_said(chat.id)),
         true <-
           (reply != nil and Conversations.reply_ref(messages) == reply) || {:error, :stale},
         {:ok, text} <-
           Conversations.answer_text(Conversations.questions(List.last(messages)), answers) do
      Conversations.send(chat, text, Keyword.put(opts, :actor, {:user, user.id}))
    end
  end

  @doc "Interrupts a running conversation."
  @spec stop_chat(Job.t(), User.t()) :: :ok | {:error, term()}
  def stop_chat(%Job{kind: :chat} = chat, %User{} = user) do
    with :ok <- allow(chat, user, :use), do: Conversations.stop(chat)
  end

  @doc """
  The button on a queued message: interrupts the turn in flight so that this message is taken now,
  and only if it is still queued (`Forge.Conversations.interrupt/2`). **The same check as Stop**: a
  person who may use the conversation.
  """
  @spec interrupt_chat(Job.t(), User.t(), String.t()) :: :ok | {:error, term()}
  def interrupt_chat(%Job{kind: :chat} = chat, %User{} = user, message_id) do
    with :ok <- allow(chat, user, :use), do: Conversations.interrupt(chat, message_id)
  end

  @doc """
  A person's *End* of a conversation (`Forge.Conversations.close/2`): refused for a workflow
  step's conversation, whoever asks, and for one already ended.
  """
  @spec close_chat(Job.t(), User.t()) :: :ok | {:error, term()}
  def close_chat(%Job{kind: :chat} = chat, %User{} = user) do
    with :ok <- allow(chat, user, :use),
         do: Conversations.close(chat, actor: {:user, user.id})
  end

  @doc """
  Accepts a chat step: the person ends the step their conversation is, and the ticket takes the
  edge for `outcome` (`Forge.Engine.accept/5`, `docs/design/conversations.md` § A conversation
  that is a step).

  **Who may press it is who may decide a transition by hand** (`:use` on the project), and **the
  standing of the person is read from the database when it is pressed**, not taken from the
  struct the page mounted with: a suspension since the page drew is a refusal. `seen` is the
  version of each document as the page drew it.
  """
  @spec accept_step(Job.t(), User.t(), String.t() | nil, %{String.t() => pos_integer()}) ::
          {:ok, Ticket.t()} | {:error, term()}
  def accept_step(%Job{kind: :chat} = chat, %User{id: user_id}, outcome, seen) do
    with {:ok, user} <- standing(user_id),
         :ok <- allow(chat, user, :use),
         {:ok, chat} <- step_chat(chat),
         {:ok, ticket} <-
           Engine.accept(Tickets.get!(chat.ticket_id), chat, user.id, outcome, seen) do
      notify(ticket)
    end
  end

  defp standing(user_id) do
    case Forge.Accounts.get_user(user_id) do
      %User{} = user ->
        if User.active?(user), do: {:ok, user}, else: {:error, User.standing(user)}

      nil ->
        {:error, :forbidden}
    end
  end

  # The row as it is now: the struct a page holds was read when it mounted.
  defp step_chat(%Job{id: id}) do
    chat = Repo.get!(Job, id)
    if Job.step?(chat), do: {:ok, chat}, else: {:error, :not_a_step}
  end

  @doc "Merges a conversation's branch."
  @spec merge_chat(Job.t(), User.t()) :: {:ok, term()} | {:error, term()}
  def merge_chat(%Job{kind: :chat} = chat, %User{} = user) do
    with :ok <- allow(chat, user, :use),
         {:ok, %{sha: sha, already: already}} = merged <- Forge.Merge.perform_chat(chat, user) do
      # What the merge did to the project's open tickets (`Forge.Merge.Watch`). Nothing moved when
      # the branch was already there.
      unless already do
        # Recorded so that an update step can say whose merge it brought in
        # (`Forge.Update`); a ticket's merge records `ticket.merged`.
        Forge.Events.append("chat.merged", {:user, user.id}, %{
          project_id: chat.project_id,
          job_id: chat.id,
          payload: %{"chat" => chat.id, "sha" => sha}
        })

        Forge.Merge.Watch.after_merge(chat.project_id, sha, %{"chat" => chat.id})
      end

      merged
    end
  end

  @doc """
  Merges a ticket conversation's whole branch into its ticket's branch, pressed by a member
  (`Forge.Conversations.merge_into_ticket/2`, `docs/design/own-workflow.md`): only while the ticket's
  switch is on, and the workflow at the new head is applied at once.
  """
  @spec merge_chat_into_ticket(Job.t(), User.t()) :: {:ok, map()} | {:error, term()}
  def merge_chat_into_ticket(%Job{kind: :chat} = chat, %User{} = user) do
    with :ok <- allow(chat, user, :use), do: Conversations.merge_into_ticket(chat, user)
  end

  ## Project settings — the admin's, not the member's

  @doc "Sets the project's default model."
  @spec set_model(Project.t(), User.t(), String.t() | nil) ::
          {:ok, Project.t()} | {:error, term()}
  def set_model(%Project{} = project, %User{} = user, model),
    do: set_defaults(project, user, %{model: model})

  @doc "Sets the project's default effort."
  @spec set_effort(Project.t(), User.t(), String.t() | nil) ::
          {:ok, Project.t()} | {:error, term()}
  def set_effort(%Project{} = project, %User{} = user, effort),
    do: set_defaults(project, user, %{effort: effort})

  @doc """
  Sets the project's default model and effort in one write, or neither — project settings' one
  Save (`Forge.Projects.set_defaults/3`). A project admin's.
  """
  @spec set_defaults(Project.t(), User.t(), map()) :: {:ok, Project.t()} | {:error, term()}
  def set_defaults(%Project{} = project, %User{} = user, attrs) do
    with :ok <- allow(project, user, :manage), do: Projects.set_defaults(project, attrs, user)
  end

  @doc "Sets the project's default harness."
  @spec set_harness(Project.t(), User.t(), String.t()) :: {:ok, Project.t()} | {:error, term()}
  def set_harness(%Project{} = project, %User{} = user, harness) do
    with :ok <- allow(project, user, :manage), do: Projects.set_harness(project, harness, user)
  end

  @doc "Sets Codex's default model for the project."
  @spec set_codex_model(Project.t(), User.t(), String.t() | nil) ::
          {:ok, Project.t()} | {:error, term()}
  def set_codex_model(%Project{} = project, %User{} = user, model) do
    with :ok <- allow(project, user, :manage),
         do: Projects.set_codex_model(project, model, user)
  end

  @doc "Sets Codex's default effort for the project."
  @spec set_codex_effort(Project.t(), User.t(), String.t() | nil) ::
          {:ok, Project.t()} | {:error, term()}
  def set_codex_effort(%Project{} = project, %User{} = user, effort) do
    with :ok <- allow(project, user, :manage),
         do: Projects.set_codex_effort(project, effort, user)
  end

  @doc """
  Sets one of the project's secrets: a new one, or a new version of the live one with that name.
  A project admin's (`docs/design/secrets.md` § What a secret is).
  """
  @spec set_secret(Project.t(), User.t(), term(), term()) ::
          {:ok, Forge.Secrets.Secret.t()} | {:error, term()}
  def set_secret(%Project{} = project, %User{} = user, name, value) do
    with :ok <- allow(project, user, :manage), do: Forge.Secrets.set(project, user, name, value)
  end

  @doc """
  Deletes one of the project's secrets, destroying its value. The id is the client's, so
  `Forge.Secrets.delete/3` resolves it within this project, as `revoke_token/3` does a token.
  """
  @spec delete_secret(Project.t(), User.t(), term()) ::
          {:ok, Forge.Secrets.Secret.t()} | {:error, term()}
  def delete_secret(%Project{} = project, %User{} = user, id) do
    with :ok <- allow(project, user, :manage), do: Forge.Secrets.delete(project, user, id)
  end

  @doc """
  Issues a project's token (`docs/design/tokens.md`): one secret for git, the JSON API and MCP. A
  project admin's, and the only place a project's token is made.

  `opts` are `Forge.Git.Tokens.issue/2`'s. The issuer is set here from the acting user, and a
  `:job_id` is dropped: a job's token is the engine's to mint, and what a caller proposed is the one
  thing nobody has verified. Takes a `%User{}` only, so **a token issues no token**. Logs
  `token.issued` with the token's id, name, areas, reach, git and expiry, never the secret.
  """
  @spec issue_token(Project.t(), User.t(), keyword()) ::
          {:ok, String.t(), Forge.Git.Token.t()} | {:error, term()}
  def issue_token(%Project{} = project, %User{} = user, opts) do
    opts = opts |> Keyword.delete(:job_id) |> Keyword.put(:issued_by_id, user.id)

    with :ok <- allow(project, user, :manage),
         {:ok, secret, token} <- Forge.Git.Tokens.issue(project, opts) do
      log_token("token.issued", user, project, token)
      {:ok, secret, token}
    end
  end

  @doc """
  Revokes one of the project's tokens.

  The token is resolved *within the project* and not by id alone. An id is the only thing the
  settings page sends, and a bare `Repo.get` would let any project's admin revoke any token on
  the node given its UUID.
  """
  @spec revoke_token(Project.t(), User.t(), String.t()) :: {:ok, term()} | {:error, term()}
  def revoke_token(%Project{} = project, %User{} = user, token_id) do
    with :ok <- allow(project, user, :manage),
         true <- Enum.any?(Forge.Git.Tokens.list(project), &(&1.id == token_id)),
         {:ok, token} <- Forge.Git.Tokens.revoke(token_id) do
      log_token("token.revoked", user, project, token)
      {:ok, token}
    else
      false -> {:error, :not_found}
      other -> other
    end
  end

  @doc """
  Issues the person's own token (`docs/design/tokens.md`): reaching every project they are in or
  chosen ones, with the areas and git they choose. Anyone's, for themselves alone — a node admin
  included, who sees no one else's — and **a token issues no token**: it takes a `%User{}` only.

  `opts` are `Forge.Git.Tokens.issue/2`'s; a `:job_id` is dropped and the issuer is the person.
  Chosen projects must be the person's own (`{:error, :project_not_yours}`). Logs `token.issued`.
  """
  @spec issue_own_token(User.t(), keyword()) ::
          {:ok, String.t(), Forge.Git.Token.t()} | {:error, term()}
  def issue_own_token(%User{} = user, opts) do
    opts = opts |> Keyword.delete(:job_id) |> Keyword.put(:issued_by_id, user.id)

    with true <- User.active?(user) || {:error, :forbidden},
         {:ok, secret, token} <- Forge.Git.Tokens.issue(user, opts) do
      log_token("token.issued", user, nil, token)
      {:ok, secret, token}
    end
  end

  @doc """
  Revokes one of the person's own tokens, the row kept. Resolved **among the person's own**, so
  another's id, a project's token's and a job's are `{:error, :not_found}`.
  """
  @spec revoke_own_token(User.t(), String.t()) :: {:ok, Forge.Git.Token.t()} | {:error, term()}
  def revoke_own_token(%User{} = user, token_id) do
    with true <- Enum.any?(Forge.Git.Tokens.list(user), &(&1.id == token_id)),
         {:ok, token} <- Forge.Git.Tokens.revoke(token_id) do
      log_token("token.revoked", user, nil, token)
      {:ok, token}
    else
      false -> {:error, :not_found}
      other -> other
    end
  end

  ## Access: a job asks, a person grants (`docs/design/tokens.md` § A job's access)

  @doc """
  What `request_access` does, for a job's own token: records the request (`Forge.Grants.request/2`,
  replacing an open one) and **ends the run** so that the job waits for a person — a workflow job is
  sent the `cancel` the worker hibernates on, a conversation the `interrupt` that ends its turn. The
  platform's rule decides the outcome of the run's report and not the race (`Jobs.interrupted_status/1`).
  Only a job that is running may ask; a person's or a project's token has no such tool.
  """
  @spec request_access(Token.t(), map()) ::
          {:ok, Forge.Grants.Request.t()} | {:error, term()}
  def request_access(%Token{job_id: job_id} = token, attrs) when is_binary(job_id) do
    with :ok <- Guard.area(token, :job),
         %Job{status: :running} = job <- Repo.get(Job, job_id) || {:error, :not_found},
         {:ok, request, _replaced} <- Grants.request(job, attrs) do
      stop_for_access(job)
      Events.notify_changed(job)
      Events.notify_queue(job.project_id)
      {:ok, request}
    else
      %Job{} -> {:error, :not_running}
      {:error, _reason} = error -> error
    end
  end

  def request_access(%Token{}, _attrs), do: {:error, {:forbidden, :job}}

  defp stop_for_access(%Job{kind: :chat} = chat), do: Conversations.stop(chat)

  defp stop_for_access(%Job{worker_id: worker_id} = job) when is_binary(worker_id) do
    Forge.Workers.push(worker_id, {:cancel, job.id, :access_requested})
    :ok
  end

  defp stop_for_access(%Job{}), do: :ok

  @doc """
  Grants a job or conversation access as `user`, from a request or unasked (`Forge.Grants.grant/4`):
  anyone who is a member of the job's project, for what they may do themselves — nothing here asks
  more of the person than what `validate/3` holds them to. A grant made while a request is open
  decides it. A parked job resumes, and a conversation is told the decision as a message.

  Takes a `%User{}` only: **no token reaches it**, as none issues a token.
  """
  @spec grant_access(Job.t(), User.t(), map(), keyword()) ::
          {:ok, Forge.Grants.Grant.t()} | {:error, term()}
  def grant_access(%Job{} = job, %User{} = user, params, opts \\ []) do
    with :ok <- allow(Projects.get!(job.project_id), user, :use, :baseline),
         {:ok, grant, request, _replaced} <- Grants.grant(job, user, params, opts) do
      decided(job, user, grant, request)
      {:ok, grant}
    end
  end

  @doc """
  Refuses the job's open request `request_id` with a word for the job. The job holds what it did
  before and resumes, told the comment. `%User{}` only.
  """
  @spec refuse_access(Job.t(), User.t(), String.t(), String.t() | nil) ::
          {:ok, Forge.Grants.Request.t()} | {:error, term()}
  def refuse_access(%Job{} = job, %User{} = user, request_id, comment) do
    with :ok <- allow(Projects.get!(job.project_id), user, :use, :baseline),
         {:ok, request} <- Grants.refuse(job, user, request_id, comment) do
      decided(job, user, nil, request)
      {:ok, request}
    end
  end

  @doc """
  Withdraws the grant in force at once: **the person who granted it, or an admin of the job's
  project** — nobody else. The next use is refused. `%User{}` only.

  **The granter needs no standing in the job's project**: one who has since left it still lends
  their authority in the projects the grant reaches, and must be able to take it back.
  """
  @spec withdraw_access(Job.t(), User.t()) :: {:ok, Forge.Grants.Grant.t()} | {:error, term()}
  def withdraw_access(%Job{} = job, %User{} = user) do
    project = Projects.get!(job.project_id)

    with %Forge.Grants.Grant{} = grant <- Grants.in_force(job) || {:error, :not_found},
         :ok <- withdrawable(project, user, grant),
         {:ok, grant} <- Grants.withdraw(job, user, grant.id) do
      Events.notify_changed(job)
      {:ok, grant}
    end
  end

  defp withdrawable(_project, %User{id: id}, %Forge.Grants.Grant{granter_id: id}), do: :ok
  defp withdrawable(project, %User{} = user, _grant), do: allow(project, user, :manage, :baseline)

  # What follows a decision: a parked job resumes (unless a question still holds it), a conversation
  # is told, and every page that draws the job or a queue is told.
  defp decided(%Job{kind: :chat} = chat, user, grant, request) do
    if request, do: tell_chat(chat, user, grant, request)
    Events.notify_changed(chat)
    Events.notify_queue(chat.project_id)
  end

  defp decided(%Job{} = job, _user, _grant, request) do
    job = Repo.get!(Job, job.id)
    if request, do: Jobs.resume_unblocked(job, access: request.id)
    Events.notify_changed(job)
    Events.notify_queue(job.project_id)
  end

  # A chat has no platform-authored message, so the decision goes in as the decider's own, saying
  # what it is: the agent's next turn starts on it.
  defp tell_chat(chat, user, grant, request) do
    project = Projects.get!(chat.project_id)
    comment = if request.comment, do: "\n\nThey added, as data: #{request.comment}", else: ""

    text =
      case request.status do
        :granted ->
          "[Access] #{user.email} granted your request. You now hold: " <>
            "#{Grants.Words.held(project.name, Grants.in_force(chat) || grant)}.#{comment}"

        _refused ->
          "[Access] #{user.email} refused your request, so you hold what you did before.#{comment}"
      end

    case Conversations.send(chat, text, actor: {:user, user.id}) do
      {:ok, _event} ->
        :ok

      # The decision stands (it is recorded and the page shows it); only the chat's telling failed,
      # and a conversation that has ended is the one that cannot be told.
      {:error, reason} ->
        Logger.warning(
          "chat #{chat.id}: could not be told of its access decision: #{inspect(reason)}"
        )
    end
  end

  # What was granted and to whom, by id and name; the secret is not in the token row and so cannot
  # be here. A project's token's event is the project's; a person's is the person's alone.
  defp log_token(type, %User{id: user_id}, project, token) do
    token = Repo.preload(token, [:chosen_projects, :chosen_tickets])

    Events.append(type, {:user, user_id}, %{
      project_id: project && project.id,
      payload: %{
        "token_id" => token.id,
        "name" => token.name,
        "owner" => if(token.owner_id, do: "person", else: "project"),
        "git" => to_string(token.git_access),
        "areas" =>
          Map.new(Areas.areas(), &{to_string(&1), to_string(Areas.level(token.areas, &1))}),
        "register_projects" => token.register_projects,
        "reach" => to_string(token.reach),
        "projects" => Enum.map(token.chosen_projects, & &1.project_id),
        "tickets" => Enum.map(token.chosen_tickets, & &1.ticket_id),
        "expires_at" => token.expires_at && DateTime.to_iso8601(token.expires_at)
      }
    })
  end

  @doc """
  Registers a project named `name` with the person as its admin (`POST /api/v1/projects`). A
  person's own act, or their token's holding **Register projects** — offered only to a person's
  token that reaches every project. A project's token is refused (`{:error, {:forbidden,
  :register_projects}}`), as is a person's without it.
  """
  @spec register_project(User.t() | Token.t(), String.t() | nil, String.t()) ::
          {:ok, Project.t()} | {:error, term()}
  def register_project(%User{} = user, name, default_branch),
    do: Projects.register_named(name, default_branch, user)

  def register_project(%Token{} = token, name, default_branch) do
    with :ok <- Guard.area(token, :register_projects),
         {:ok, user} <- person_of(token) do
      Projects.register_named(name, default_branch, user)
    end
  end

  @doc """
  Withdraws a file of a ticket: every version of `file`, or the one `which` names (`:all` or a
  version number), with an optional `reason` (`docs/design/attachments.md` § Withdrawing). A
  person's act, or their token's holding Documents *write* and reaching the ticket: the rule —
  the attacher or an admin of the project — is `Forge.Attachments.withdraw/6`'s and is applied to
  **the person**, so a file the person attached by any door is theirs and one a project's token
  attached is an admin's. A project's token is refused. The event names the person via the token.

  `{:ok, rows}`, `{:error, :forbidden}` or `{:error, :not_found}`.
  """
  @spec withdraw(
          Ticket.t(),
          User.t() | Token.t(),
          String.t(),
          pos_integer() | :all,
          String.t() | nil
        ) :: {:ok, [Forge.Attachments.Attachment.t()]} | {:error, term()}
  def withdraw(%Ticket{} = ticket, actor, file, which, reason) do
    with :ok <- allow(ticket, actor, :use, {:documents, :write}),
         {:ok, user} <- person_of(actor) do
      Attachments.withdraw(
        {:ticket, ticket.id},
        user,
        Attachments.artifact_name(file),
        which,
        reason,
        Actor.of(actor)
      )
    end
  end

  @doc """
  Accepts a ticket proposal, admitting it as a ticket.

  Unlike every other operation here it does not return the ticket it was about — it returns the
  ticket it *made*, which is a different one. A proposal belongs to the job that wrote it rather
  than to a ticket, and a project chat's proposal has no ticket anywhere near it.
  """
  @spec accept_proposal(String.t(), actor(), String.t() | nil, String.t() | nil, keyword()) ::
          {:ok, Ticket.t()} | {:error, term()}
  def accept_proposal(version_id, actor, comment \\ nil, ticket_type \\ nil, opts \\ []) do
    # As `admit/3`, start or hold is the person's to say and nothing is written without it. A
    # proposal that is not there is still `:not_found` whatever else was left out, so it is the
    # one case that is not asked.
    {files, opts} = Keyword.split(opts, [:attachments])

    with :ok <- allow_proposal(version_id, actor),
         :ok <-
           if(Proposals.get(version_id), do: proposal_start_or_hold(Map.new(opts)), else: :ok),
         {:ok, opts} <- proposal_sorting(opts),
         {:ok, %Ticket{} = ticket} <-
           attach(
             files,
             actor,
             :ticket,
             {:new, proposal_project(version_id)},
             {:version, &ticket_version/1},
             fn -> Proposals.accept(version_id, Actor.of(actor), comment, ticket_type, opts) end
           ) do
      # Both: the ticket the proposal came out of has a page that lists it, and the ticket it
      # became has one of its own that nobody is looking at yet.
      notify_origin(version_id)
      notify(ticket)
    end
  end

  # `:priority` and `:depends` given with the accept, checked as an admission's are; left out, the
  # proposal's own suggestions stand (`Forge.Proposals.accept/5`).
  defp proposal_sorting(opts) do
    with {:ok, sorted} <- sorting(Map.take(Map.new(opts), [:priority, :depends])) do
      {:ok, opts |> Keyword.drop([:priority, :depends]) |> Keyword.merge(Map.to_list(sorted))}
    end
  end

  @doc "Declines a ticket proposal. Recorded, so the next job does not propose it again."
  @spec decline_proposal(String.t(), actor(), String.t() | nil) ::
          {:ok, Forge.Proposals.Decision.t()} | {:error, term()}
  def decline_proposal(version_id, actor, comment \\ nil) do
    with :ok <- allow_proposal(version_id, actor),
         {:ok, decision} <- Proposals.decline(version_id, Actor.of(actor), comment) do
      notify_origin(version_id)
      {:ok, decision}
    end
  end

  @doc """
  Declines several proposals with one shared reason (`docs/design/ui.md` § Proposals), **refused
  whole**: every id is resolved and checked for the actor first — membership, as for one, and all
  of them in one project — and only then is anything written, in one transaction. One the actor
  may not decline, one in another project, or one that does not exist answers `:not_found` for
  the lot, as one alone would; one someone decided meanwhile answers `:already_decided` and rolls
  the others back.
  """
  @spec decline_proposals([String.t()], actor(), String.t() | nil) ::
          {:ok, [Forge.Proposals.Decision.t()]} | {:error, term()}
  def decline_proposals(version_ids, actor, reason \\ nil)
  def decline_proposals([], _actor, _reason), do: {:ok, []}

  def decline_proposals(version_ids, actor, reason) when is_list(version_ids) do
    with :ok <- allow_proposals(version_ids, actor),
         {:ok, decisions} <- Proposals.decline_all(version_ids, Actor.of(actor), reason) do
      Enum.each(version_ids, &notify_origin/1)
      {:ok, decisions}
    end
  end

  # Every one found, every one in the same project, and that project the actor's to use. Asked
  # before `decline_all/3` writes anything: a guard per write inside the loop would have declined
  # the first few and then refused.
  defp allow_proposals(version_ids, actor) do
    found = Enum.map(version_ids, &Proposals.get/1)

    with false <- Enum.any?(found, &is_nil/1),
         [project_id] <- found |> Enum.map(& &1.job.project_id) |> Enum.uniq(),
         :ok <- proposal_access(actor, Forge.Projects.get!(project_id)) do
      :ok
    else
      {:error, {:forbidden, _need}} = refusal -> refusal
      _missing_mixed_or_not_theirs -> {:error, :not_found}
    end
  end

  @doc """
  Reopens a declined proposal (`docs/design/ticket-proposals.md` § Deciding): anyone who may
  decline it may, through the same guard — a proposal in a project the actor is not in answers as
  one that does not exist. Only a declined one; anything else is `:not_declined`.
  """
  @spec reopen_proposal(String.t(), actor()) :: {:ok, term()} | {:error, term()}
  def reopen_proposal(version_id, actor) do
    with :ok <- allow_proposal(version_id, actor),
         {:ok, version} <- Proposals.reopen(version_id, Actor.of(actor)) do
      notify_origin(version_id)
      {:ok, version}
    end
  end

  # Every operation above resolves to a project the same way the objects do: a ticket carries
  # one, a proposal reaches one through the job that wrote it. There is no object here that
  # cannot answer, which is why the check is always the same few lines.
  #
  # A person is asked for the capability alone. **A token is asked for its area first, then its
  # reach, then the capability** (`Forge.Tokens.Guard.permit/4`): `{:error, {:forbidden, need}}`
  # for an area it does not hold, `{:error, :not_found}` for what it does not reach.
  defp allow(target, %User{} = user, capability), do: allow(target, user, capability, :baseline)

  defp allow(%Ticket{} = ticket, %Token{} = token, capability, need),
    do: Guard.permit(token, ticket, need, capability)

  defp allow(%Ticket{} = ticket, %User{} = user, capability, _need),
    do: allow(Tickets.project_of(ticket), user, capability, :baseline)

  defp allow(%Job{project_id: project_id}, %User{} = user, capability, _need),
    do: allow(Projects.get!(project_id), user, capability, :baseline)

  defp allow(%Project{} = project, %User{} = user, capability, _need) do
    scope = Scope.for_project(Scope.for_user(user), project)
    Access.ensure(scope, capability)
  end

  defp allow(%Project{} = project, %Token{} = token, capability, need),
    do: Guard.permit(token, project, need, capability)

  # The person a token is, for the operations only a person does (switching a schedule on, withdrawing
  # a file): a project's token is nobody and is refused.
  defp person_of(%User{} = user), do: {:ok, user}

  # A job's token with a grant is the person who granted it (`Guard.person_id/1`).
  defp person_of(%Token{} = token) do
    with id when is_binary(id) <- Guard.person_id(token),
         %User{} = user <- Repo.get(User, id),
         true <- User.active?(user) do
      {:ok, user}
    else
      _nobody -> {:error, :forbidden}
    end
  end

  defp proposal_project(version_id) do
    case Proposals.get(version_id) do
      %{job: %{project_id: project_id}} -> project_id
      _absent -> nil
    end
  end

  defp allow_proposal(version_id, actor) do
    case Proposals.get(version_id) do
      %{job: %{project_id: project_id}} when is_binary(project_id) ->
        project = Forge.Projects.get!(project_id)
        # `:not_found`, not `:forbidden`: a proposal in someone else's project has to answer the
        # same way as one that does not exist, or the refusal itself says it exists. A token
        # that lacks the area is told so: that is asked before anything is looked up.
        proposal_access(actor, project)

      _absent ->
        # Let the operation report it. It already says not_found, and duplicating that here
        # would mean two places deciding what a missing proposal looks like.
        :ok
    end
  end

  defp proposal_access(%User{} = user, project) do
    scope = Scope.for_project(Scope.for_user(user), project)
    if Access.can?(scope, :use), do: :ok, else: {:error, :not_found}
  end

  # Proposals are project-wide: a ticket token does not reach them, and answers as if there were none.
  defp proposal_access(%Token{} = token, project) do
    case Guard.permit(token, project, {:tickets, :write}, :use) do
      {:error, {:forbidden, _need}} = refusal -> refusal
      :ok -> :ok
      _unreached -> {:error, :not_found}
    end
  end

  @doc """
  Writes one key of a page's store as a person or a token (`docs/design/pages.md` § Who may write).
  `op` is `{:set, value}` or `:delete`; `opts[:counter]` is `:any` for a person's last-write-wins and
  **required** (an integer, or `nil` for a key expected to be absent) from a **project's** token,
  which never overwrites what it has not read — its write without one is
  `{:error, :counter_required}`. A person's token writes as the person via the token and needs no
  counter, as the person does not.

  A token needs Pages *write* (`{:error, {:forbidden, {:pages, :write}}}` without it, asked before
  anything is looked up) and must reach the page's ticket; a page in another project, or outside the
  token's reach, answers `{:error, :not_found}` and not `:forbidden`, so the answer does not say it
  exists. A project chat's page is reached by no token. A done or cancelled ticket and an ended chat
  refuse in `Forge.Pages`.
  """
  @spec write_page(Forge.Pages.Page.t(), actor(), String.t(), {:set, term()} | :delete, keyword()) ::
          {:ok, term()} | {:error, term()}
  def write_page(%Forge.Pages.Page{} = page, actor, key, op, opts \\ []) do
    with :ok <- allow_page(page, actor, {:pages, :write}),
         :ok <- counter_for(actor, opts) do
      writer = page_writer(actor)

      case op do
        {:set, value} -> Forge.Pages.put(page, key, value, writer, opts)
        :delete -> Forge.Pages.delete(page, key, writer, opts)
      end
    end
  end

  @doc """
  Switches outside addresses on or off for a person on a page, for them alone
  (`docs/design/pages.md`). Only a person who reaches the page: a token has no viewing to switch.
  """
  @spec set_page_outside(Forge.Pages.Page.t(), actor(), boolean(), keyword()) ::
          {:ok, boolean()} | {:error, term()}
  def set_page_outside(%Forge.Pages.Page{} = page, actor, on?, _opts \\ [])
      when is_boolean(on?) do
    with %User{id: user_id} <- actor || {:error, :forbidden},
         :ok <- allow_page(page, actor, :baseline) do
      Forge.Pages.set_outside(user_id, page, on?)
    else
      %Token{} -> {:error, :forbidden}
      {:error, _reason} = error -> error
    end
  end

  # A page outside the actor's reach is one that does not exist.
  defp allow_page(%Forge.Pages.Page{project_id: project_id}, %User{} = user, _need) do
    scope = Scope.for_project(Scope.for_user(user), Projects.get!(project_id))
    if Access.can?(scope, :use), do: :ok, else: {:error, :not_found}
  end

  defp allow_page(%Forge.Pages.Page{ticket_id: ticket_id}, %Token{} = token, need) do
    with :ok <- Guard.area(token, need),
         ticket_id when is_binary(ticket_id) <- ticket_id,
         :ok <- Guard.permit(token, Tickets.get!(ticket_id), need, :use) do
      :ok
    else
      {:error, {:forbidden, _need}} = refusal -> refusal
      _unreached -> {:error, :not_found}
    end
  end

  # Equivalent mutant: letting a project's token name `:any` changes nothing observable, because
  # the doors build `opts` from a request's `counter` field, which parses to an integer or nil and
  # never to `:any` (`ForgeWeb.PageData`), so the `!= :any` test never has `:any` to refuse.
  defp counter_for(%Token{} = token, opts) do
    cond do
      is_binary(Guard.person_id(token)) -> :ok
      Keyword.has_key?(opts, :counter) and opts[:counter] != :any -> :ok
      true -> {:error, :counter_required}
    end
  end

  defp counter_for(%User{}, _opts), do: :ok

  defp page_writer(%User{id: id}), do: {:user, id}

  defp page_writer(%Token{id: id} = token) do
    if is_binary(Guard.person_id(token)), do: Actor.of(token), else: {:token, id}
  end

  # A proposal's page is its origin ticket's, when it has one. A project chat's has none, and
  # nothing needs telling.
  defp notify_origin(version_id) do
    case Proposals.get(version_id) do
      %{job: %{ticket_id: ticket_id, project_id: project_id}} ->
        # A decision takes a proposal out of every member's queue, and a project chat's has no
        # ticket whose change would say so: the project's queue is told directly.
        Events.notify_queue(project_id)
        Events.notify_project(project_id)
        if is_binary(ticket_id), do: Events.notify(ticket_id), else: :ok

      _other ->
        :ok
    end
  end

  defp notify(%Ticket{id: id}) do
    ticket = Tickets.get!(id)
    Events.notify(ticket.id)
    {:ok, ticket}
  end
end
