defmodule Mix.Tasks.Forge.Look.Sim do
  @shortdoc "Write a simulation page's files into a directory (use bin/look-sim)"

  @moduledoc """
  `bin/look-sim DIR`: write a page that simulates a change to what a person sees into `DIR`
  (`Forge.Look.Sim`, `docs/design/look.md` § Simulating a change). `bin/look-sim` builds the
  stylesheet first; this task only copies it.
  """

  use Mix.Task

  @requirements ["compile"]

  @impl Mix.Task
  def run([dir]) do
    static = Path.join(File.cwd!(), "priv/static")

    # A relative DIR is relative to where `bin/look-sim` was run, as a look's `shot` is.
    target = Path.expand(dir, System.get_env("FORGE_LOOK_CALLER_DIR") || File.cwd!())

    for file <- Forge.Look.Sim.write!(target, static), do: Mix.shell().info("wrote #{file}")
  end

  def run(_), do: Mix.raise("usage: bin/look-sim DIR")
end
