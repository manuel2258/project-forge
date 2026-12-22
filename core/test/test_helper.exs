# A run asked to mutate (`FORGE_MUTATE`, docs/design/testing.md § Mutation runner) does it first,
# in this VM, before anything loads the module.
ForgeTest.Mutation.apply_from_env!()

# `assert_receive_timeout` is the limit of every `assert_receive` that names none, ExUnit's 100 ms
# here until ticket 121 and 3 s in the worker's and the platform's suites for the same reason: on a
# loaded machine a message a test waits for comes a few hundred milliseconds late, and
# `GuardTest`'s `settle/0` failed the gate's core step three runs in a row on a commit nothing was
# wrong with. Such a wait ends the moment its message arrives, so a passing test is no slower; only a
# real failure takes longer to be reported. Every `refute_receive` keeps its own limit.
ForgeTest.start(assert_receive_timeout: 3_000)
