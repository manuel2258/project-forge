defmodule Forge.Look.Setups.Changes do
  @moduledoc """
  A ticket's Changes view (`docs/design/ui.md` § Changes): `review` is in review with a
  changeset of three files, a `presentation.md` that quotes two of them and shows a screenshot, a
  `commit-message`, an approved refinement, a plan with an answered question, and
  its approval into `merged` waiting (`19d`, `19e`, `19g`, `18b`, `18f`); `wip` is implementing,
  with commits on its branch and no presentation yet (`19f`).

  The review's changeset also holds what reading a change file by file has to show: a C# and a Visual
  Basic file (coloured by the browser), three C# files with carriage returns (`Forge.Look.CrlfFiles`: one
  added, one changed, one with a lone CR in a line), a Latin-1 source file (drawn with U+FFFD and a note), and a
  6,000-line table past the bound on a patch drawn in place (a row that links to its whole file).

  Users: `member`. Paths: `review`, `files`, `commits`, `whole`, `whole_diff`, `whole_cr`, `big_diff`, `docs`, `wip`. The project is made by
  `Forge.Look.Setups.Decision`'s helper, and commits through plumbing by
  `Forge.ProjectFixtures.commit_files!/3`.
  """

  @behaviour Forge.Look.Setups

  import Forge.AccountsFixtures
  import Forge.MergeFixtures
  import Forge.ProjectFixtures, only: [commit_files!: 3]

  alias Forge.{Artifacts, Operator, Projects, Storage, Tickets}
  alias Forge.Look.CrlfFiles
  alias Forge.Look.Setups.Decision

  @workflow Path.expand("../../../../../core/test/fixtures/workflow_example.yml", __DIR__)
  @external_resource @workflow

  @icon Path.expand("../../../../priv/static/images/icon-192.png", __DIR__)
  @external_resource @icon

  @settings_before """
  defmodule Game.Settings do
    @moduledoc "What a player has chosen, saved with the game."

    @derive Jason.Encoder

    # Every field has a default, so a save written before a field existed still loads.
    #
    # The struct is the save file's shape: nothing else is written.
    #
    # Reading a save is `load/1`; writing one is `save/1`.

    defstruct difficulty: :normal,
              music: true

    def load(map), do: struct(__MODULE__, map)
    def save(settings), do: Map.from_struct(settings)
  end
  """

  @settings_after """
  defmodule Game.Settings do
    @moduledoc "What a player has chosen, saved with the game."

    @derive Jason.Encoder

    # Every field has a default, so a save written before a field existed still loads.
    #
    # The struct is the save file's shape: nothing else is written.
    #
    # Reading a save is `load/1`; writing one is `save/1`.

    defstruct difficulty: :normal,
              music: true,
              sound: true

    def toggle_sound(%__MODULE__{} = s),
      do: %{s | sound: !s.sound}

    def load(map), do: struct(__MODULE__, map)
    def save(settings), do: Map.from_struct(settings)
  end
  """

  @audio_before """
  defmodule Game.Audio do
    @moduledoc "Every sound the game makes goes through here."

    # The mixer is started once, when the game boots, and every effect after that is a call to
    # `play/1` with the effect's name. Music is an effect like any other: it loops.
    #
    # Nothing outside this module talks to the mixer.
    #
    # The names are the files under priv/sounds, without the extension.
    #
    # A name that is not a file is a no-op, logged once.
    #
    # Volume is the mixer's; this module never sets it.

    alias Game.Settings

    def init, do: Mixer.start()

    def play(name) do
      Mixer.play(name)
    end

    def stop, do: Mixer.stop()
  end
  """

  @audio_after """
  defmodule Game.Audio do
    @moduledoc "Every sound the game makes goes through here."

    # The mixer is started once, when the game boots, and every effect after that is a call to
    # `play/1` with the effect's name. Music is an effect like any other: it loops.
    #
    # Nothing outside this module talks to the mixer.
    #
    # The names are the files under priv/sounds, without the extension.
    #
    # A name that is not a file is a no-op, logged once.
    #
    # Volume is the mixer's; this module never sets it.

    alias Game.Settings

    def init do
      Mixer.start()
      Mixer.mute(!Settings.get(:sound))
    end

    def play(name) do
      if Settings.get(:sound) do
        Mixer.play(name)
      end
    end

    def stop, do: Mixer.stop()
  end
  """

  @test """
  defmodule Game.SettingsTest do
    use ExUnit.Case, async: true

    test "sound is on by default", do: assert(%Game.Settings{}.sound)
    test "an old save loads with sound on", do: assert(Game.Settings.load(%{}).sound)
    test "toggling flips it", do: refute(Game.Settings.toggle_sound(%Game.Settings{}).sound)
    test "it is saved", do: assert(Game.Settings.save(%Game.Settings{}).sound)
  end
  """

  @csharp """
  using System;
  using System.Collections.Generic;

  namespace Game
  {
      /// <summary>The high score table.</summary>
      public sealed class Scores
      {
          private readonly List<int> _points = new();

          // Highest first; "ties" keep the order they were set in.
          public IReadOnlyList<int> Top(int limit = 10)
          {
              var sorted = new List<int>(_points);
              sorted.Sort((a, b) => b.CompareTo(a));
              return sorted.GetRange(0, Math.Min(limit, sorted.Count));
          }
      }
  }
  """

  @vb """
  Imports System.Collections.Generic

  ' The score board of the old front end.
  Public Class Form1
      Private ReadOnly points As New List(Of Integer)()

      Private Sub Button1_Click(sender As Object, e As EventArgs) Handles Button1.Click
          Dim best As Integer = 0
          For Each p In points
              If p > best Then best = p
          Next
          Label1.Text = "Best: " & best.ToString()
      End Sub
  End Class
  """

  @presentation """
  ---
  outcome: done
  ---
  # A sound switch in settings, saved with the game

  Settings gains a `sound` field next to `music`, on by default, so old saves load with sound
  on. `lib/game/settings.ex:12-17`

  Every effect goes through `Audio.play/1`, so the switch is checked in one place. Starting the
  mixer muted covers music that is already playing. `lib/game/audio.ex:17-26`

  The settings screen gets a row under Music, wired to `Settings.toggle_sound/1`.

  ![the settings screen, with the new row](screenshots/settings.png)

  ## How it was checked

  4 new tests in `test/game/settings_test.exs`; `bin/check --fast` passed in 21s.

  ## Worth a look

  The switch is read once at boot by the mixer, so it takes effect on the next sound, not
  mid-sound.
  """

  @impl true
  def build do
    member = user_fixture()
    project = Decision.project!("look-changes", File.read!(@workflow), member)
    repo = Projects.repo_path(project)

    # A Git LFS file the change will rework: a pointer at a path `.gitattributes` sends through the
    # filter, built here and never held by forge's own tree.
    commit_files!(repo, "main", %{
      "lib/game/settings.ex" => @settings_before,
      "lib/game/audio.ex" => @audio_before,
      ".gitattributes" => Forge.LfsFixtures.attributes("*.ogg"),
      "assets/audio/boom.ogg" => pointer(2_411_724),
      "src/Edit.cs" => CrlfFiles.bytes(:before)
    })

    review = review!(project, member)
    wip = wip!(project, member)
    base = "/tickets/#{project.name}/#{review.number}"

    whole =
      URI.encode_query(
        tab: "changes",
        sub: "files",
        file: "lib/game/audio.ex",
        lines: "17-26",
        para: "para-0-2"
      )

    %{
      users: %{"member" => member},
      paths: %{
        "review" => base <> "?tab=changes",
        "files" => base <> "?tab=changes&sub=files",
        "commits" => base <> "?tab=changes&sub=commits",
        "whole" => base <> "?" <> whole,
        "whole_diff" => base <> "?tab=changes&sub=files&file=lib/game/audio.ex&side=diff",
        "big_diff" => base <> "?tab=changes&sub=files&file=data/table.csv&side=diff",
        "whole_cr" => base <> "?tab=changes&sub=files&file=src/Cr.cs&side=file",
        "docs" => base <> "?tab=docs",
        "wip" => "/tickets/#{project.name}/#{wip.number}?tab=changes"
      }
    }
  end

  defp pointer(size),
    do: Forge.LfsFixtures.pointer_text(Forge.LfsFixtures.oid("look #{size}"), size)

  defp review!(project, member) do
    {:ok, ticket} =
      Tickets.admit(project, %{title: "Sound toggle in settings"}, {:user, member.id})

    repo = Projects.repo_path(project)
    commit_files!(repo, ticket.branch, %{"lib/game/settings.ex" => @settings_after})

    sha =
      commit_files!(repo, ticket.branch, %{
        "lib/game/audio.ex" => @audio_after,
        "test/game/settings_test.exs" => @test,
        "src/Scores.cs" => @csharp,
        "src/Form1.vb" => @vb,
        "src/Crlf.cs" => CrlfFiles.bytes(:added),
        "src/Edit.cs" => CrlfFiles.bytes(:after),
        "src/Cr.cs" => CrlfFiles.bytes(:cr),
        "legacy/latin1.ex" => "defmodule Caf" <> <<0xE9>> <> " do\n  def ok, do: :ok\nend\n",
        "data/table.csv" =>
          Enum.map_join(1..6_000, "\n", &"#{&1},player #{&1},#{&1 * 7}") <> "\n",
        "assets/audio/boom.ogg" => pointer(3_145_728),
        "assets/audio/theme.ogg" => pointer(14_680_064)
      })

    {:ok, refinement} =
      Artifacts.record_version(ticket.id, "refinement.md", :document, :system, %{
        content: """
        ---
        outcome: done
        ---
        # Sound toggle in settings

        A player can turn sound effects off without muting music, and the choice survives a
        restart.
        """
      })

    approved!(refinement, member)

    {:ok, _} =
      Operator.edit(ticket, member, "plan.md", """
      # Plan

      Add `sound` to `Game.Settings`, check it in `Game.Audio.play/1`, add the row.

      ```question
      key: default
      text: Should sound start on or off for an existing save?
      options: [{label: "On", detail: An old save sounds as it did}, {label: "Off", detail: Silent until switched on}]
      blocking: false
      assumption: "On"
      ```

      The check, as it will read:

      ```elixir
      def play(name) do
        if Settings.get(:sound), do: Mixer.play(name)
      end
      ```
      """)

    {:ok, _} = Operator.answer(ticket, member, "default", %{choice: "On"})

    screenshot!(ticket, "screenshots/settings.png")
    changeset!(ticket, sha)

    {:ok, _} =
      Artifacts.record_version(ticket.id, "presentation.md", :presentation, :system, %{
        content: @presentation
      })

    commit_message!(
      ticket,
      "Add a sound toggle to settings\n\nPersists in the save file, defaults to on.\n"
    )

    pend_merge(ticket)
  end

  # Implementing, a second attempt, with the work so far on its branch and nothing to present.
  defp wip!(project, member) do
    {:ok, ticket} =
      Tickets.admit(project, %{title: "Persist the high score table"}, {:user, member.id})

    commit_files!(Projects.repo_path(project), ticket.branch, %{
      "lib/game/scores.ex" =>
        "defmodule Game.Scores do\n  def top(n), do: Enum.take([], n)\nend\n",
      "lib/game/settings.ex" => @settings_after
    })

    ticket
    |> Ecto.Changeset.change(state: "implementing", status: :active)
    |> Forge.Repo.update!()
  end

  # A picture the presentation names, as a job would have uploaded it: a blob in the store.
  defp screenshot!(ticket, name) do
    key = "look/changes/#{ticket.id}/settings.png"
    {:ok, _info} = Storage.put(key, File.read!(@icon))

    {:ok, _} =
      Artifacts.record_version(ticket.id, name, :blob, :system, %{blob_uri: Storage.uri(key)})
  end

  # A person's approval of one document version, as `Forge.Engine` records one.
  defp approved!(version, member) do
    {:ok, _changes} =
      Ecto.Multi.new()
      |> Artifacts.put_approval(
        :approval,
        version,
        member.id,
        :approved,
        %{"from" => "refining", "to" => "planning"},
        "reads right"
      )
      |> Forge.Repo.transaction()
  end
end
