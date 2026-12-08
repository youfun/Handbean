defmodule Handbean.Tool.Builtin.SendConversationMessage do
  @moduledoc "Send a message to an authorized peer conversation."

  use Handbean.Tool.ConversationTool,
    name: "send_conversation_message",
    module: Handbean.Conversations.Collaboration,
    action: :send_message,
    description:
      "Message an explicit authorized target, never inferred from creation. purpose defaults: request for new exchanges/original initiator, result for original responder; explicit for reverse questions/answers. Default steer; follow_up waits for target run end. Reuse request_id on retry, including delivery_unknown; never a new ID for uncertain delivery.",
    schema: %{
      type: "object",
      additionalProperties: false,
      required: ["conversation", "message", "request_id"],
      properties: %{
        conversation: %{
          type: "string",
          description:
            "Exact id, not title. Cross-workspace needs per-call approval unless yolo. Free chats/internal tasks are not addressable."
        },
        message: %{type: "string", maxLength: 8000},
        request_id: %{type: "string", maxLength: 128},
        handoff_id: %{
          type: "string",
          maxLength: 128,
          description:
            "Receipt/read_conversation exchange ID; omit for new exchanges, never empty/placeholders."
        },
        deliver_as: %{type: "string", enum: ["follow_up", "steer"]},
        purpose: %{
          type: "string",
          enum: ["request", "progress", "result", "notification"],
          description:
            "Only request expects automatic terminal report; only result fulfills matching requests consumed by this run; progress/notification do neither."
        }
      }
    }
end
