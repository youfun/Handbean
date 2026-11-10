defmodule Handbean.Browser.Sequence do
  @moduledoc """
  Validates an ordered desktop browser call before permission checks or execution.

  Each step is an ordinary agent-browser argv array. The first uses `args` and
  subsequent steps use `then`; no command is parsed through a shell.
  """

  alias Handbean.Browser.Policy

  @max_steps 8
  @max_bytes 16_000
  @allowed_keys ~w(args then session_mode timeout_ms)

  @spec requested?(map()) :: boolean()
  def requested?(input) when is_map(input),
    do: Map.has_key?(input, "then") or Map.has_key?(input, :then)

  def requested?(_input), do: false

  @spec commands(map()) :: {:ok, [[String.t()]]} | {:error, String.t()}
  def commands(input) when is_map(input) do
    with {:ok, args} <- value(input, :args),
         {:ok, rest} <- value(input, :then),
         {:ok, _mode} <- value(input, :session_mode),
         {:ok, _timeout} <- value(input, :timeout_ms),
         true <- is_list(rest) and rest != [] and length(rest) < @max_steps,
         commands = [args | rest],
         true <- Enum.all?(commands, &valid_argv?/1),
         true <- Enum.all?(Map.keys(input), &allowed_key?/1),
         {:ok, encoded} <- Handbean.JSON.encode(input),
         true <- byte_size(encoded) <= @max_bytes,
         true <- valid_lifecycle?(commands) do
      {:ok, commands}
    else
      _ ->
        {:error,
         "then must contain 1 to #{@max_steps - 1} non-empty argv arrays of strings; " <>
           "the whole sequence must be at most #{@max_bytes} bytes, and close or quit must be last"}
    end
  end

  def commands(_input), do: {:error, "invalid browser sequence"}

  @doc "A remembered approval identifies one exact ordered call and its options."
  @spec fingerprint(map()) :: {:ok, String.t()} | :error
  def fingerprint(input) do
    with true <- requested?(input),
         {:ok, commands} <- commands(input),
         {:ok, mode} <- value(input, :session_mode),
         {:ok, timeout} <- value(input, :timeout_ms) do
      digest =
        {:browser_sequence_v1, commands, mode || "auto", timeout || 35_000}
        |> :erlang.term_to_binary([:deterministic])
        |> then(&:crypto.hash(:sha256, &1))
        |> Base.encode16(case: :lower)

      {:ok, digest}
    else
      _ -> :error
    end
  end

  defp value(input, key) do
    case {Map.fetch(input, key), Map.fetch(input, Atom.to_string(key))} do
      {{:ok, _}, {:ok, _}} -> :error
      {{:ok, value}, _} -> {:ok, value}
      {_, {:ok, value}} -> {:ok, value}
      _ -> {:ok, nil}
    end
  end

  defp allowed_key?(key) when is_atom(key), do: Atom.to_string(key) in @allowed_keys
  defp allowed_key?(key) when is_binary(key), do: key in @allowed_keys
  defp allowed_key?(_key), do: false

  defp valid_argv?(args) when is_list(args) and args != [],
    do: Enum.all?(args, &is_binary/1)

  defp valid_argv?(_args), do: false

  defp valid_lifecycle?(commands) do
    commands
    |> Enum.drop(-1)
    |> Enum.all?(&(Policy.command(&1) not in ["close", "quit", "exit"]))
  end
end
