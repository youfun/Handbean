defmodule Handbean.Tool.Builtin.ReadContext do
  @moduledoc """
  Shows the model the context that later requests in this run will send.

  Fence lines label each message. They are not part of the text `edit_context` replaces.
  """

  @behaviour Handbean.Agent.Tool

  alias Handbean.Agent.ModelContext

  @impl true
  def name, do: "read_context"

  @impl true
  def description do
    "Read this run's model-facing context before edit_context. " <>
      "[[ctx:N role]] labels are not editable text; the first message (original task) is frozen."
  end

  @impl true
  def input_schema do
    %{
      type: "object",
      properties: %{},
      required: []
    }
  end

  @impl true
  def concurrent?, do: false

  @impl true
  def max_result_chars, do: 200_000

  @impl true
  def execute(_input, %{context_editing: false}), do: {:error, "Context editing is disabled."}

  def execute(_input, context) when is_map(context) do
    {:ok, ModelContext.render(context[:model_messages] || [])}
  end

  def execute(_input, _context), do: {:ok, ModelContext.render([])}
end
