defmodule Handbean.Tool.Builtin.SendMessage do
  @moduledoc "Publishes a message to the current conversation without ending its run."

  @behaviour Handbean.Agent.Tool

  alias Handbean.Agent.Runner
  alias Handbean.Utils.SafeMap

  @max_message_chars 32_000

  @impl true
  def name, do: "send_message"

  @impl true
  def description do
    "Send a user-visible message to this conversation and continue working. " <>
      "Use for meaningful progress updates or information the user needs before the task ends. " <>
      "A successful result means the message is saved in this chat; do not repeat it as assistant text. " <>
      "This does not finish the run or wait for a reply. Give the final answer normally when done. " <>
      "Use publish_media for images and send_conversation_message for another conversation."
  end

  @impl true
  def input_schema do
    %{
      type: "object",
      properties: %{
        message: %{
          type: "string",
          minLength: 1,
          maxLength: @max_message_chars,
          description: "The complete message to show to the user. Markdown is supported."
        }
      },
      required: ["message"],
      additionalProperties: false
    }
  end

  @impl true
  def concurrent?, do: false

  @impl true
  def execute(input, context) when is_map(input) and is_map(context) do
    message = SafeMap.get_any(input, "message", :message)

    cond do
      not is_binary(message) ->
        invalid_message()

      String.trim(message) == "" or String.length(message) > @max_message_chars ->
        invalid_message()

      not is_pid(context[:runner_pid]) or not valid_identity?(context) ->
        {:error, "send_message requires an active conversation run.",
         %{code: :run_not_active, side_effect: :not_started}}

      true ->
        send_message(message, context)
    end
  end

  def execute(_input, _context), do: invalid_message()

  defp send_message(message, context) do
    case Runner.send_message(
           context.runner_pid,
           context.conversation_id,
           context.run_id,
           context.tool_call_id,
           message
         ) do
      :ok ->
        {:ok, "Message saved to this conversation. Continue working without repeating it.",
         %{status: :succeeded, side_effect: :committed}}

      {:error, reason} when reason in [:run_not_active, :stale_run, :wrong_conversation] ->
        {:error, "The originating conversation run is no longer active.",
         %{code: :run_not_active, side_effect: :not_started}}

      {:error, {:run_mismatch, _actual_run_id}} ->
        {:error, "The originating conversation run is no longer active.",
         %{code: :run_not_active, side_effect: :not_started}}

      {:error, _reason} ->
        {:error, "Message publication was not confirmed. Do not assume the user received it.",
         %{code: :message_publish_failed, side_effect: :unknown}}
    end
  catch
    :exit, _reason ->
      {:error, "Message publication was not confirmed because the run owner is unavailable.",
       %{code: :message_publish_failed, side_effect: :unknown}}
  end

  defp valid_identity?(context) do
    Enum.all?([:conversation_id, :run_id, :tool_call_id], fn key ->
      is_binary(context[key]) and context[key] != ""
    end)
  end

  defp invalid_message do
    {:error,
     "message must contain between 1 and #{@max_message_chars} characters of nonblank text.",
     %{code: :invalid_input, side_effect: :not_started}}
  end
end
