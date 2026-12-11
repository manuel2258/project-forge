defmodule ForgeWorker.SelfTestE2ETest do
  @moduledoc """
  The self test's checks that apply on Linux, run for real: a `.sh` started through the real
  `Script` and process, in the two ways a program is started (a command's one log, and a harness's
  stdout lines with stderr in a file), and a repository it makes, checked out by the real `Checkout.Git` and
  copied by the real `Volume`, with a name holding umlauts, CRLF line endings and Windows-1252
  bytes compared by sha256.

  **Why end to end.** The self test is the check that real programs start and real files survive
  a checkout and a copy: a stand-in would answer for what the code believes, which is what it
  exists not to take on trust.
  """

  use ForgeTest.Case, tier: :e2e

  alias ForgeWorker.SelfTest

  test "the checks that apply on Linux pass on a machine with bash and git" do
    assert {text, 0} = SelfTest.run()

    assert text =~ "ok start a .sh script\n"

    assert text =~
             "ok start a .sh script as a harness does, stdout as lines and stderr in a file\n"

    assert text =~ "ok check out and copy a repository with umlauts, CRLF and Windows-1252\n"
    assert text =~ "3 checks, 0 failed\n"
  end
end
