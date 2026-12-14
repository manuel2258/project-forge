defmodule Forge.JobsOsTest do
  @moduledoc """
  The operating system a job needs, fixed when the job is made from the ticket's pinned workflow
  (`docs/design/provisioning.md` § What a job asks for, `docs/design/worker-windows.md`): on a
  workflow job, on a chat step and on a command, nearest first, with a conversation a person opens
  always Linux; and what a Windows job and a script that is not text ask of the worker's protocol.
  """

  use Forge.DataCase, tier: :integration

  import Forge.ForgeFixtures
  import Forge.GitFixtures

  alias Forge.{Conversations, Jobs, Tickets}
  alias Forge.Jobs.Commands

  # `defaults.os` is Windows, so what is Linux below says so itself: the agent state `linux_agent`,
  # and the command `lint`. `build` and `tool` name nothing and take the workflow's.
  @windows_by_default """
  version: 1
  initial: parity
  defaults:
    os: windows
  commands:
    build:
      run: .forge/commands/build.ps1
      timeout: 20m
    lint:
      run: .forge/commands/lint.sh
      os: linux
      timeout: 5m
    tool:
      run: .forge/commands/tool.exe
      timeout: 5m
    utf16:
      run: .forge/commands/utf16.ps1
      timeout: 5m
  states:
    parity:
      prompt: agents/implement.md
      produces: [implementation.md]
      budget: { turns: 20, tokens: 400k }
    linux_agent:
      prompt: agents/verify.md
      os: linux
      produces: [verification.md]
      budget: { turns: 20, tokens: 400k }
    checking:
      invoke: [build, lint, tool, utf16]
      exit: { 0: done, "*": checks_failed }
    review_ready: {}
  transitions:
    - { from: parity, to: linux_agent }
    - { from: linux_agent, to: checking }
    - { from: checking, to: review_ready }
    - { from: checking, to: parity, when: checks_failed, max: 3 }
  limits: { ticket_tokens: 5M }
  """

  @chat_step """
  version: 1
  initial: refining
  defaults:
    os: windows
  states:
    refining:
      chat: true
      prompt: agents/refine.md
      inputs: [ticket]
      produces: [refinement.md]
      outcomes: [done]
    review_ready: {}
  transitions:
    - { from: refining, to: review_ready, approve: [refinement.md] }
  limits: { ticket_tokens: 5M }
  """

  # What a workflow naming no operating system anywhere is: every job Linux, as before the field.
  @names_none """
  version: 1
  initial: parity
  states:
    parity:
      prompt: agents/implement.md
      produces: [implementation.md]
      budget: { turns: 20, tokens: 400k }
    review_ready: {}
  transitions:
    - { from: parity, to: review_ready }
  limits: { ticket_tokens: 5M }
  """

  @binary <<0xFF, 0xFE, 0x00, 0x01, 0x80>>
  # Valid UTF-8 with a NUL between the letters, as a script saved as UTF-16 without a byte-order
  # mark reads: a NUL is a character, and one a jsonb value cannot hold.
  @with_nul "e\0c\0h\0o\0"

  defp admitted(workflow) do
    {:ok, project} =
      register_owned!(%{
        name: "os-#{System.unique_integer([:positive])}",
        repo_path:
          seeded_repo(%{
            ".forge/workflow.yml" => workflow,
            ".forge/commands/build.ps1" => "Write-Host build\n",
            ".forge/commands/lint.sh" => "#!/bin/sh\nexit 0\n",
            ".forge/commands/tool.exe" => @binary,
            ".forge/commands/utf16.ps1" => @with_nul
          })
      })

    user = member_fixture(project)
    funded!(project)
    {:ok, ticket} = Tickets.admit(project, %{title: "Match the old binary"}, {:user, user.id})
    %{project: project, ticket: ticket}
  end

  defp command(ticket, name, state) do
    {:ok, job} =
      Commands.insert(Forge.Repo, ticket, Tickets.workflow(ticket), %{
        command: name,
        args: [],
        at: ticket.workflow_commit,
        state: state,
        parent: nil,
        batch: Ecto.UUID.generate(),
        concurrent: nil
      })

    job
  end

  describe "a workflow job" do
    test "takes the workflow's operating system when its state names none" do
      %{ticket: ticket} = admitted(@windows_by_default)

      assert [%{state: "parity", os: :windows} = job] = Jobs.for_ticket(ticket.id)
      assert Jobs.protocol_needs(job)[:os] == 20
      assert Jobs.protocol(job) >= 20
    end

    test "a workflow that names none behaves as it always did: Linux, asking nothing more" do
      %{ticket: ticket} = admitted(@names_none)

      assert [%{os: :linux} = job] = Jobs.for_ticket(ticket.id)
      assert Jobs.protocol_needs(job)[:os] == 0
    end
  end

  describe "a chat step" do
    test "follows its state, which here takes the workflow's Windows" do
      %{ticket: ticket} = admitted(@chat_step)

      assert [%{kind: :chat, os: :windows} = chat] = Jobs.step_chats_for_ticket(ticket.id)
      assert Jobs.protocol_needs(chat)[:os] == 20
    end
  end

  describe "a command" do
    test "its own `os` first, then its invoking state's, then the workflow's" do
      %{ticket: ticket} = admitted(@windows_by_default)

      assert %{os: :windows} = build = command(ticket, "build", "checking")
      assert Jobs.protocol_needs(build)[:os] == 20
      assert %{os: :linux} = command(ticket, "lint", "checking")
    end

    test "a script that is text goes as text and asks nothing more of the worker" do
      %{ticket: ticket} = admitted(@windows_by_default)

      job = command(ticket, "build", "checking")

      assert job.spec["command"]["script"] == "Write-Host build\n"
      refute Map.has_key?(job.spec["command"], "script_base64")
      assert Jobs.protocol_needs(job)[:script] == 0
    end

    test "a script that is not UTF-8 goes as base64, and needs protocol 20" do
      %{ticket: ticket} = admitted(@windows_by_default)

      job = command(ticket, "tool", "checking")

      assert job.spec["command"]["script_base64"] == Base.encode64(@binary)
      refute Map.has_key?(job.spec["command"], "script")
      assert Jobs.protocol_needs(job)[:script] == 20
    end
  end

  describe "a command script with a NUL in it" do
    test "goes as base64, because jsonb cannot hold a NUL, and the command is created" do
      %{ticket: ticket} = admitted(@windows_by_default)

      job = command(ticket, "utf16", "checking")

      assert job.spec["command"]["script_base64"] == Base.encode64(@with_nul)
      refute Map.has_key?(job.spec["command"], "script")
    end
  end

  describe "a conversation a person opens" do
    # The new-chat form offers no choice, and a conversation follows no workflow.
    test "is always Linux, whatever the workflow says" do
      %{project: project} = admitted(@windows_by_default)

      assert {:ok, chat} = Conversations.open(project, "why does it fail?")
      assert chat.os == :linux
      assert Jobs.get!(chat.id).os == :linux
      assert Jobs.protocol_needs(chat)[:os] == 0
    end
  end
end
