defmodule Handbean.Tool.Builtin.EditArtifact do
  @moduledoc false
  @behaviour Handbean.Agent.Tool

  @impl true
  def name, do: "edit_artifact"
  @impl true
  def description,
    do:
      "Replace exactly one nonempty, uniquely matching string in a current-conversation Markdown artifact. Read first; provide the current revision and read and merge on conflict."

  @impl true
  def input_schema do
    %{
      type: "object",
      additionalProperties: false,
      required: ["artifact", "old_string", "new_string", "expected_revision"],
      properties: %{
        artifact: %{type: "string", description: "Existing UUID or conversation-local slug."},
        old_string: %{type: "string", minLength: 1},
        new_string: %{type: "string"},
        expected_revision: %{type: "integer", minimum: 1}
      }
    }
  end

  @impl true
  def execute(input, context),
    do: input |> Handbean.Artifacts.Tool.edit(context) |> Handbean.Artifacts.Tool.result()
end
