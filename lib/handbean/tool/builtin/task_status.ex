defmodule Handbean.Tool.Builtin.TaskStatus do
  @moduledoc "Inspect and steer subagents started by the current conversation."
  @behaviour Handbean.Agent.Tool

  alias Handbean.Agent.Delegation

  @actions ~w(list get cancel message apply discard resume)

  @impl true
  def name, do: "task_status"

  @impl true
  def description do
    "Manage this conversation's task/advisor children. list: statuses; get: status/latest report; " <>
      "cancel: stop; message: steer a running child or start a finished child's follow-up with " <>
      "existing history/model/permissions (reply arrives later). For advisor follow-ups, first " <>
      "message the exact returned child_conversation_id. Only if unavailable to this conversation " <>
      "may advisor create a replacement, supplied with prior review and current changes. " <>
      "resume: review prior transcript, then restart interrupted child in the same conversation/worktree. " <>
      "apply/discard: take/drop write-worktree diff; apply needs approval. " <>
      "child_conversation_id also accepts subagent_type for its most recent child."
  end

  @impl true
  def input_schema do
    %{
      type: "object",
      properties: %{
        action: %{type: "string", enum: @actions},
        child_conversation_id: %{type: "string"},
        message: %{type: "string"}
      },
      required: ["action"],
      additionalProperties: false
    }
  end

  @impl true
  def concurrent?, do: true
  @impl true
  def max_result_chars, do: 24_000

  @impl true
  def execute(%{"action" => action} = input, context) when action in @actions do
    parent = context[:conversation_id]
    child = input["child_conversation_id"]

    cond do
      not is_binary(parent) ->
        {:error, "task_status requires a conversation"}

      action != "list" and not is_binary(child) ->
        {:error, "child_conversation_id is required for #{action}"}

      true ->
        dispatch(action, parent, child, input, context) |> render()
    end
  end

  def execute(_, _), do: {:error, "action must be one of #{Enum.join(@actions, ", ")}"}

  defp dispatch("list", parent, _child, _input, _context), do: Delegation.status(parent, :list)

  defp dispatch("get", parent, child, _input, _context),
    do: Delegation.status(parent, :get, child)

  defp dispatch("cancel", parent, child, _input, _context),
    do: Delegation.status(parent, :cancel, child)

  defp dispatch("apply", parent, child, _input, _context),
    do: Delegation.worktree(parent, :apply, child)

  defp dispatch("discard", parent, child, _input, _context),
    do: Delegation.worktree(parent, :discard, child)

  defp dispatch("resume", parent, child, _input, context),
    do: Delegation.resume_task(parent, child, source: :delegation, active_context: context)

  defp dispatch("message", parent, child, %{"message" => text}, context)
       when is_binary(text) and byte_size(text) <= 16_000 do
    Delegation.message(parent, child, text,
      forward_to_parent: true,
      source: :delegation,
      active_context: context
    )
  end

  defp dispatch("message", _parent, _child, _input, _context),
    do: {:error, "message (max 16000 bytes) is required"}

  defp render(:ok), do: {:ok, "ok"}
  defp render({:ok, stat}) when is_binary(stat), do: {:ok, "Applied worktree diff:\n" <> stat}
  defp render({:ok, data}), do: {:ok, Handbean.JSON.encode!(data), %{subagents: data}}
  defp render({:error, reason}) when is_binary(reason), do: {:error, reason}
  defp render({:error, reason}), do: {:error, inspect(reason)}
end
