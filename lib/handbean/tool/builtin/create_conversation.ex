defmodule Handbean.Tool.Builtin.CreateConversation do
  @moduledoc "Create a persistent delegated conversation in an authorized workspace."

  use Handbean.Tool.ConversationTool,
    name: "create_conversation",
    module: Handbean.Conversations.Collaboration,
    action: :create,
    description:
      "Create a persistent child conversation here/in an authorized workspace with target permissions. Shared directories are NOT isolated checkouts. Cross-workspace needs approval unless yolo. Choose models/levels via target list_models. Reuse request_id on retry; target/mode/model/level changes conflict.",
    schema: %{
      type: "object",
      additionalProperties: false,
      required: ["title", "message", "request_id"],
      properties: %{
        title: %{type: "string", maxLength: 200},
        message: %{type: "string", maxLength: 8000},
        request_id: %{type: "string", maxLength: 128},
        workspace: %{
          type: "string",
          maxLength: 256,
          description: "Exact registered workspace id; omit for current."
        },
        model: %{
          type: "string",
          maxLength: 256,
          description:
            "Full list_models id. Omit/current: inherit here; target workspace default across workspaces."
        },
        reasoning_level: %{
          type: "string",
          maxLength: 32,
          description:
            "Supported level. Omit: inherit here when supported; selected model's default across workspaces."
        },
        mode: %{
          type: "string",
          enum: ["read_only", "write"],
          description: "read_only (default): reads only; write: edits target workspace"
        }
      }
    }
end
