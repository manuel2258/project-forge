defmodule ForgeTest do
  @moduledoc """
  The shared kit for the three projects' tests (`docs/design/testing.md`).

  It lives in `core/test/shared` and is compiled by `core`, `worker` and `platform` in `:test`
  only, so no release has it. Every module in it is named `ForgeTest.*`, and the coverage figure
  ignores them: they are test support, exercised by definition.
  """

  @doc """
  Starts ExUnit with the kit: the owner registry, the guard and the formatter that holds every
  module to its tier. Every project's `test_helper.exs` calls it instead of `ExUnit.start/1`.

  `follow: [name]` names the supervisors the application starts work under on a test's behalf (a
  `Task.Supervisor`, a `DynamicSupervisor`): the guard traces each, and so every child it starts
  later, and a child is attributed to its test through its `$callers` (`ForgeTest.Guard.follow_supervisors/1`).
  """
  def start(opts \\ []) do
    {follow, opts} = Keyword.pop(opts, :follow, [])
    # A suite a test starts in a VM of its own (`ForgeTest.ChildSuiteTest`) loads the kit from the
    # project's build, so a mutation of the kit has to reach it here: the project's `test_helper.exs`
    # applied it to the VM it runs in, and this is not that VM.
    if System.get_env("FORGE_MUTATE_ROOT"), do: ForgeTest.Mutation.apply_from_env!()
    {:ok, _} = ForgeTest.Guard.start()
    ForgeTest.Guard.follow_supervisors(follow)
    ExUnit.start(Keyword.merge([formatters: [ExUnit.CLIFormatter, ForgeTest.Formatter]], opts))
  end
end
