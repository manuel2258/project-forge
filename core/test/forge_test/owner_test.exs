defmodule ForgeTest.OwnerTest do
  @moduledoc "Which test a process came from (`ForgeTest.Owner`), on synthetic owners."

  use ForgeTest.Case, tier: :unit

  alias ForgeTest.Owner

  defp idle do
    pid = spawn(fn -> receive(do: (:stop -> :ok)) end)
    on_exit(fn -> Process.exit(pid, :kill) end)
    pid
  end

  defp register(pid, tier \\ :unit) do
    on_exit(fn -> Owner.unregister(pid) end)
    Owner.register(pid, tier: tier, module: __MODULE__, test: :synthetic)
  end

  test "this test is registered, with the tier its module declared" do
    assert %{tier: :unit, module: __MODULE__} = Owner.info(self())
    assert Owner.owner(self()) == self()
  end

  test "a process the test starts with a caller belongs to the test" do
    task = Task.async(fn -> Owner.owner(self()) end)
    assert Task.await(task) == self()
  end

  test "a process started under a registered one belongs to it through $ancestors" do
    parent = idle()
    register(parent)
    me = self()

    child =
      spawn(fn ->
        Process.put(:"$ancestors", [parent])
        send(me, {:owner, Owner.owner(self())})
      end)

    assert child
    assert_receive {:owner, ^parent}
  end

  # What a `Task.Supervisor` child has: a `$callers` that names the test and `$ancestors` that name
  # the supervisor, which is no test's. `Task.async` sets both, so the test above cannot tell them apart.
  test "a process with only $callers belongs to the test its caller does" do
    parent = idle()
    register(parent)
    me = self()

    spawn(fn ->
      Process.put(:"$callers", [parent])
      send(me, {:owner, Owner.owner(self())})
    end)

    assert_receive {:owner, ^parent}
  end

  test "an unrelated process belongs to no test" do
    assert Owner.owner(idle()) == nil
  end

  test "allow ties a process to a test its dictionary does not name" do
    test = idle()
    register(test)
    stranger = idle()
    assert Owner.owner(stranger) == nil

    Owner.allow(test, stranger)
    assert Owner.owner(stranger) == test
  end

  test "unregistering forgets the test, what was allowed and what was learned" do
    test = idle()
    register(test)
    stranger = idle()
    Owner.allow(test, stranger)
    assert Owner.owner(stranger) == test

    Owner.unregister(test)
    assert Owner.owner(test) == nil
    assert Owner.owner(stranger) == nil
  end

  test "a test's directory is named by the test and is under the temporary root" do
    one = register(idle())
    two = register(idle())

    assert Owner.tmp_dir(one) != Owner.tmp_dir(two)
    assert String.starts_with?(Owner.tmp_dir(one), Owner.root() <> "/forge-test-")
  end

  test "a test's directory is this OS process's, so another BEAM's test cannot remove it" do
    one = register(idle())
    assert Path.basename(Owner.tmp_dir(one)) =~ ~r/^forge-test-#{System.pid()}-\d+$/
  end

  test "a directory the test is given is added to the ones it may use" do
    test = idle()
    register(test)
    Owner.add_dir(test, "/somewhere/else")
    assert %{dirs: ["/somewhere/else"]} = Owner.info(test)
  end
end
