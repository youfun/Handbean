defmodule Handbean.Repo.Migrations.AddRemoteCiFactQueryIndexes do
  use Ecto.Migration

  def change do
    execute(
      """
      CREATE INDEX conversation_entries_remote_ci_registration_identity_index
      ON conversation_entries (
        json_extract(payload, '$.remote_ci.repository_id'),
        json_extract(payload, '$.remote_ci.repository'),
        json_extract(payload, '$.remote_ci.workflow_id'),
        json_extract(payload, '$.remote_ci.run_id'),
        json_extract(payload, '$.remote_ci.run_attempt'),
        json_extract(payload, '$.remote_ci.head_sha'),
        id
      )
      WHERE content_type = 'remote_ci_fact'
        AND json_extract(payload, '$.remote_ci.kind') = 'registered'
      """,
      "DROP INDEX conversation_entries_remote_ci_registration_identity_index"
    )

    execute(
      """
      CREATE INDEX conversation_entries_remote_ci_terminal_wait_index
      ON conversation_entries (
        conversation_id,
        json_extract(payload, '$.remote_ci.wait_id'),
        sequence
      )
      WHERE content_type = 'remote_ci_fact'
        AND json_extract(payload, '$.remote_ci.kind') IN ('cancelled', 'result_received')
      """,
      "DROP INDEX conversation_entries_remote_ci_terminal_wait_index"
    )

    execute(
      """
      CREATE INDEX conversation_entries_remote_ci_result_scan_index
      ON conversation_entries (id)
      WHERE content_type = 'remote_ci_fact'
        AND json_extract(payload, '$.remote_ci.kind') = 'result_received'
      """,
      "DROP INDEX conversation_entries_remote_ci_result_scan_index"
    )
  end
end
