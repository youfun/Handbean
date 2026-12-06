defmodule Handbean.Repo.Migrations.AddPendingNewConversationDraftIndex do
  use Ecto.Migration

  def change do
    execute(
      """
      CREATE INDEX conversation_entries_pending_new_conversation_draft_index
      ON conversation_entries (conversation_id, sequence)
      WHERE content_type = 'user_msg'
        AND json_extract(payload, '$.source') = 'new_conversation_draft'
        AND json_extract(payload, '$.delivery_status') = 'pending'
      """,
      "DROP INDEX conversation_entries_pending_new_conversation_draft_index"
    )
  end
end
