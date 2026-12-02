defmodule Mix.Tasks.Forge.Token do
  @shortdoc "Creates an API token: mix forge.token EMAIL --name NAME"
  @moduledoc """
  Prints a bearer token once: the person's own, reaching every project, writing all seven API areas
  with Register projects, git *nothing* and no expiry (`docs/design/tokens.md`).
  """

  use Mix.Task

  alias Forge.{Accounts, CLI}

  @impl true
  def run(args) do
    {opts, positional, _} = OptionParser.parse(args, strict: [name: :string])

    case positional do
      [email] ->
        CLI.boot()
        user = Accounts.get_user_by_email(email) || CLI.fail("unknown user #{email}")
        token = Forge.Git.Tokens.issue_for_host(user, Keyword.get(opts, :name, "cli"))
        Forge.CLI.shell().info(token)

      _ ->
        CLI.fail("usage: mix forge.token EMAIL --name NAME")
    end
  end
end
