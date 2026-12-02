defmodule Mix.Tasks.Forge.Token.List do
  @shortdoc "Lists a user's tokens: mix forge.token.list EMAIL"
  @moduledoc "Prints name, creation time, state and id of each of the person's tokens. The tokens themselves are not stored."

  use Mix.Task

  alias Forge.{Accounts, CLI}

  @impl true
  def run(args) do
    case args do
      [email] ->
        CLI.boot()
        user = Accounts.get_user_by_email(email) || CLI.fail("unknown user #{email}")

        for token <- Forge.Git.Tokens.list(user),
            do:
              Forge.CLI.shell().info(
                "#{token.name}\t#{token.inserted_at}\t#{Forge.Git.Tokens.state(token)}\t#{token.id}"
              )

      _ ->
        CLI.fail("usage: mix forge.token.list EMAIL")
    end
  end
end
