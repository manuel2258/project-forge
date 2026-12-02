defmodule Mix.Tasks.Forge.TokenTest do
  @moduledoc """
  The three host commands for a person's tokens (`docs/design/tokens.md` § Expiry, revoke, issue):
  `mix forge.token` makes what the user token it replaced could do, `.list` shows each token's
  state and `.revoke` keeps the row. The tasks run in this BEAM against the database, with their
  output captured by `Mix.Shell.Process`, so nothing here needs more than integration.
  """

  use Forge.DataCase, tier: :integration

  import Forge.AccountsFixtures

  alias Forge.Git.Tokens
  alias Forge.Tokens.Areas
  alias Mix.Tasks.Forge.Token
  alias Mix.Tasks.Forge.Token.{List, Revoke}

  setup do
    Process.put(:forge_shell, Mix.Shell.Process)
    %{user: user_fixture()}
  end

  test "makes the person's own token: every project, every area, Register projects, no git, no expiry",
       %{user: user} do
    Token.run([user.email, "--name", "laptop"])

    assert_received {:mix_shell, :info, [secret]}
    assert {:ok, token} = Tokens.authenticate(secret, :api)

    assert token.owner_id == user.id
    assert token.name == "laptop"
    assert token.reach == :every_project
    assert token.areas == Areas.all(:write)
    assert token.register_projects
    assert token.git_access == :none
    assert token.expires_at == nil
    assert token.issued_by_id == nil
  end

  test "lists a person's tokens with their state and revokes by name, keeping the row", %{
    user: user
  } do
    Token.run([user.email, "--name", "phone"])
    assert_received {:mix_shell, :info, [secret]}

    List.run([user.email])
    assert_received {:mix_shell, :info, [line]}
    assert line =~ "phone\t"
    assert line =~ "\tlive\t"

    Revoke.run([user.email, "phone"])
    assert_received {:mix_shell, :info, ["revoked 1 token(s)"]}
    assert :error = Tokens.authenticate(secret, :api)

    List.run([user.email])
    assert_received {:mix_shell, :info, [line]}
    assert line =~ "\trevoked\t"

    Revoke.run([user.email, "phone"])
    assert_received {:mix_shell, :info, ["revoked 0 token(s)"]}
  end

  test "revokes the named person's tokens and no one else's of the same name", %{user: user} do
    other = user_fixture()
    Token.run([user.email, "--name", "phone"])
    assert_received {:mix_shell, :info, [mine]}
    Token.run([other.email, "--name", "phone"])
    assert_received {:mix_shell, :info, [theirs]}

    Revoke.run([user.email, "phone"])
    assert_received {:mix_shell, :info, ["revoked 1 token(s)"]}

    assert :error = Tokens.authenticate(mine, :api)
    assert {:ok, _token} = Tokens.authenticate(theirs, :api)
  end
end
