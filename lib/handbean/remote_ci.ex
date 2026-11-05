defmodule Handbean.RemoteCI do
  @moduledoc """
  Durable wait contract for one exact GitHub Actions workflow run.

  Registration, cancellation, and authenticated results are facts in the owning
  conversation transcript. A completion starts a new run only after the current
  run is idle. The old Runner is never restored.
  """

  alias Handbean.RemoteCI.{Dispatcher, GitHub}

  @instruction_max 4_000

  def register(input, context) when is_map(input) and is_map(context) do
    with :ok <- configured(),
         {:ok, owner} <- owner(context),
         {:ok, identity} <- GitHub.validate_registration(input),
         {:ok, instruction} <- instruction(input),
         wait <- build_wait(owner, identity, instruction, context),
         {:ok, result} <- Dispatcher.register(wait) do
      {:ok, Map.put(result, :webhook_path, GitHub.endpoint_path())}
    end
  end

  def register(_input, _context), do: {:error, :invalid_input}

  def cancel(wait_id, context) when is_binary(wait_id) and is_map(context) do
    with {:ok, owner} <- owner(context) do
      Dispatcher.cancel(owner.conversation_id, owner.workspace_id, wait_id)
    end
  end

  def cancel(_wait_id, _context), do: {:error, :invalid_input}

  def status(wait_id, context) when is_binary(wait_id) and is_map(context) do
    with {:ok, owner} <- owner(context) do
      Dispatcher.status(owner.conversation_id, owner.workspace_id, wait_id)
    end
  end

  def status(_wait_id, _context), do: {:error, :invalid_input}

  def list(context) when is_map(context) do
    with {:ok, owner} <- owner(context) do
      Dispatcher.list(owner.conversation_id, owner.workspace_id)
    end
  end

  def receive_github(result) when is_map(result), do: Dispatcher.receive_result(result)

  defp configured do
    if GitHub.configured?(), do: :ok, else: {:error, :not_configured}
  end

  defp owner(context) do
    conversation_id = context[:conversation_id]
    workspace_id = context[:workspace_id]

    if present?(conversation_id) and present?(workspace_id) do
      {:ok, %{conversation_id: conversation_id, workspace_id: workspace_id}}
    else
      {:error, :workspace_conversation_required}
    end
  end

  defp instruction(input) do
    case field(input, "instruction") do
      value when is_binary(value) ->
        trimmed = String.trim(value)

        if trimmed != "" and String.length(trimmed) <= @instruction_max,
          do: {:ok, trimmed},
          else: {:error, :invalid_instruction}

      _ ->
        {:error, :invalid_instruction}
    end
  end

  defp build_wait(owner, identity, instruction, context) do
    wait_id = wait_id(owner.conversation_id, identity)

    Map.merge(identity, %{
      wait_id: wait_id,
      conversation_id: owner.conversation_id,
      workspace_id: owner.workspace_id,
      instruction: instruction,
      registering_run_id: context[:run_id],
      registering_tool_call_id: context[:tool_call_id]
    })
  end

  defp wait_id(conversation_id, identity) do
    digest =
      {
        conversation_id,
        identity.repository_id,
        identity.repository,
        identity.workflow_id,
        identity.run_id,
        identity.run_attempt,
        identity.head_sha
      }
      |> :erlang.term_to_binary()
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.url_encode64(padding: false)

    "gh-" <> binary_part(digest, 0, 32)
  end

  defp field(map, key), do: Handbean.Utils.SafeMap.get(map, key)
  defp present?(value), do: is_binary(value) and value != ""
end
