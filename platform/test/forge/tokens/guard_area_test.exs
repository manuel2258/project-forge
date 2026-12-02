defmodule Forge.Tokens.GuardAreaTest do
  @moduledoc """
  `Forge.Tokens.Guard.area/2` is pure: it reads the token's own fields and nothing else. Two of its
  clauses are behind other guards in the running system — `Tokens.authenticate/2` refuses a job's
  token before any request is built, and the changeset refuses Register projects outside *every
  project* — so a request never reaches them, and only a struct can show they hold.
  """

  use Forge.Case, tier: :unit

  alias Forge.Git.Token
  alias Forge.Tokens.{Areas, Guard}

  defp token(fields), do: struct!(Token, Keyword.merge([areas: Areas.all(:write)], fields))

  test "a job's token holds no area and not even the baseline, whatever its areas say" do
    job = token(job_id: "job")

    for need <- [:baseline, {:tickets, :read}, {:tickets, :write}, :register_projects] do
      assert {:error, {:forbidden, ^need}} = Guard.area(job, need)
    end

    # The control: the same areas on a token with no job.
    assert :ok = Guard.area(token([]), {:tickets, :write})
    assert :ok = Guard.area(token([]), :baseline)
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
