defmodule Mix.Tasks.Forge.Token.Revoke do
  @shortdoc "Revokes a user's tokens by name: mix forge.token.revoke EMAIL NAME"
  @moduledoc "Revokes every token of the user with that name, keeping the rows. Requests with them stop working at once."

  use Mix.Task

  alias Forge.{Accounts, CLI}

  @impl true
  def run(args) do
    case args do
      [email, name] ->
        CLI.boot()
        user = Accounts.get_user_by_email(email) || CLI.fail("unknown user #{email}")

        Forge.CLI.shell().info(
          "revoked #{Forge.Git.Tokens.revoke_owned_by_name(user, name)} token(s)"
        )

      _ ->
        CLI.fail("usage: mix forge.token.revoke EMAIL NAME")
    end
  end
end
