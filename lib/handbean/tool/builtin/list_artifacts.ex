defmodule Handbean.Tool.Builtin.ListArtifacts do
  @moduledoc false
  use Handbean.Tool.ConversationTool,
    name: "list_artifacts",
    module: Handbean.Artifacts.Tool,
    action: :list,
    description:
      "List durable Markdown artifacts in this conversation or an authorized project conversation. Follow next_offset while truncated is true.",
    schema: %{
      type: "object",
      additionalProperties: false,
      properties: %{
        conversation: %{
          type: "string",
          description:
            "Exact conversation id; omit for the current conversation. Cross-workspace access requires approval."
        },
        offset: %{type: "integer", minimum: 0, description: "Continue from next_offset."}
      }
    }
end
