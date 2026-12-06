defmodule Handbean.Artifacts do
  @moduledoc """
  Durable Markdown documents owned by a conversation. Callers authorize access to
  the conversation; this owner enforces lifecycle, limits and optimistic writes.
  """

  import Ecto.Query

  alias Handbean.Repo
  alias Handbean.Storage.{Artifact, Conversation, WriteTransaction}

  @max_documents 20
  @max_content_bytes 256 * 1024
  @slug ~r/\A[a-z0-9]+(?:-[a-z0-9]+)*\z/
  @goal_slugs ~w(goal plan tasks)

  def goal_slugs, do: @goal_slugs

  def list(conversation_id) when is_binary(conversation_id) do
    query =
      from c in Conversation,
        left_join: a in Artifact,
        on: a.conversation_id == c.id,
        where: c.id == ^conversation_id,
        order_by: [asc: a.inserted_at, asc: a.id],
        select:
          {c.status,
           map(a, [
             :id,
             :conversation_id,
             :slug,
             :title,
             :revision,
             :last_edited_by,
             :inserted_at,
             :updated_at
           ])}

    case Repo.all(query) do
      [] ->
        {:error, :conversation_not_found}

      [{"active", %{id: nil}}] ->
        {:ok, []}

      [{"active", _artifact} | _] = rows ->
        {:ok, Enum.map(rows, &elem(&1, 1))}

      [{_non_active, _artifact} | _] ->
        {:error, :conversation_pending_delete}
    end
  end

  def list(_), do: {:error, :conversation_not_found}

  def read(conversation_id, locator) when is_binary(conversation_id) and is_binary(locator) do
    query =
      from a in Artifact,
        join: c in Conversation,
        on: c.id == a.conversation_id and c.status == "active",
        where: a.conversation_id == ^conversation_id

    case Repo.one(locate(query, locator)) do
      nil -> with :ok <- active(conversation_id), do: {:error, :not_found}
      artifact -> {:ok, artifact}
    end
  end

  def read(_conversation_id, _locator), do: {:error, :invalid_input}

  def task_items(content), do: Handbean.Artifacts.Checklist.tasks(content)

  @doc """
  Resolve the durable goal and acceptance checklist contract for an active conversation.

  Prefers canonical goal slugs (`goal`, `plan`, `tasks`) in priority order, then
  falls back to the earliest artifact containing Markdown checklist items.
  """
  def acceptance_contract(conversation_id) when is_binary(conversation_id) do
    query =
      from a in Artifact,
        join: c in Conversation,
        on: c.id == a.conversation_id and c.status == "active",
        where: a.conversation_id == ^conversation_id,
        order_by: [asc: a.inserted_at, asc: a.id]

    case Repo.all(query) do
      [] ->
        with :ok <- active(conversation_id), do: {:ok, nil}

      artifacts ->
        {:ok, select_acceptance_contract(artifacts)}
    end
  end

  def acceptance_contract(_conversation_id), do: {:error, :invalid_input}

  def write(conversation_id, locator, attrs, expected_revision, edited_by)
      when is_map(attrs) do
    mutate(conversation_id, fn ->
      case find(conversation_id, locator) do
        {:error, :not_found} when is_nil(expected_revision) ->
          create(conversation_id, locator, attrs, edited_by)

        {:ok, artifact} ->
          with :ok <- revision(artifact, expected_revision),
               {:ok, values} <- values(attrs, artifact, edited_by) do
            persist_update(artifact, values)
          end

        error ->
          error
      end
    end)
  end

  def write(_conversation_id, _locator, _attrs, _expected_revision, _edited_by),
    do: {:error, :invalid_input}

  def edit(conversation_id, locator, old_string, new_string, expected_revision, edited_by)
      when is_binary(old_string) and old_string != "" and is_binary(new_string) do
    mutate(conversation_id, fn ->
      with {:ok, artifact} <- find(conversation_id, locator),
           :ok <- revision(artifact, expected_revision),
           {:ok, content} <- replace_once(artifact.content, old_string, new_string),
           {:ok, values} <- values(%{content: content}, artifact, edited_by) do
        persist_update(artifact, values)
      end
    end)
  end

  def edit(_conversation_id, _locator, _old, _new, _expected, _edited_by),
    do: {:error, :invalid_input}

  def set_task_checked(
        conversation_id,
        locator,
        task_index,
        checked,
        expected_revision,
        edited_by
      )
      when is_integer(task_index) and task_index >= 0 and is_boolean(checked) do
    mutate(conversation_id, fn ->
      with {:ok, artifact} <- find(conversation_id, locator),
           :ok <- revision(artifact, expected_revision),
           {:ok, content} <-
             Handbean.Artifacts.Checklist.set_checked(artifact.content, task_index, checked),
           {:ok, values} <- values(%{content: content}, artifact, edited_by) do
        if content == artifact.content,
          do: {:ok, artifact, false},
          else: persist_update(artifact, values)
      end
    end)
  end

  def set_task_checked(_conversation_id, _locator, _index, _checked, _expected, _edited_by),
    do: {:error, :invalid_input}

  defp active(id) when is_binary(id) do
    case Repo.get(Conversation, id) do
      %Conversation{status: "active"} -> :ok
      %Conversation{} -> {:error, :conversation_pending_delete}
      nil -> {:error, :conversation_not_found}
    end
  end

  defp active(_), do: {:error, :conversation_not_found}

  defp find(conversation_id, locator) when is_binary(locator) do
    query = from a in Artifact, where: a.conversation_id == ^conversation_id

    case Repo.one(locate(query, locator)) do
      nil -> {:error, :not_found}
      artifact -> {:ok, artifact}
    end
  end

  defp find(_, _), do: {:error, :invalid_input}

  defp locate(query, locator) do
    case cast_uuid(locator) do
      {:ok, id} -> from a in query, where: a.id == ^id
      :error -> from a in query, where: a.slug == ^locator
    end
  end

  defp create(conversation_id, slug, attrs, edited_by) do
    count =
      Repo.aggregate(from(a in Artifact, where: a.conversation_id == ^conversation_id), :count)

    with true <- is_binary(slug) and byte_size(slug) <= 80 and Regex.match?(@slug, slug),
         :error <- cast_uuid(slug),
         true <- count < @max_documents,
         {:ok, values} <- values(attrs, nil, edited_by) do
      artifact =
        struct!(
          Artifact,
          Map.merge(values, %{
            id: Ecto.UUID.generate(),
            conversation_id: conversation_id,
            slug: slug,
            revision: 1
          })
        )

      case Repo.insert(artifact) do
        {:ok, saved} -> {:ok, saved, true}
        {:error, changeset} -> {:error, changeset}
      end
    else
      false when count >= @max_documents -> {:error, :artifact_limit}
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_input}
    end
  end

  defp cast_uuid(value) when is_binary(value) and byte_size(value) == 36,
    do: Ecto.UUID.cast(value)

  defp cast_uuid(_), do: :error

  defp values(attrs, existing, edited_by) do
    title = Map.get(attrs, :title, existing && existing.title)
    content = Map.get(attrs, :content, existing && existing.content)

    cond do
      Enum.any?(Map.keys(attrs), &(&1 not in [:title, :content])) ->
        {:error, :invalid_input}

      not is_binary(title) or not String.valid?(title) or String.trim(title) == "" or
        String.length(title) > 200 or byte_size(title) > 1_024 ->
        {:error, :invalid_title}

      not is_binary(content) or not String.valid?(content) ->
        {:error, :invalid_content}

      byte_size(content) > @max_content_bytes ->
        {:error, :content_too_large}

      edited_by not in ["user", "agent"] ->
        {:error, :invalid_editor}

      true ->
        {:ok, %{title: title, content: content, last_edited_by: edited_by}}
    end
  end

  defp revision(%Artifact{revision: current}, expected)
       when is_integer(expected) and expected > 0 do
    if current == expected, do: :ok, else: {:error, {:revision_conflict, current}}
  end

  defp revision(%Artifact{revision: current}, nil), do: {:error, {:revision_conflict, current}}
  defp revision(_, _), do: {:error, :invalid_revision}

  defp persist_update(artifact, values) do
    now = DateTime.utc_now()
    query = from a in Artifact, where: a.id == ^artifact.id and a.revision == ^artifact.revision

    {count, _} =
      Repo.update_all(query,
        set: [
          title: values.title,
          content: values.content,
          last_edited_by: values.last_edited_by,
          updated_at: now
        ],
        inc: [revision: 1]
      )

    case count do
      1 -> {:ok, Repo.get!(Artifact, artifact.id), true}
      0 -> {:error, :revision_conflict}
    end
  end

  defp replace_once(content, old, new) do
    case :binary.match(content, old) do
      :nomatch ->
        {:error, :old_string_not_found}

      {position, _} ->
        remaining = binary_part(content, position + 1, byte_size(content) - position - 1)

        if :binary.match(remaining, old) == :nomatch,
          do: {:ok, String.replace(content, old, new, global: false)},
          else: {:error, :old_string_ambiguous}
    end
  end

  defp mutate(conversation_id, fun) do
    if Repo.in_transaction?() do
      {:error, :nested_transaction}
    else
      case WriteTransaction.run(fn ->
             with :ok <- active(conversation_id), do: fun.()
           end) do
        {:ok, {:ok, artifact, changed?}} ->
          if changed? do
            Phoenix.PubSub.broadcast(
              Handbean.PubSub,
              "conversation:updated",
              {:artifact_updated,
               %{
                 conversation_id: conversation_id,
                 artifact_id: artifact.id,
                 revision: artifact.revision
               }}
            )
          end

          {:ok, artifact}

        {:ok, {:error, reason}} ->
          {:error, reason}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp select_acceptance_contract(artifacts) when is_list(artifacts) do
    by_slug =
      Enum.find_value(@goal_slugs, fn slug ->
        case Enum.find(artifacts, &(&1.slug == slug)) do
          nil -> nil
          artifact -> build_contract(artifact, tasks_for_contract(artifact.content))
        end
      end)

    by_slug ||
      Enum.find_value(artifacts, fn artifact ->
        case tasks_for_contract(artifact.content) do
          [_ | _] = tasks -> build_contract(artifact, tasks)
          _ -> nil
        end
      end)
  end

  defp tasks_for_contract(content) do
    case task_items(content) do
      {:ok, items} -> items
      _ -> []
    end
  end

  defp build_contract(%Artifact{} = artifact, tasks) do
    criteria =
      Enum.map(tasks, fn item ->
        %{
          id: "C#{item.index + 1}",
          index: item.index,
          line: item.line,
          text: item.text,
          checked: item.checked
        }
      end)

    %{
      artifact_id: artifact.id,
      slug: artifact.slug,
      title: artifact.title,
      revision: artifact.revision,
      last_edited_by: artifact.last_edited_by,
      content: artifact.content,
      criteria: criteria
    }
  end
end
