defmodule ForgeWeb.TokenRoutes do
  @moduledoc """
  What a **token** needs at each `/api/v1` route (`docs/design/tokens.md` § The route table): the
  suite's independent expectation of the guard, written by hand and read by nothing in `lib`.

  Each route maps to `%{need: need, person: boolean, whole_project: boolean}`:

  - `need` is `{area, :read | :write}` (write includes read), `:baseline` (every token has it) or
    `:register_projects`;
  - `person: true` — a person's token only: a project's is refused whatever it holds (the queue, a
    schedule's switch, a withdrawal, registering a project);
  - `whole_project: true` — a thing about a project as a whole (opening a ticket, proposals,
    milestones, schedules): a ticket token does not reach it and it answers as if it did not exist.

  `ForgeWeb.AuthorizationInventoryTest` fails on a route missing from here, and
  `ForgeWeb.Api.TokenAreasTest` drives every entry against a token that must be refused, one that
  holds exactly the need, and a token of every reach. `ForgeWeb.McpTest` holds each MCP tool's need
  equal to its twin's entry.
  """

  @doc "Every `/api/v1` route and what it needs."
  @spec all() :: %{{atom(), String.t()} => map()}
  def all do
    %{
      {:get, "/api/v1/me"} => route(:baseline),
      {:get, "/api/v1/queue"} => route({:tickets, :read}, person: true),
      {:get, "/api/v1/projects"} => route(:baseline),
      {:post, "/api/v1/projects"} => route(:register_projects, person: true),
      {:delete, "/api/v1/tickets/:project/:number/attachments/:file"} =>
        route({:documents, :write}, person: true),
      {:delete, "/api/v1/tickets/:project/:number/attachments/:file/:version"} =>
        route({:documents, :write}, person: true),
      {:get, "/api/v1/tickets"} => route(:baseline),
      {:get, "/api/v1/projects/:project"} => route(:baseline),
      {:post, "/api/v1/projects/:project/tickets"} =>
        route({:tickets, :write}, whole_project: true),
      {:get, "/api/v1/tickets/:project/:number"} => route({:tickets, :read}),
      {:get, "/api/v1/tickets/:project/:number/events"} => route({:tickets, :read}),
      {:get, "/api/v1/tickets/:project/:number/review"} => route({:tickets, :read}),
      {:get, "/api/v1/tickets/:project/:number/jobs/:job_id"} => route({:tickets, :read}),
      {:get, "/api/v1/tickets/:project/:number/jobs/:job_id/log"} => route({:tickets, :read}),
      {:get, "/api/v1/tickets/:project/:number/builds"} => route({:builds, :read}),
      {:get, "/api/v1/tickets/:project/:number/builds/:job_id/folder"} => route({:builds, :read}),
      {:get, "/api/v1/tickets/:project/:number/builds/:job_id/file"} => route({:builds, :read}),
      {:get, "/api/v1/tickets/:project/:number/builds/:job_id/download"} =>
        route({:builds, :read}),
      {:get, "/api/v1/tickets/:project/:number/artifacts"} => route({:documents, :read}),
      {:get, "/api/v1/tickets/:project/:number/artifacts/:name"} => route({:documents, :read}),
      {:get, "/api/v1/tickets/:project/:number/artifacts/:name/:version/raw"} =>
        route({:documents, :read}),
      {:post, "/api/v1/tickets/:project/:number/artifacts/:name"} => route({:documents, :write}),
      {:get, "/api/v1/tickets/:project/:number/pages"} => route({:pages, :read}),
      {:get, "/api/v1/tickets/:project/:number/pages/:name/data"} => route({:pages, :read}),
      {:get, "/api/v1/tickets/:project/:number/pages/:name/data/:key"} => route({:pages, :read}),
      {:put, "/api/v1/tickets/:project/:number/pages/:name/data/:key"} => route({:pages, :write}),
      {:delete, "/api/v1/tickets/:project/:number/pages/:name/data/:key"} =>
        route({:pages, :write}),
      {:post, "/api/v1/tickets/:project/:number/answers"} => route({:decisions, :write}),
      {:post, "/api/v1/tickets/:project/:number/approve"} => route({:decisions, :write}),
      {:post, "/api/v1/tickets/:project/:number/transition"} => route({:decisions, :write}),
      {:post, "/api/v1/tickets/:project/:number/retry"} => route({:tickets, :write}),
      {:post, "/api/v1/tickets/:project/:number/jobs/:job_id/extend"} =>
        route({:tickets, :write}),
      {:post, "/api/v1/tickets/:project/:number/cancel"} => route({:tickets, :write}),
      {:post, "/api/v1/tickets/:project/:number/restore"} => route({:tickets, :write}),
      {:post, "/api/v1/tickets/:project/:number/unpack"} => route({:tickets, :write}),
      {:post, "/api/v1/tickets/:project/:number/hold"} => route({:tickets, :write}),
      {:post, "/api/v1/tickets/:project/:number/release"} => route({:tickets, :write}),
      {:post, "/api/v1/tickets/:project/:number/stop"} => route({:tickets, :write}),
      {:post, "/api/v1/tickets/:project/:number/take-over"} => route({:tickets, :write}),
      # Tickets write; a body naming another `to` also needs Decisions write, asked by
      # `Operator.hand_back/3` (a transition by another name) and tested in `token_areas_test.exs`.
      {:post, "/api/v1/tickets/:project/:number/hand-back"} => route({:tickets, :write}),
      {:post, "/api/v1/tickets/:project/:number/keep-work"} => route({:tickets, :write}),
      {:post, "/api/v1/tickets/:project/:number/clear-warm-build"} => route({:builds, :write}),
      # A person's own act: a project's token is refused here, and a job's by the operation.
      {:post, "/api/v1/tickets/:project/:number/workflow-edits"} =>
        route({:tickets, :write}, person: true),
      {:post, "/api/v1/tickets/:project/:number/title"} => route({:tickets, :write}),
      {:post, "/api/v1/tickets/:project/:number/milestone"} => route({:tickets, :write}),
      {:post, "/api/v1/tickets/:project/:number/move"} => route({:tickets, :write}),
      {:post, "/api/v1/tickets/:project/:number/priority"} => route({:tickets, :write}),
      {:post, "/api/v1/tickets/:project/:number/dependencies"} => route({:tickets, :write}),
      {:delete, "/api/v1/tickets/:project/:number/dependencies/:on"} => route({:tickets, :write}),
      {:get, "/api/v1/projects/:project/milestones"} =>
        route({:milestones, :read}, whole_project: true),
      {:post, "/api/v1/projects/:project/milestones"} =>
        route({:milestones, :write}, whole_project: true),
      {:post, "/api/v1/projects/:project/milestones/:id"} =>
        route({:milestones, :write}, whole_project: true),
      {:post, "/api/v1/projects/:project/milestones/:id/current"} =>
        route({:milestones, :write}, whole_project: true),
      {:post, "/api/v1/projects/:project/milestones/:id/close"} =>
        route({:milestones, :write}, whole_project: true),
      {:post, "/api/v1/projects/:project/milestones/:id/reopen"} =>
        route({:milestones, :write}, whole_project: true),
      {:post, "/api/v1/projects/:project/milestones/:id/move"} =>
        route({:milestones, :write}, whole_project: true),
      {:get, "/api/v1/projects/:project/schedules"} =>
        route({:schedules, :read}, whole_project: true),
      {:post, "/api/v1/projects/:project/schedules/on"} =>
        route({:schedules, :write}, person: true, whole_project: true),
      {:post, "/api/v1/projects/:project/schedules/off"} =>
        route({:schedules, :write}, person: true, whole_project: true),
      {:post, "/api/v1/projects/:project/schedules/dismiss"} =>
        route({:schedules, :write}, whole_project: true),
      {:get, "/api/v1/projects/:project/proposals"} =>
        route({:tickets, :read}, whole_project: true),
      {:post, "/api/v1/proposals/:version_id/accept"} =>
        route({:tickets, :write}, whole_project: true),
      {:post, "/api/v1/proposals/:version_id/decline"} =>
        route({:tickets, :write}, whole_project: true)
    }
  end

  defp route(need, flags \\ []) do
    %{
      need: need,
      person: Keyword.get(flags, :person, false),
      whole_project: Keyword.get(flags, :whole_project, false)
    }
  end
end
