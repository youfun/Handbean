defmodule Handbean.Tool.Builtin.WaitForRemoteCI do
  @moduledoc """
  Register and inspect a durable wait for one exact GitHub Actions workflow run.
  """

  @behaviour Handbean.Agent.Tool

  alias Handbean.Agent.Channel
  alias Handbean.RemoteCI

  @actions ~w(register list get cancel)
  @write_actions ~w(register cancel)
  @allowed ~w(action wait_id repository_id repository workflow_id run_id run_attempt head_sha instruction)

  @impl true
  def name, do: "wait_for_remote_ci"

  @impl true
  def description do
    """
    Wait across runs for one exact GitHub Actions workflow_run completion, then start a new run in this conversation to perform the saved continuation request. This is not a long-lived Bash job and does not keep the current Runner alive. Register only after obtaining the exact numeric repository, workflow, run, attempt, and head SHA identities. The webhook secret is host configuration and is never returned. list/get are read-only; cancel wins only before an authenticated completion fact. A completion received after cancellation cannot wake the conversation.
    """
  end

  @impl true
  def input_schema do
    %{
      type: "object",
      additionalProperties: false,
      required: ["action"],
      properties: %{
        action: %{type: "string", enum: @actions},
        wait_id: %{type: "string", maxLength: 64},
        repository_id: %{type: "integer", minimum: 1},
        repository: %{
          type: "string",
          maxLength: 200,
          description: "Exact GitHub owner/repository full name."
        },
        workflow_id: %{type: "integer", minimum: 1},
        run_id: %{type: "integer", minimum: 1},
        run_attempt: %{type: "integer", minimum: 1},
        head_sha: %{type: "string", minLength: 40, maxLength: 64},
        instruction: %{
          type: "string",
          maxLength: 4_000,
          description:
            "Concrete analysis or follow-up to perform in a new run after this exact CI run completes."
        }
      }
    }
  end

  @impl true
  def concurrent?, do: false

  @impl true
  def execute(input, context) when is_map(input) and is_map(context) do
    with :ok <- reject_unknown(input),
         {:ok, action} <- action(input),
         :ok <- write_allowed?(action, context),
         result <- perform(action, input, context) do
      encode_result(result)
    end
  end

  def execute(_input, _context), do: {:error, "invalid remote CI wait input"}

  defp perform("register", input, context), do: RemoteCI.register(input, context)
  defp perform("list", _input, context), do: RemoteCI.list(context)

  defp perform("get", input, context) do
    with {:ok, wait_id} <- wait_id(input), do: RemoteCI.status(wait_id, context)
  end

  defp perform("cancel", input, context) do
    with {:ok, wait_id} <- wait_id(input), do: RemoteCI.cancel(wait_id, context)
  end

  defp encode_result({:ok, result}), do: {:ok, Handbean.JSON.encode!(result)}
  defp encode_result({:error, reason}), do: {:error, error_text(reason)}

  defp write_allowed?(action, context) when action in @write_actions do
    source = context[:source] || config_source(context)
    delegated? = get_in(context, [:delegation_config, Access.key(:delegated?)]) == true

    if Channel.interactive?(source) and not delegated? and is_nil(context[:handoff_id]) do
      :ok
    else
      {:error, :remote_ci_wait_changes_require_user_turn}
    end
  end

  defp write_allowed?(_action, _context), do: :ok

  defp config_source(context) do
    case context[:delegation_config] do
      %{source: source} -> source
      _ -> nil
    end
  end

  defp action(input) do
    case field(input, "action") do
      action when action in @actions -> {:ok, action}
      _ -> {:error, :unknown_action}
    end
  end

  defp wait_id(input) do
    case field(input, "wait_id") do
      value when is_binary(value) and byte_size(value) <= 64 and value != "" -> {:ok, value}
      _ -> {:error, :wait_id_required}
    end
  end

  defp reject_unknown(input) do
    extra = input |> Map.keys() |> Enum.map(&to_string/1) |> Enum.reject(&(&1 in @allowed))
    if extra == [], do: :ok, else: {:error, :unexpected_fields}
  end

  defp field(map, key), do: Handbean.Utils.SafeMap.get(map, key)
  defp error_text(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp error_text(reason), do: inspect(reason)
end
