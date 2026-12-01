defmodule Forge.RuntimeConfigRead do
  @moduledoc """
  `config/runtime.exs` (and the files before it) read the way a release reads them, **in a VM of
  its own with the environment the caller names**, so that a test sets no variable in the one VM
  every other test runs in (`docs/design/testing.md` § No global state).

  `read/4` returns what `Config.Reader.read!/2` returned, merged in order as `Config` merges, and
  raises `RuntimeError` with the child's error text when the files raise.
  """

  @doc """
  `files` are read in order with `env: mix_env`. `set` is a map of variables the child has; every
  name in `unset` is removed from what it inherits.
  """
  @spec read([Path.t()], atom(), %{optional(String.t()) => String.t()}, [String.t()]) :: keyword()
  def read(files, mix_env, set, unset) do
    # The variables are set by the child itself, not by the port's `env:` option, which cannot say
    # "set, and empty" on every platform: `""` is a value several of the files' rules are about.
    code = """
    Enum.each(#{inspect(unset)}, &System.delete_env/1)
    System.put_env(#{inspect(set)})
    [first | rest] = Enum.map(#{inspect(files)}, &Config.Reader.read!(&1, env: #{inspect(mix_env)}))
    result = Enum.reduce(rest, first, &Config.Reader.merge(&2, &1))
    IO.write(Base.encode64(:erlang.term_to_binary(result)))
    """

    paths =
      Enum.flat_map([:forge, :forge_core], &["-pa", Application.app_dir(&1, "ebin")])

    elixir = System.find_executable("elixir") || raise "no elixir on the PATH"

    case System.cmd(elixir, paths ++ ["-e", code], stderr_to_stdout: true) do
      {out, 0} -> out |> String.trim() |> Base.decode64!() |> :erlang.binary_to_term()
      {out, _status} -> raise RuntimeError, out
    end
  end
end
