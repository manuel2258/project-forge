# `assert_receive_timeout` is the limit of every `assert_receive`, `assert_reply` and `assert_push`
# that names none, and it was ExUnit's 100 ms: the gate runs three e2e partitions side by side and
# `WorkerChannelTest`'s heartbeat reply came later than that on a run of a commit that had passed
# the same gate before. Such a wait ends the moment its message arrives, so a passing test is no
# slower; only a real failure takes longer to be reported. `refute_receive` is left as it is (its
# limit is how long nothing may happen), as is every wait that names its own. The worker suite
# made the same change (`worker/test/test_helper.exs`).
ForgeTest.start(assert_receive_timeout: 3_000)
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
