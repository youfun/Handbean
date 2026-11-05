defmodule Handbean.Evaluation.ProviderCaptureTest do
  use ExUnit.Case, async: true

  alias Handbean.Agent.Message
  alias Handbean.Evaluation.ProviderCapture

  defmodule Delegate do
    @behaviour Handbean.Agent.Provider

    @impl true
    def complete(messages, tools, config) do
      send(config.notify, {:delegate_input, messages, tools, config})

      {:ok,
       %{
         stop_reason: :end_turn,
         messages: [Message.assistant("ok")],
         usage: %{input_tokens: 3, output_tokens: 2},
         response_metadata: %{id: "capture-test"}
       }}
    end

    @impl true
    def stream(messages, tools, config, _on_chunk), do: complete(messages, tools, config)
  end

  defmodule ErrorDelegate do
    @behaviour Handbean.Agent.Provider

    @impl true
    def complete(_messages, _tools, config), do: {:error, {:upstream_echo, config.api_key}}

    @impl true
    def stream(messages, tools, config, _on_chunk), do: complete(messages, tools, config)
  end

  test "captures redacted request metadata and usage while delegating the real call" do
    config = %{
      evaluation_provider: Delegate,
      evaluation_capture_pid: self(),
      evaluation_run_key: "run-a",
      notify: self(),
      api_key: "sk-this-is-a-long-secret-token-value"
    }

    assert {:ok, response} =
             ProviderCapture.complete([Message.user("authorization=Bearer hidden")], [], config)

    assert response.usage == %{input_tokens: 3, output_tokens: 2}
    assert_receive {:delegate_input, [_message], [], delegate_config}
    refute Map.has_key?(delegate_config, :evaluation_provider)
    refute Map.has_key?(delegate_config, :evaluation_capture_pid)
    refute Map.has_key?(delegate_config, :evaluation_run_key)

    assert_receive {:evaluation_provider_request, "run-a", request}
    assert inspect(request.messages) =~ "[REDACTED]"
    assert_receive {:evaluation_provider_response, "run-a", %{status: :ok, usage: usage}}
    assert usage == %{input_tokens: 3, output_tokens: 2}
  end

  test "scrubs unlabeled configured credential values from captured errors" do
    secret = "opaque-value-not-matched-by-generic-redaction"

    config = %{
      evaluation_provider: ErrorDelegate,
      evaluation_capture_pid: self(),
      evaluation_run_key: "run-secret",
      api_key: secret
    }

    assert {:error, {:upstream_echo, ^secret}} = ProviderCapture.complete([], [], config)

    assert_receive {:evaluation_provider_response, "run-secret", response}
    refute response.error =~ secret
    assert response.error =~ "[REDACTED]"

    assert {:error, "[REDACTED]"} =
             ProviderCapture.redact({:error, secret}, %{
               headers: %{"Authorization" => secret}
             })
  end
end
