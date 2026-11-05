defmodule Handbean.Evaluation.ProviderCapture do
  @moduledoc false

  @behaviour Handbean.Agent.Provider

  @capture_keys [:evaluation_capture_pid, :evaluation_provider, :evaluation_run_key]

  @impl true
  def complete(messages, tool_defs, config) do
    invoke(:complete, messages, tool_defs, config, nil)
  end

  @impl true
  def stream(messages, tool_defs, config, on_chunk) do
    invoke(:stream, messages, tool_defs, config, on_chunk)
  end

  defp invoke(mode, messages, tool_defs, config, on_chunk) do
    delegate = Map.fetch!(config, :evaluation_provider)
    capture = Map.get(config, :evaluation_capture_pid)
    run_key = Map.get(config, :evaluation_run_key)
    started = System.monotonic_time(:millisecond)

    send_capture(
      capture,
      {:evaluation_provider_request, run_key,
       mode
       |> request_record(messages, tool_defs, config)
       |> redact(config)}
    )

    result = call(delegate, mode, messages, tool_defs, Map.drop(config, @capture_keys), on_chunk)

    send_capture(
      capture,
      {:evaluation_provider_response, run_key,
       result
       |> response_record(System.monotonic_time(:millisecond) - started)
       |> redact(config)}
    )

    result
  end

  defp call(delegate, :stream, messages, tool_defs, config, on_chunk)
       when is_function(on_chunk, 1) do
    if function_exported?(delegate, :stream, 4),
      do: delegate.stream(messages, tool_defs, config, on_chunk),
      else: delegate.complete(messages, tool_defs, config)
  end

  defp call(delegate, _mode, messages, tool_defs, config, _on_chunk) do
    delegate.complete(messages, tool_defs, config)
  end

  defp request_record(mode, messages, tool_defs, config) do
    %{
      mode: mode,
      messages: Handbean.Log.Redactor.redact(messages),
      tool_names: Enum.map(tool_defs, &tool_name/1),
      system_prompt_sha256: prompt_hash(Map.get(config, :system_prompt)),
      effective_request_config: %{
        model: Map.get(config, :model),
        reasoning_level: Map.get(config, :reasoning_level),
        reasoning_effort:
          Map.get(config, :reasoning_effort) || get_in(config, [:reasoning, :effort]),
        output_effort: get_in(config, [:output_config, :effort]),
        thinking_configured: not is_nil(Map.get(config, :thinking)),
        max_tokens: Map.get(config, :max_tokens)
      }
    }
  end

  defp response_record({:ok, response}, duration_ms) do
    %{
      status: :ok,
      duration_ms: duration_ms,
      usage: Handbean.Log.Redactor.redact(Map.get(response, :usage, %{})),
      stop_reason: Map.get(response, :stop_reason),
      response_id: get_in(response, [:response_metadata, :id])
    }
  end

  defp response_record({:error, reason}, duration_ms) do
    %{
      status: :error,
      duration_ms: duration_ms,
      error: Handbean.Log.Redactor.redact(inspect(reason, limit: 50, printable_limit: 2_000))
    }
  end

  defp response_record(other, duration_ms) do
    %{
      status: :invalid,
      duration_ms: duration_ms,
      error: Handbean.Log.Redactor.redact(inspect(other, limit: 20, printable_limit: 1_000))
    }
  end

  @doc false
  @spec redact(term(), map()) :: term()
  def redact(value, config) when is_map(config) do
    value
    |> Handbean.Log.Redactor.redact()
    |> scrub_values(credential_values(config))
  end

  defp credential_values(config) when is_map(config) do
    Enum.flat_map(config, fn {key, value} ->
      if credential_key?(key), do: string_values(value), else: credential_values(value)
    end)
  end

  defp credential_values(values) when is_list(values),
    do: Enum.flat_map(values, &credential_values/1)

  defp credential_values({key, value}) do
    if credential_key?(key), do: string_values(value), else: credential_values(value)
  end

  defp credential_values(_value), do: []

  defp string_values(value) when is_binary(value) and byte_size(value) >= 6, do: [value]
  defp string_values(values) when is_list(values), do: Enum.flat_map(values, &string_values/1)
  defp string_values(_value), do: []

  defp credential_key?(key) do
    key
    |> to_string()
    |> String.downcase()
    |> String.match?(~r/(api.?key|authorization|credential|password|secret|token)/)
  end

  defp scrub_values(value, secrets) when is_binary(value),
    do: Enum.reduce(secrets, value, &String.replace(&2, &1, "[REDACTED]"))

  defp scrub_values(value, secrets) when is_map(value),
    do: Map.new(value, fn {key, nested} -> {key, scrub_values(nested, secrets)} end)

  defp scrub_values(value, secrets) when is_list(value),
    do: Enum.map(value, &scrub_values(&1, secrets))

  defp scrub_values(value, secrets) when is_tuple(value),
    do: value |> Tuple.to_list() |> Enum.map(&scrub_values(&1, secrets)) |> List.to_tuple()

  defp scrub_values(value, _secrets), do: value

  defp tool_name(%{name: name}), do: name
  defp tool_name(%{"name" => name}), do: name
  defp tool_name(_tool), do: nil

  defp prompt_hash(prompt) when is_binary(prompt) do
    :crypto.hash(:sha256, prompt) |> Base.encode16(case: :lower)
  end

  defp prompt_hash(_prompt), do: nil

  defp send_capture(pid, message) when is_pid(pid), do: send(pid, message)
  defp send_capture(_pid, _message), do: :ok
end
