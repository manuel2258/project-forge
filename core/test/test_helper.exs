# A run asked to mutate (`FORGE_MUTATE`, docs/design/testing.md § Mutation runner) does it first,
# in this VM, before anything loads the module.
ForgeTest.Mutation.apply_from_env!()

ForgeTest.start()
