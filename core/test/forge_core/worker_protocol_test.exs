defmodule ForgeCore.WorkerProtocolTest do
  @moduledoc """
  The protocol number and the range the platform accepts. `docs/design/worker-channel.md`
  § Versions.

  The number itself is never written in these tests: it lives in `core/priv/worker_protocol`
  and nowhere else, and a test that said `1` would be the second place.
  """

  use ForgeTest.Case, tier: :unit

  alias ForgeCore.WorkerProtocol

  # Read when the module compiles: a unit test reads no file (`docs/design/testing.md` § The guard).
  @root Path.expand("../../..", __DIR__)
  @file_path Path.join(@root, "core/priv/worker_protocol")
  @external_resource @file_path
  @number @file_path |> File.read!() |> String.trim() |> String.to_integer()
  @flake File.read!(Path.join(@root, "flake.nix"))
  @script File.read!(Path.join(@root, "bin/hetzner-image"))

  test "the number is the file's" do
    assert WorkerProtocol.current() == @number
  end

  # **A version something arrived in is a fact, fixed once true** (the moduledoc): 20 is the one
  # that brought `os`, and a platform built before it accepts at most 19, which is the whole of how
  # such a platform refuses a Windows worker (`docs/design/worker-windows.md`, criterion 8). The
  # number would go back under 20 only by someone writing it back.
  test "the protocol that brought `os` is above the last one a platform ignored it in" do
    assert WorkerProtocol.current() >= 20
    refute WorkerProtocol.compatible?(WorkerProtocol.current() + 1)
  end

  describe "what the platform accepts" do
    # The floor is 4 from 0.7.0 (docs/design/worker-channel.md § What needs a bump, and raising
    # the minimum): a worker that sends no protocol, and every one before the unhealthy message,
    # is refused.
    test "nothing before protocol 4, the unhealthy machine, and so no worker that sends none" do
      assert WorkerProtocol.minimum() == 4
      refute WorkerProtocol.compatible?(0)
      refute WorkerProtocol.compatible?(3)
      assert WorkerProtocol.compatible?(4)
    end

    test "every protocol from the minimum to the current one" do
      for protocol <- WorkerProtocol.minimum()..WorkerProtocol.current() do
        assert WorkerProtocol.compatible?(protocol), inspect(protocol)
      end
    end

    # A platform cannot know what a protocol from after it expects, so a newer worker is refused
    # as surely as an older one.
    test "nothing newer than the current one, and nothing older than the minimum" do
      refute WorkerProtocol.compatible?(WorkerProtocol.current() + 1)
      refute WorkerProtocol.compatible?(WorkerProtocol.minimum() - 1)
    end

    test "nothing that is not a number" do
      refute WorkerProtocol.compatible?(nil)
      refute WorkerProtocol.compatible?(to_string(WorkerProtocol.current()))
      refute WorkerProtocol.compatible?(WorkerProtocol.current() * 1.0)
    end

    test "what can be written down is a whole number a Postgres integer holds" do
      assert WorkerProtocol.recordable?(0)
      assert WorkerProtocol.recordable?(2_147_483_647)
      refute WorkerProtocol.recordable?(2_147_483_648)
      refute WorkerProtocol.recordable?(-1)
      refute WorkerProtocol.recordable?(1.0)
      refute WorkerProtocol.recordable?("1")
    end

    test "the range, as the product says it" do
      assert WorkerProtocol.range() == "#{WorkerProtocol.minimum()}–#{WorkerProtocol.current()}"
    end
  end

  # The drift check the note promises. Both ends read one file, so they cannot disagree — unless
  # one of them stops reading it and writes the number down instead, which is the mutation these
  # two refuse.
  describe "one source" do
    test "flake.nix reads the file rather than stating the number" do
      flake = @flake

      assert flake =~ ~r/builtins\.readFile \.\/core\/priv\/worker_protocol/
      refute flake =~ ~r/protocol\s*=\s*"?\d+"?\s*;/i
    end

    test "bin/hetzner-image labels a snapshot from the flake, not from a number of its own" do
      script = @script

      assert script =~ "forge-worker-protocol="
      refute script =~ ~r/forge-worker-protocol=\d/
      refute script =~ ~r/protocol=["']?\d/
    end
  end
end
