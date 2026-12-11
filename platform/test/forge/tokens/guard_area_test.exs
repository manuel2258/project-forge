defmodule Forge.Tokens.GuardAreaTest do
  @moduledoc """
  `Forge.Tokens.Guard.area/2` is pure: it reads the token's own fields and nothing else. Two of its
  clauses are behind other guards in the running system — `Tokens.authenticate/2` refuses a
  command's token before any request is built, and the changeset refuses Register projects outside
  *every project* — so a request never reaches them, and only a struct can show they hold.
  """

  use Forge.Case, tier: :unit

  alias Forge.Git.Token
  alias Forge.Tokens.{Areas, Guard}

  defp token(fields), do: struct!(Token, Keyword.merge([areas: Areas.all(:write)], fields))

  defp job_token(kind, grant, areas \\ Areas.all(:write)) do
    token(job_id: "job", job: %Forge.Jobs.Job{id: "job", kind: kind}, grant: grant, areas: areas)
  end

  # A command has no MCP and no door but git, whatever its row says.
  test "a command's job token holds no area and not even the baseline" do
    command = job_token(:command, nil)

    for need <- [:baseline, :job, {:tickets, :read}, {:tickets, :write}, :register_projects] do
      assert {:error, {:forbidden, ^need}} = Guard.area(command, need)
    end

    # The control: the same areas on a token with no job.
    assert :ok = Guard.area(token([]), {:tickets, :write})
    assert :ok = Guard.area(token([]), :baseline)
  end

  # What its row says is not read: a job's areas are every area read until a grant says otherwise
  # (`docs/design/tokens.md` § A job's access), and the grant's are what then holds.
  test "a job's token reads every area before a grant, writes none, and holds what a grant says" do
    agent = job_token(:workflow, nil, Areas.all(:write))

    for area <- Areas.areas(), area != :decisions do
      assert :ok = Guard.area(agent, {area, :read})
      assert {:error, {:forbidden, {^area, :write}}} = Guard.area(agent, {area, :write})
    end

    assert :ok = Guard.area(agent, :baseline)
    assert :ok = Guard.area(agent, :job)
    assert {:error, {:forbidden, :register_projects}} = Guard.area(agent, :register_projects)

    granted = job_token(:chat, %Forge.Grants.Grant{areas: Areas.build(%{documents: :write})})
    assert :ok = Guard.area(granted, {:documents, :write})
    assert {:error, _} = Guard.area(granted, {:tickets, :read})
  end

  test "a job's token that reaches the guard unloaded raises rather than being guessed at" do
    assert_raise ArgumentError, ~r/without its job loaded/, fn ->
      Guard.area(token(job_id: "job"), :baseline)
    end

    assert_raise ArgumentError, ~r/without its grant loaded/, fn ->
      Guard.area(token(job_id: "job", job: %Forge.Jobs.Job{kind: :workflow}), {:tickets, :read})
    end
  end

  test "Register projects is a person's token that reaches every project and chose it" do
    person = [owner_id: "user", register_projects: true]

    assert :ok = Guard.area(token(person ++ [reach: :every_project]), :register_projects)

    for fields <- [
          person ++ [reach: :projects],
          person ++ [reach: :tickets],
          [owner_id: "user", reach: :every_project, register_projects: false],
          [owner_id: nil, reach: :project, register_projects: true],
          [owner_id: nil, reach: :every_project, register_projects: true]
        ] do
      assert {:error, {:forbidden, :register_projects}} =
               Guard.area(token(fields), :register_projects)
    end
  end
end
