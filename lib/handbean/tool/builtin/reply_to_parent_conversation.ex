defmodule Handbean.Tool.Builtin.ReplyToParentConversation do
  @moduledoc "Explicitly send a message to the conversation that created this one."

  use Handbean.Tool.ConversationTool,
    name: "reply_to_parent_conversation",
    module: Handbean.Conversations.Collaboration,
    action: :reply,
    description:
      "Message recorded creator, not an override of request source/automatic completion route. Inherits this run's handoff_id; pass an existing ID for another exchange. Explicit purpose for reverse questions/answers. Other targets: send_conversation_message.",
    schema: %{
      type: "object",
      additionalProperties: false,
      required: ["message", "request_id"],
      properties: %{
        message: %{type: "string", maxLength: 8000},
        request_id: %{type: "string", maxLength: 128},
        handoff_id: %{type: "string", maxLength: 128},
        purpose: %{
          type: "string",
          enum: ["request", "progress", "result", "notification"],
          description:
            "Only request expects a terminal report; only result fulfills matching requests consumed by this run; progress/notification do neither."
        }
      }
    }
end
