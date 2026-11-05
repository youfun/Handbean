defmodule Handbean.Repo.Migrations.AddDelegationReportRecoveryCursorIndexes do
  use Ecto.Migration

  def up do
    execute("DROP INDEX IF EXISTS conversation_entries_pending_delegation_report_index")
    execute("DROP INDEX IF EXISTS conversation_entries_undispatched_delegation_report_index")

    execute("""
    CREATE INDEX conversation_entries_pending_delegation_report_index
    ON conversation_entries (id)
    WHERE content_type = 'conversation_handoff'
      AND json_extract(payload, '$.delegation_report') = 1
      AND json_extract(payload, '$.report_status') = 'pending'
    """)

    execute("""
    CREATE INDEX conversation_entries_undispatched_delegation_report_index
    ON conversation_entries (id)
    WHERE content_type = 'conversation_handoff'
      AND json_extract(payload, '$.delegation_report') = 1
      AND json_extract(payload, '$.report_status') = 'available'
      AND json_extract(payload, '$.delivery_status') = 'not_dispatched'
    """)
  end

  def down do
    execute("DROP INDEX IF EXISTS conversation_entries_pending_delegation_report_index")
    execute("DROP INDEX IF EXISTS conversation_entries_undispatched_delegation_report_index")

    execute("""
    CREATE INDEX conversation_entries_pending_delegation_report_index
    ON conversation_entries (created_at, sequence, conversation_id, run_id)
    WHERE content_type = 'conversation_handoff'
      AND json_extract(payload, '$.delegation_report') = 1
      AND json_extract(payload, '$.report_status') = 'pending'
    """)

    execute("""
    CREATE INDEX conversation_entries_undispatched_delegation_report_index
    ON conversation_entries (created_at, sequence, conversation_id, run_id)
    WHERE content_type = 'conversation_handoff'
      AND json_extract(payload, '$.delegation_report') = 1
      AND json_extract(payload, '$.report_status') = 'available'
      AND json_extract(payload, '$.delivery_status') = 'not_dispatched'
    """)
  end
end
