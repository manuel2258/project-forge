defmodule Forge.Push.TestSender do
  @moduledoc "Records pushes in the test process's mailbox instead of sending them."

  @behaviour Forge.Push.Sender

  @impl true
  def deliver(subscription_json, payload, opts) do
    subscription = Jason.decode!(subscription_json)
    payload = Jason.decode!(payload)

    case subscription["endpoint"] do
      "https://push.example/expired" ->
        {:error, :expired}

      "https://push.example/broken" ->
        {:error, {:http_error, 500, "boom"}}

      "https://push.example/raises" ->
        raise ArgumentError, "bad subscription"

      _ ->
        if pid = test_pid(), do: send(pid, {:push, subscription["endpoint"], payload, opts})
        :ok
    end
  end

  @doc "Tells the sender which process receives `{:push, endpoint, payload, opts}` messages."
  def watch(pid \\ self()), do: ForgeTest.Config.put(:forge, __MODULE__, pid)
  defp test_pid, do: Forge.Config.get_env(__MODULE__, nil)
end
