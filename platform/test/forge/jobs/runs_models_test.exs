defmodule Forge.Jobs.RunsModelsTest do
  @moduledoc """
  A run's tokens per model (`job_runs.models`, ticket 120): what a worker's report is read as
  (`Forge.Jobs.Runs.figure/1`), where it is written, and how a credential's day is grouped by model
  class (`Forge.Credentials.detail_today/2`).
  """

  use Forge.DataCase, tier: :integration

  import Forge.AccountsFixtures
  import Forge.ForgeFixtures

  alias Ecto.Multi
  alias Forge.Credentials
  alias Forge.Jobs.{Run, Runs}

  defp opus(input), do: %{"input" => input, "output" => 5}

  describe "figure/1" do
    test "keeps what each named model used, by kind" do
      figure =
        Runs.figure(%{
          "usage" => 10,
          "tokens" => %{"input" => 9},
          "models" => %{"claude-opus-5-5" => %{"input" => 7, "output" => 2, "bogus" => 1}}
        })

      assert figure.models == %{
               "claude-opus-5-5" => %{input: 7, cache_write: 0, cache_read: 0, output: 2}
             }
    end

    test "leaves out a part with no tokens, a name that is empty or not a string, and an entry that is not a map" do
      figure =
        Runs.figure(%{
          "models" => %{
            "idle" => %{"input" => 0},
            "bad" => %{"input" => -4, "output" => "x"},
            "" => %{"input" => 5},
            "text" => "tokens",
            "real" => %{"input" => 1}
          }
        })

      assert Map.keys(figure.models) == ["real"]
    end

    test "is nil where the worker said nothing, or something that is not a map" do
      assert Runs.figure(%{"usage" => 5}).models == nil
      assert Runs.figure(nil).models == nil
      assert Runs.figure(%{"models" => ["opus"]}).models == nil
      assert Runs.figure(%{"models" => nil}).models == nil
    end

    test "is an empty map where the worker named no model" do
      assert Runs.figure(%{"models" => %{}}).models == %{}
    end
  end

  describe "where it is written" do
    test "closing a run sets its models with its tokens" do
      job = job_fixture()
      run = run!(job)

      figure =
        Runs.figure(%{
          "usage" => 9,
          "tokens" => %{"input" => 7},
          "models" => %{"opus" => opus(7)}
        })

      {:ok, _} =
        Multi.new() |> Runs.close(job.id, DateTime.utc_now(:second), figure) |> Repo.transaction()

      assert %{models: %{"opus" => %{"input" => 7, "output" => 5}}} = Repo.get!(Run, run.id)
    end

    test "a turn's running figure sets the models of the latest run" do
      job = job_fixture()
      run = run!(job)

      figure =
        Runs.figure(%{
          "usage" => 9,
          "tokens" => %{"input" => 7},
          "models" => %{"haiku" => opus(7)}
        })

      {:ok, _} = Multi.new() |> Runs.record(job.id, figure) |> Repo.transaction()
      assert %{models: %{"haiku" => _}} = Repo.get!(Run, run.id)

      # The next turn says the models as they stand then, and replaces them rather than adding.
      figure =
        Runs.figure(%{
          "usage" => 12,
          "tokens" => %{"input" => 9},
          "models" => %{"opus" => opus(9)}
        })

      {:ok, _} = Multi.new() |> Runs.record(job.id, figure) |> Repo.transaction()
      assert %{models: %{"opus" => %{"input" => 9}} = models} = Repo.get!(Run, run.id)
      assert Map.keys(models) == ["opus"]
    end

    # A part a swap already recorded when it answered the request is not reported again by the run
    # that ended with it, models included: they would be added to the tokens twice.
    test "a swap's netted report drops the models with the tokens it already counted" do
      job = job_fixture()

      {:ok, _event} =
        Forge.Events.append("job.credential_changed", :system, %{
          job_id: job.id,
          payload: %{"from" => "a", "to" => "b", "request" => "ref-1"}
        })

      harness = %{
        "credential_request" => "ref-1",
        "usage" => 5,
        "tokens" => %{"input" => 5},
        "models" => %{"opus" => %{"input" => 5}},
        "session_id" => "s"
      }

      assert {%{"session_id" => "s"} = netted, true} = Forge.Jobs.Swap.netted(job.id, harness)
      assert Map.keys(netted) |> Enum.sort() == ["credential_request", "session_id"]
    end
  end

  describe "detail_today/2 groups" do
    setup do
      user = user_fixture()
      credential = credential_fixture(user)
      job = job_fixture()
      {:ok, credential: credential, job: job}
    end

    defp tokens(input, output \\ 0),
      do: %{input: input, cache_write: 0, cache_read: 0, output: output}

    test "tokens by class, a model in no class by name, and what no name accounts for last", %{
      credential: credential,
      job: job
    } do
      # Opus 1,000 (300M units with the next run) and Haiku 40,000 (100M) input, a model in no class
      # (10M), and 500 input no name accounts for; the order is by weight.
      run!(job,
        credential: credential,
        tokens: tokens(41_600),
        models: %{
          "claude-opus-5-5" => tokens(1_000),
          "claude-haiku-5-5" => tokens(40_000),
          "claude-nova-6" => tokens(100)
        }
      )

      # A second run of the same classes adds to them; a run with none is all unrecorded.
      run!(job,
        credential: credential,
        tokens: tokens(2_000),
        models: %{"claude-opus-4-1" => tokens(2_000)}
      )

      run!(job, credential: credential, tokens: tokens(10_000, 10))
      # Converted from dollars: no tokens and no models, adds nothing.
      run!(job, credential: credential, tokens: nil)

      %{parts: parts} = Credentials.detail_today([credential.id])[credential.id]

      assert Enum.map(parts, & &1.group) ==
               [{:class, "opus"}, {:class, "haiku"}, {:model, "claude-nova-6"}, :unrecorded]

      by_group = Map.new(parts, &{&1.group, &1})
      assert by_group[{:class, "opus"}].tokens.input == 3_000
      assert by_group[{:class, "haiku"}].tokens.input == 40_000
      assert by_group[{:model, "claude-nova-6"}].tokens.input == 100
      # 500 left of the first run, and the whole of the third.
      assert by_group[:unrecorded].tokens == tokens(10_500, 10)
      assert by_group[:unrecorded].units == 10_500 * 100_000 + 10 * 500_000
    end

    test "another credential's runs are not in it", %{credential: credential, job: job} do
      other = credential_fixture(user_fixture())
      run!(job, credential: other, tokens: tokens(5), models: %{"opus" => tokens(5)})

      assert Credentials.detail_today([credential.id]) == %{}
    end
  end
end
