defmodule Forge.Repo.Migrations.OperatingSystems do
  @moduledoc """
  The operating system a job needs and a machine reports (`docs/design/worker-windows.md`,
  `docs/design/provisioning.md` § The gate).

  **Every row there is is Linux, and the default says so**: a job made before this was placed only
  on Linux machines, and a machine that predates it is one. The check constraint holds the two
  words the grammar takes, so a value no gate understands never reaches a row — a worker that
  reports a third is refused at its join (`Forge.Workers.admit/2`) before it is written.

  `workers.prerequisites` is what a machine last said of the tools it needs (`ready`'s
  `prerequisites`), kept to be drawn and to hold the machine out of the gate while one is missing.
  Empty for every Linux machine, which reports none.
  """

  use Ecto.Migration

  def change do
    alter table(:jobs) do
      add :os, :string, null: false, default: "linux"
    end

    alter table(:workers) do
      add :os, :string, null: false, default: "linux"
      add :prerequisites, {:array, :map}, null: false, default: []
    end

    create constraint(:jobs, :jobs_os_known, check: "os IN ('linux', 'windows')")
    create constraint(:workers, :workers_os_known, check: "os IN ('linux', 'windows')")
  end
end
