defmodule HandbeanWeb.WorkspaceLive.SessionMemory do
  @moduledoc false

  alias Handbean.ConversationStore
  alias Handbean.Settings.UI

  def collapsed_groups, do: UI.collapsed_groups()
  def collapsed_threads, do: UI.collapsed_threads()

  def restore(workspaces) when is_list(workspaces) do
    case UI.last_location() do
      %{scope: :free, conversation_id: id} = location ->
        if restorable_free?(id), do: location

      %{scope: :workspace, workspace_id: workspace_id, conversation_id: id} = location ->
        if restorable_workspace?(workspace_id, id, workspaces), do: location

      _ ->
        nil
    end
  end

  def remember(socket, conversation \\ nil) do
    case location(socket, conversation) do
      nil -> :ok
      location -> UI.save_last_location(location)
    end

    socket
  end

  def persist_collapsed(socket) do
    _ = UI.save_collapsed_groups(socket.assigns[:collapsed_workspace_ids] || MapSet.new())
    socket
  end

  def persist_collapsed_thread(socket, conversation_id) do
    collapsed = socket.assigns[:collapsed_thread_ids] || MapSet.new()
    _ = UI.set_thread_collapsed(conversation_id, MapSet.member?(collapsed, conversation_id))
    socket
  end

  defp location(socket, conversation) do
    conversation_id = socket.assigns[:current_conversation_id]

    cond do
      not is_binary(conversation_id) ->
        nil

      socket.assigns[:chat_scope] == :free and restorable_free?(conversation_id, conversation) ->
        %{scope: :free, conversation_id: conversation_id}

      is_binary(socket.assigns[:current_workspace_id]) and
          restorable_workspace?(
            socket.assigns.current_workspace_id,
            conversation_id,
            socket.assigns[:workspaces] || [],
            conversation
          ) ->
        %{
          scope: :workspace,
          workspace_id: socket.assigns.current_workspace_id,
          conversation_id: conversation_id
        }

      true ->
        nil
    end
  end

  defp restorable_free?(id, conversation \\ nil)

  defp restorable_free?(id, %{"id" => id} = conversation) do
    ConversationStore.free?(conversation) and not ConversationStore.internal?(conversation)
  end

  defp restorable_free?(id, _conversation) do
    case ConversationStore.get(id, include_timeline?: false) do
      {:ok, conversation} ->
        ConversationStore.free?(conversation) and not ConversationStore.internal?(conversation)

      _ ->
        false
    end
  end

  defp restorable_workspace?(workspace_id, conversation_id, workspaces, conversation \\ nil)

  defp restorable_workspace?(
         workspace_id,
         conversation_id,
         workspaces,
         %{"id" => conversation_id} = conversation
       ) do
    Enum.any?(workspaces, &(&1["id"] == workspace_id)) and
      conversation["workspace_id"] == workspace_id and
      not ConversationStore.internal?(conversation)
  end

  defp restorable_workspace?(workspace_id, conversation_id, workspaces, _conversation) do
    with true <- Enum.any?(workspaces, &(&1["id"] == workspace_id)),
         {:ok, conversation} <- ConversationStore.get(conversation_id, include_timeline?: false),
         true <- conversation["workspace_id"] == workspace_id do
      not ConversationStore.internal?(conversation)
    else
      _ -> false
    end
  end
end
