defmodule Handbean.Tool.Builtin.Task do
  @moduledoc """
  Delegate work to a named subagent profile.

  Background (default): returns at once; the report arrives later as a
  follow-up message. `background: false` blocks for a short read-only run.
  """
  @behaviour Handbean.Agent.Tool

  alias Handbean.Agent.Delegation
  alias Handbean.Agent.Subagent.ProfileRegistry

  @impl true
  def name, do: "task"

  @impl true
  def description do
    "Delegate independent context (no parent history); supply task/context and criteria. " <>
      "Default background returns child_conversation_id now, follow-up report later: await/verify before dependent conclusions. " <>
      "Parallel tasks allowed. background:false only for immediate read-only lookups, max min(45s, tool timeout/2). " <>
      "Manage via task_status."
  end

  @impl true
  def input_schema do
    %{
      type: "object",
      properties: %{
        task: %{type: "string", description: "Work and needed context"},
        criteria: %{type: "string", description: "Completion criteria"},
        subagent_type: %{
          type: "string",
          description: "Profile; default researcher"
        },
        model: %{
          type: "string",
          description:
            "Full list_models id. Omit/inherit/current: subagent default (settings, then parent run)."
        },
        reasoning_level: %{
          type: "string",
          description:
            "Supported level. Omit: inherit parent if model unchanged; otherwise selected model's default."
        },
        background: %{
          type: "boolean",
          description: "Default true; false blocks read-only"
        }
      },
      required: ["task", "criteria"],
      additionalProperties: false
    }
  end

  @impl true
  def concurrent?, do: true
  @impl true
  def max_result_chars, do: 24_000

  @impl true
  def execute(%{"task" => task, "criteria" => criteria} = input, context)
      when is_binary(task) and is_binary(criteria) and byte_size(task) <= 16_000 and
             byte_size(criteria) <= 4_000 do
    type = Map.get(input, "subagent_type") || "researcher"

    cond do
      String.trim(task) == "" or String.trim(criteria) == "" ->
        {:error, "task and criteria must be non-empty"}

      not is_binary(type) ->
        {:error, "subagent_type must be a string"}

      not is_boolean(Map.get(input, "background", true)) ->
        {:error, "background must be a boolean"}

      not valid_optional_string?(Map.get(input, "model")) ->
        {:error, "model must be a string"}

      not valid_optional_string?(Map.get(input, "reasoning_level")) ->
        {:error, "reasoning_level must be a string"}

      true ->
        mode = if Map.get(input, "background", true), do: :background, else: :sync

        with {:ok, profile} <- ProfileRegistry.fetch(context[:working_directory], type) do
          Delegation.run(input, context, profile, mode)
        end
    end
  end

  def execute(_, _),
    do: {:error, "task (max 16000 bytes) and criteria (max 4000 bytes) are required"}

  defp valid_optional_string?(value) when value in [nil, ""], do: true
  defp valid_optional_string?(value) when is_binary(value), do: true
  defp valid_optional_string?(_value), do: false

  @doc """
  Provider-facing definition with the profiles this run can start. The
  static `description/0` cannot know the workspace or authorization.
  """
  def contextualize_def(%{name: "task"} = definition, config, authorized_tools) do
    profiles = ProfileRegistry.available(config.working_directory, authorized_tools)

    listing =
      Enum.map_join(profiles, "\n", fn profile ->
        suffix = if profile.mode == :write, do: " (isolated git worktree writes)", else: ""
        "- #{profile.name}: #{profile.description}#{suffix}"
      end)

    %{
      definition
      | description:
          definition.description <>
            "\n\nsubagent_type values:\n" <>
            listing <>
            "\nModel: list_models id; omit for subagent default."
    }
  end

  def contextualize_def(definition, _config, _authorized_tools), do: definition
end
