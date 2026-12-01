defmodule ForgeWorker.RuntimeConfigRead do
  @moduledoc """
  `config/runtime.exs` read the way a release reads it, **in a VM of its own with the environment
  the caller names**, so that a test sets no variable in the one VM every other test runs in
  (`docs/design/testing.md` § No global state). The platform's twin is `Forge.RuntimeConfigRead`.

  Returns what `Config.Reader.read!/2` returned, and raises `RuntimeError` with the child's error
  text when the file raises.
  """

  @spec read(Path.t(), atom(), %{optional(String.t()) => String.t()}, [String.t()]) :: keyword()
  def read(file, mix_env, set, unset) do
    code =
      "Enum.each(#{inspect(unset)}, &System.delete_env/1); System.put_env(#{inspect(set)}); " <>
        "IO.write(Base.encode64(:erlang.term_to_binary(" <>
        "Config.Reader.read!(#{inspect(file)}, env: #{inspect(mix_env)}))))"

    paths =
      Enum.flat_map([:forge_worker, :forge_core], &["-pa", Application.app_dir(&1, "ebin")])

    elixir = System.find_executable("elixir") || raise "no elixir on the PATH"

    case System.cmd(elixir, paths ++ ["-e", code], stderr_to_stdout: true) do
      {out, 0} -> out |> String.trim() |> Base.decode64!() |> :erlang.binary_to_term()
      {out, _status} -> raise RuntimeError, out
    end
  end
end
