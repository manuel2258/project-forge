defmodule Forge.Grants.GrantProject do
  @moduledoc "One project a grant that names projects reaches."

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "access_grant_projects" do
    belongs_to :grant, Forge.Grants.Grant
    belongs_to :project, Forge.Projects.Project
  end
end
