defmodule Forge.Look.Setups.ModelUsage do
  @moduledoc """
  A run's tokens per model (ticket 120): a Claude job whose runs are the ones the workbench page drew
  (Opus with Haiku; Opus with a model in no class), a run with no tokens per model, a converted run
  and a run of a hostile, very long model name; a Codex job with one run; and the member's
  credential with runs today on several classes, a classless model and one with no models, for
  `/users/settings`. Made-up figures. Users: `member`. Paths: `claude`, `codex`, `settings`.
  """

  @behaviour Forge.Look.Setups

  import Forge.AccountsFixtures
  import Forge.ForgeFixtures

  @spec kinds(non_neg_integer(), non_neg_integer(), non_neg_integer(), non_neg_integer()) :: map()
  defp kinds(input, cache_write, cache_read, output),
    do: %{input: input, cache_write: cache_write, cache_read: cache_read, output: output}

  @impl true
  def build do
    member = user_fixture()
    project = project_fixture(%{name: Forge.Look.Setups.name("look-models")}) |> join!(member)
    ticket = ticket_fixture(%{project: project, title: "Persist the high score table"})
    credential = credential_fixture(member, %{name: "my-claude-login"})

    claude = job_fixture(%{ticket: ticket, harness: "claude_code"})
    codex = job_fixture(%{ticket: ticket, attempt: 2, harness: "codex"})
    started = DateTime.add(DateTime.utc_now(:second), -3_000, :second)

    runs = [
      # Opus with Haiku subagents.
      {kinds(41_200, 96_400, 3_812_000, 18_700),
       %{
         "claude-opus-5-5" =>
           kinds(41_200, 96_400, 3_812_000, 18_700) |> Map.put(:output, 12_000),
         "claude-haiku-5-5" => kinds(0, 0, 0, 6_700)
       }, 0},
      # Opus with a model in no class, and some calls no name accounts for.
      {kinds(60_000, 20_000, 2_000_000, 30_000),
       %{
         "claude-opus-5-5" => kinds(40_000, 20_000, 1_900_000, 22_000),
         "claude-nova-6" => kinds(10_000, 0, 50_000, 5_000)
       }, 1},
      # Recorded before models were kept: one line, as it always was.
      {kinds(12_000, 3_000, 700_000, 4_000), nil, 2},
      # A name that is hostile and far too long for a phone.
      {kinds(900, 0, 0, 300),
       %{
         ("<b>" <> String.duplicate("very-long-model-name-", 12) <> "</b>") =>
           kinds(900, 0, 0, 300)
       }, 3}
    ]

    for {tokens, models, n} <- runs do
      run!(claude,
        credential: credential,
        started_at: DateTime.add(started, n * 600, :second),
        finished_at: DateTime.add(started, n * 600 + 500, :second),
        tokens: tokens,
        models: models,
        usage: ForgeCore.Usage.weigh(tokens, models)
      )
    end

    run!(claude,
      started_at: DateTime.add(started, 2_700, :second),
      finished_at: DateTime.add(started, 2_750, :second),
      usage: 420_000
    )
    |> Ecto.Changeset.change(converted: true)
    |> Forge.Repo.update!()

    codex_tokens = kinds(80_000, 0, 120_000, 9_000)

    run!(codex,
      started_at: started,
      finished_at: DateTime.add(started, 400, :second),
      tokens: codex_tokens,
      models: %{"gpt-5-codex" => codex_tokens},
      usage: ForgeCore.Usage.weigh(codex_tokens)
    )

    # The credential's day: Opus, Sonnet and Haiku, a model in no class, and a run with none.
    chat = chat_fixture(%{project: project})

    for {tokens, models} <- [
          {kinds(200_000, 80_000, 9_000_000, 70_000),
           %{"claude-opus-5-5" => kinds(200_000, 80_000, 9_000_000, 70_000)}},
          {kinds(50_000, 10_000, 3_000_000, 40_000),
           %{"claude-sonnet-5-5" => kinds(50_000, 10_000, 3_000_000, 40_000)}},
          {kinds(300_000, 0, 600_000, 20_000),
           %{"claude-haiku-5-5" => kinds(300_000, 0, 600_000, 20_000)}},
          {kinds(8_000, 0, 20_000, 1_000), %{"claude-nova-6" => kinds(8_000, 0, 20_000, 1_000)}},
          {kinds(5_000, 0, 10_000, 500), nil}
        ] do
      run!(chat,
        credential: credential,
        tokens: tokens,
        models: models,
        usage: ForgeCore.Usage.weigh(tokens, models)
      )
    end

    %{
      users: %{"member" => member},
      paths: %{
        "claude" => "/tickets/#{project.name}/#{ticket.number}/jobs/#{claude.id}",
        "codex" => "/tickets/#{project.name}/#{ticket.number}/jobs/#{codex.id}",
        "settings" => "/users/settings"
      }
    }
  end
end
