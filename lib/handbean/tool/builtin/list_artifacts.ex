defmodule Handbean.Tool.Builtin.ListArtifacts do
  @moduledoc false
  use Handbean.Tool.ConversationTool,
    name: "list_artifacts",
    module: Handbean.Artifacts.Tool,
    action: :list,
    description:
      "List durable Markdown here/in an authorized project conversation; follow next_offset while truncated.",
    schema: %{
      type: "object",
      additionalProperties: false,
      properties: %{
        conversation: %{
          type: "string",
          description: "Exact id; omit for current. Cross-workspace needs approval."
        },
        offset: %{type: "integer", minimum: 0, description: "Continue from next_offset."}
      }
    }
end
