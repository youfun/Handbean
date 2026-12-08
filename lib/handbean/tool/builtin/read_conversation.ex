defmodule Handbean.Tool.Builtin.ReadConversation do
  @moduledoc "Read authorized transcript messages from a conversation."

  use Handbean.Tool.ConversationTool,
    name: "read_conversation",
    module: Handbean.Conversations,
    action: :read,
    description:
      "Read authorized transcripts: stable IDs, Unicode character offsets, zero-based inclusive message range. Text only unless include_tools:true. Continue long messages with next_cursor and identical inputs; restart on snapshot change.",
    schema: %{
      type: "object",
      additionalProperties: false,
      required: ["conversation"],
      properties: %{
        conversation: %{
          type: "string",
          description: "Exact id, not title. Cross-workspace needs per-call approval unless yolo."
        },
        start_message: %{type: "integer", minimum: 0},
        end_message: %{type: "integer", minimum: 0},
        max_chars: %{type: "integer", minimum: 1, maximum: 16_000},
        include_tools: %{
          type: "boolean",
          description:
            "Include tool call summaries and outputs (default false: text messages only)."
        },
        cursor: %{type: "string"}
      }
    }
end
