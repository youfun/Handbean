defmodule Handbean.Tool.Builtin.GetConversationStatus do
  @moduledoc "Read a durable conversation's runtime status."

  use Handbean.Tool.ConversationTool,
    name: "get_conversation_status",
    module: Handbean.Conversations,
    action: :status,
    description:
      "Read durable conversation runtime status, even without a Session. Idle is not success.",
    schema: %{
      type: "object",
      additionalProperties: false,
      required: ["conversation"],
      properties: %{
        conversation: %{
          type: "string",
          description: "Exact id, not title. Cross-workspace needs per-call approval unless yolo."
        }
      }
    }
end
