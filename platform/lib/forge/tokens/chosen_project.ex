defmodule Forge.Tokens.ChosenProject do
  @moduledoc "A project a token with `projects` reach names. The project is null once it is deleted."

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "token_projects" do
    belongs_to :token, Forge.Git.Token
    belongs_to :project, Forge.Projects.Project
  end
end
