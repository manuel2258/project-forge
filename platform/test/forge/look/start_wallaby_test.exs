defmodule Forge.Look.StartWallabyTest do
  @moduledoc """
  What `Forge.Look.start_wallaby/1` does around Wallaby's start: the scheduler count lowered to two
  for the moment Wallaby reads it, and put back, whatever happened. The browser test holds the size
  of the pool that comes of it; this holds the order, on a machine of any size.
  """

  use ForgeTest.Case, tier: :unit

  alias Forge.Look

  # Every touch of the four things the function uses is sent to this test, in the order it happens;
  # nothing here reads or writes the VM's scheduler count.
  defp deps(online, opts \\ []) do
    parent = self()

    %{
      online: fn ->
        send(parent, :read)
        online
      end,
      started?: fn -> Keyword.get(opts, :started?, false) end,
      set_online: fn n -> send(parent, {:set, n}) end,
      start: fn ->
        send(parent, :start)
        if opts[:raises], do: raise("wallaby would not start"), else: {:ok, [:wallaby]}
      end
    }
  end

  defp touches(acc \\ []) do
    receive do
      message -> touches([message | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "a machine of many schedulers is lowered to two while Wallaby starts, and put back" do
    assert Look.start_wallaby(deps(8)) == {:ok, [:wallaby]}
    assert touches() == [:read, {:set, 2}, :start, {:set, 8}]
  end

  test "a machine of one scheduler is left at one" do
    assert Look.start_wallaby(deps(1)) == {:ok, [:wallaby]}
    assert touches() == [:read, {:set, 1}, :start, {:set, 1}]
  end

  test "a pool that is up already is not read again and the count is not touched" do
    assert Look.start_wallaby(deps(8, started?: true)) == {:ok, [:wallaby]}
    assert touches() == [:read, :start]
  end

  test "a start that raises still puts the count back, and the raise is the caller's" do
    assert_raise RuntimeError, "wallaby would not start", fn ->
      Look.start_wallaby(deps(8, raises: true))
    end

    assert touches() == [:read, {:set, 2}, :start, {:set, 8}]
  end
end
