defmodule Handbean.Agent.Turn.RuntimeContext do
  @moduledoc false

  alias Handbean.Agent.{Message, State}
  alias Handbean.ConversationTranscriptStore

  @final_turn_prompt """
  You have reached the final agent step. Do not call tools. Give the user the best complete answer you can now. Summarize completed work, verification, unresolved items, and the next concrete action when anything remains.
  """

  def prepare(%State{} = state) do
    context = state.config.context || %{}

    handoff =
      [
        {:origin_conversation_id, "active_origin_conversation_id"},
        {:handoff_id, "active_handoff_id"}
      ]
      |> Enum.flat_map(fn {key, label} ->
        case context[key] do
          value when is_binary(value) and value != "" -> ["- #{label}: #{value}"]
          _ -> []
        end
      end)
      |> Enum.join("\n")

    anchor = Enum.find_index(Enum.reverse(state.messages), &(&1.role == :user))

    previous =
      state.messages
      |> Enum.reverse()
      |> Enum.find_value(fn message ->
        if message.role == :user, do: message.runtime_context
      end)

    handoff_text =
      cond do
        handoff == ((previous && previous["handoff_context"]) || "") -> nil
        handoff != "" -> handoff
        true -> "- active_origin_conversation_id: (none)\n- active_handoff_id: (none)"
      end

    text =
      [state.runtime_context[:relevant_memory], handoff_text]
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.join("\n\n")

    if is_nil(anchor) or text == "" do
      state
    else
      index = length(state.messages) - anchor - 1
      message = Enum.at(state.messages, index)

      if message.runtime_context do
        state
      else
        metadata = %{
          "text" => text,
          "memory_ids" => state.runtime_context[:relevant_memory_ids] || [],
          "memory_texts" => state.runtime_context[:relevant_memory_texts] || [],
          "handoff_context" => handoff
        }

        persist_binding(state.config, message.id, metadata)
        bound = %{message | runtime_context: metadata}

        model_context =
          if is_list(state.model_context) do
            Enum.map(state.model_context, fn visible ->
              if visible == message or (is_binary(message.id) and visible.id == message.id),
                do: %{visible | runtime_context: metadata},
                else: visible
            end)
          else
            state.model_context
          end

        %{
          state
          | messages: List.replace_at(state.messages, index, bound),
            model_context: model_context
        }
      end
    end
  end

  def project(messages, %State{}, provider_config) do
    messages = Enum.map(messages, &project_message/1)

    if provider_config[:final_turn?],
      do: messages ++ [Message.user(@final_turn_prompt)],
      else: messages
  end

  def injected_memories(messages) do
    Enum.reduce(messages, {MapSet.new(), MapSet.new()}, fn message, {ids, texts} ->
      metadata = if message.role == :user, do: message.runtime_context || %{}, else: %{}

      {MapSet.union(ids, MapSet.new(metadata["memory_ids"] || [])),
       MapSet.union(texts, MapSet.new(metadata["memory_texts"] || []))}
    end)
  end

  def persist(conversation_id, message_id, metadata, opts) do
    with {:ok, entries} <- ConversationTranscriptStore.list(conversation_id, opts),
         entry when not is_nil(entry) <- Enum.find(entries, &(&1["id"] == message_id)) do
      case entry["runtime_context"] do
        nil ->
          case ConversationTranscriptStore.update(
                 conversation_id,
                 message_id,
                 %{"runtime_context" => metadata},
                 opts
               ) do
            {:ok, _entry} -> :ok
            {:error, _} = error -> error
          end

        ^metadata ->
          :ok

        _other ->
          {:error, :runtime_context_already_bound}
      end
    else
      nil -> {:error, :runtime_context_message_missing}
      {:error, _} = error -> error
    end
  end

  defp persist_binding(%{on_runtime_context_bound: nil}, _id, _metadata), do: :ok

  defp persist_binding(config, id, metadata) do
    case config.on_runtime_context_bound.(id, metadata) do
      :ok -> :ok
      {:error, reason} -> raise "Runtime context persistence failed: #{inspect(reason)}"
    end
  end

  defp project_message(%Message{role: :user, runtime_context: %{"text" => text}} = message) do
    append_text(message, "<runtime_context>\n#{text}\n</runtime_context>")
  end

  defp project_message(message), do: message

  defp append_text(%Message{content: content} = message, block) when is_binary(content),
    do: %{message | content: content <> "\n\n" <> block}

  defp append_text(%Message{content: content} = message, block) when is_list(content),
    do: %{message | content: content ++ [%{type: "text", text: block}]}
end
