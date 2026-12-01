ForgeTest.start()
Forge.RepoGuard.attach()
ForgeTest.Telemetry.start()
Forge.Git.Memory.Store.start()
# Found once for the BEAM, here: the first call writes `:persistent_term`, which no test may.
for name <- ["git", "sh"], do: Forge.Git.executable(name)
ExUnit.after_suite(fn _result -> Forge.GitFixtures.drop_seed_cache() end)
Ecto.Adapters.SQL.Sandbox.mode(Forge.Repo, :manual)

# The endpoint listens on a port the kernel picked (`config/test.exs`); say which, to everything
# that builds a URL to it (`Forge.TestEndpoint`).
Forge.TestEndpoint.publish()
