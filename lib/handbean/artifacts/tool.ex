defmodule Handbean.Artifacts.Tool do
  @moduledoc false

  alias Handbean.{Artifacts, ConversationStore, Conversations}
  alias Handbean.Conversations.Collaboration

  @result_bytes 15_000

  def list(input, context) do
    with :ok <- Conversations.validate(input, ~w(conversation offset)),
         {:ok, id} <- target(input, context, :read),
         offset when is_integer(offset) and offset >= 0 <- Map.get(input, "offset", 0),
         {:ok, artifacts} <- Artifacts.list(id),
         :ok <- list_offset(artifacts, offset) do
      list_page(Enum.map(artifacts, &descriptor/1), offset)
    else
      error when is_tuple(error) -> error
      _ -> {:error, :invalid_input}
    end
  end

  def read(input, context) do
    with :ok <- Conversations.validate(input, ~w(conversation artifact offset expected_revision)),
         {:ok, id} <- target(input, context, :read),
         locator when is_binary(locator) <- input["artifact"],
         offset when is_integer(offset) and offset >= 0 <- Map.get(input, "offset", 0),
         {:ok, artifact} <- Artifacts.read(id, locator),
         :ok <- page_revision(artifact, offset, input["expected_revision"]) do
      read_page(artifact, offset)
    else
      nil -> {:error, :invalid_input}
      false -> {:error, :invalid_input}
      error when is_tuple(error) -> error
      _ -> {:error, :invalid_input}
    end
  end

  def write(input, context) do
    with :ok <- Conversations.validate(input, ~w(artifact title content expected_revision)),
         :ok <- writable(context),
         {:ok, id} <- target(%{}, context, :write),
         locator when is_binary(locator) <- input["artifact"],
         title when is_binary(title) <- input["title"],
         content when is_binary(content) <- input["content"],
         {:ok, artifact} <-
           Artifacts.write(
             id,
             locator,
             %{title: title, content: content},
             input["expected_revision"],
             "agent"
           ) do
      {:ok, descriptor(artifact)}
    else
      error when is_tuple(error) -> error
      _ -> {:error, :invalid_input}
    end
  end

  def edit(input, context) do
    with :ok <-
           Conversations.validate(input, ~w(artifact old_string new_string expected_revision)),
         :ok <- writable(context),
         {:ok, id} <- target(%{}, context, :write),
         locator when is_binary(locator) <- input["artifact"],
         old when is_binary(old) <- input["old_string"],
         new when is_binary(new) <- input["new_string"],
         expected when is_integer(expected) <- input["expected_revision"],
         {:ok, artifact} <- Artifacts.edit(id, locator, old, new, expected, "agent") do
      {:ok, descriptor(artifact)}
    else
      error when is_tuple(error) -> error
      _ -> {:error, :invalid_input}
    end
  end

  def result({:ok, value}) do
    encoded = Handbean.JSON.encode!(value)

    if byte_size(encoded) <= @result_bytes,
      do: {:ok, encoded},
      else: {:error, "artifact result exceeds output limit"}
  end

  def result({:error, {:revision_conflict, revision}}),
    do:
      {:error,
       "revision_conflict: current revision is #{revision}; read and merge before retrying"}

  def result({:error, reason}) when is_atom(reason), do: {:error, Atom.to_string(reason)}
  def result({:error, _}), do: {:error, "artifact operation failed"}

  defp descriptor(artifact) do
    %{
      id: artifact.id,
      conversation_id: artifact.conversation_id,
      slug: artifact.slug,
      title: artifact.title,
      revision: artifact.revision,
      last_edited_by: artifact.last_edited_by,
      updated_at: artifact.updated_at,
      open: "artifact:#{artifact.id}"
    }
  end

  defp page_revision(_artifact, 0, nil), do: :ok
  defp page_revision(%{revision: revision}, _offset, revision), do: :ok

  defp page_revision(%{revision: revision}, _offset, expected) when is_integer(expected),
    do: {:error, {:revision_conflict, revision}}

  defp page_revision(_, _, _), do: {:error, :expected_revision_required}

  defp read_page(artifact, offset) do
    codepoints = String.codepoints(artifact.content)
    length = length(codepoints)

    frame =
      Map.merge(descriptor(artifact), %{
        content: "",
        offset: offset,
        truncated: true,
        next_offset: 262_144
      })

    budget = @result_bytes - byte_size(Handbean.JSON.encode!(frame))

    cond do
      offset > 0 and offset >= length ->
        {:error, :invalid_offset}

      budget < 6 ->
        {:error, :artifact_descriptor_too_large}

      true ->
        {parts, count, _used} =
          codepoints
          |> Enum.drop(offset)
          |> Enum.reduce_while({[], 0, 0}, fn point, {parts, count, used} ->
            size = byte_size(Handbean.JSON.encode!(point)) - 2

            if used + size > budget,
              do: {:halt, {parts, count, used}},
              else: {:cont, {[point | parts], count + 1, used + size}}
          end)

        next = offset + count

        {:ok,
         Map.merge(frame, %{
           content: parts |> Enum.reverse() |> IO.iodata_to_binary(),
           truncated: next < length,
           next_offset: if(next < length, do: next)
         })}
    end
  end

  defp list_offset(artifacts, offset) do
    if offset == 0 or offset < length(artifacts), do: :ok, else: {:error, :invalid_offset}
  end

  defp list_page(artifacts, offset) do
    remaining = Enum.drop(artifacts, offset)

    {items, count} =
      Enum.reduce_while(remaining, {[], 0}, fn item, {items, count} ->
        candidate = %{artifacts: Enum.reverse([item | items]), next_offset: 20, truncated: true}

        if byte_size(Handbean.JSON.encode!(candidate)) > @result_bytes,
          do: {:halt, {items, count}},
          else: {:cont, {[item | items], count + 1}}
      end)

    if remaining != [] and count == 0 do
      {:error, :artifact_descriptor_too_large}
    else
      next = offset + count

      {:ok,
       %{
         artifacts: Enum.reverse(items),
         truncated: next < length(artifacts),
         next_offset: if(next < length(artifacts), do: next)
       }}
    end
  end

  defp writable(context) do
    if Collaboration.read_only?(context), do: {:error, :read_only}, else: :ok
  end

  defp target(input, context, mode) when is_map(context) and mode in [:read, :write] do
    with {:ok, current, source, effective_context} <- resolve_caller(context, mode) do
      requested = Map.get(input, "conversation", current)

      case source["scope"] do
        "free" ->
          if effective_context[:chat_scope] == :free and requested == current,
            do: {:ok, current},
            else: {:error, :not_accessible}

        "workspace" ->
          with {:ok, _} <- Conversations.identity(effective_context),
               {:ok, _} <- Conversations.authorize(effective_context, requested, :read) do
            {:ok, requested}
          end

        _ ->
          {:error, :not_accessible}
      end
    end
  end

  defp target(_, _, _), do: {:error, :not_accessible}

  defp resolve_caller(%{conversation_id: current} = context, mode) when is_binary(current) do
    case ConversationStore.get_metadata(current) do
      {:ok, %{"visibility" => "user", "status" => "active"} = source} ->
        {:ok, current, source, context}

      {:ok, %{"visibility" => "internal", "status" => "active"} = child} when mode == :read ->
        resolve_delegated_parent(context, child)

      _ ->
        {:error, :not_accessible}
    end
  end

  defp resolve_caller(_, _), do: {:error, :not_accessible}

  defp resolve_delegated_parent(context, child) do
    with %{conversation_id: parent_id} = parent when is_binary(parent_id) <-
           context[:delegation_parent],
         true <- child["parent_conversation_id"] == parent_id,
         true <-
           Handbean.Agent.Delegation.Policy.authorized_child?(parent, context[:run_id]),
         {:ok, %{"visibility" => "user", "status" => "active"} = parent_source} <-
           ConversationStore.get_metadata(parent_id) do
      effective_context =
        context
        |> Map.put(:conversation_id, parent_id)
        |> maybe_put_free_scope(parent_source)

      {:ok, parent_id, parent_source, effective_context}
    else
      _ -> {:error, :not_accessible}
    end
  end

  defp maybe_put_free_scope(context, %{"scope" => "free"}),
    do: Map.put(context, :chat_scope, :free)

  defp maybe_put_free_scope(context, _), do: context
end
