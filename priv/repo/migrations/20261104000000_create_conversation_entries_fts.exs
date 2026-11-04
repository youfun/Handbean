defmodule Handbean.Repo.Migrations.CreateConversationEntriesFts do
  use Ecto.Migration

  @searchable_text_sql """
  COALESCE(new.content, CASE WHEN json_valid(new.payload) THEN CAST(json_extract(new.payload, '$.__content') AS TEXT) END, '') || char(10) ||
  COALESCE(CASE WHEN json_valid(new.payload) THEN CAST(json_extract(new.payload, '$.tool_name') AS TEXT) END, '') || char(10) ||
  COALESCE(CASE WHEN json_valid(new.payload) THEN CAST(json_extract(new.payload, '$.input') AS TEXT) END, '') || char(10) ||
  COALESCE(CASE WHEN json_valid(new.payload) THEN CAST(json_extract(new.payload, '$.output') AS TEXT) END, '') || char(10) ||
  COALESCE(CASE WHEN json_valid(new.payload) THEN CAST(json_extract(new.payload, '$.tool_error') AS TEXT) END, '') || char(10) ||
  COALESCE(CASE WHEN json_valid(new.payload) THEN CAST(json_extract(new.payload, '$.error') AS TEXT) END, '') || char(10) ||
  COALESCE(CASE WHEN json_valid(new.payload) THEN CAST(json_extract(new.payload, '$.file_path') AS TEXT) END, '') || char(10) ||
  COALESCE(CASE WHEN json_valid(new.payload) THEN CAST(json_extract(new.payload, '$.input.file_path') AS TEXT) END, '') || char(10) ||
  COALESCE(CASE WHEN json_valid(new.payload) THEN CAST(json_extract(new.payload, '$.details.file_path') AS TEXT) END, '')
  """

  def up do
    execute """
    CREATE VIRTUAL TABLE IF NOT EXISTS conversation_entries_fts USING fts5(
      search_text,
      content='',
      contentless_delete=1,
      detail=none,
      tokenize='trigram case_sensitive 0'
    )
    """

    execute """
    INSERT INTO conversation_entries_fts(rowid, search_text)
    SELECT
      id,
      COALESCE(content, CASE WHEN json_valid(payload) THEN CAST(json_extract(payload, '$.__content') AS TEXT) END, '') || char(10) ||
      COALESCE(CASE WHEN json_valid(payload) THEN CAST(json_extract(payload, '$.tool_name') AS TEXT) END, '') || char(10) ||
      COALESCE(CASE WHEN json_valid(payload) THEN CAST(json_extract(payload, '$.input') AS TEXT) END, '') || char(10) ||
      COALESCE(CASE WHEN json_valid(payload) THEN CAST(json_extract(payload, '$.output') AS TEXT) END, '') || char(10) ||
      COALESCE(CASE WHEN json_valid(payload) THEN CAST(json_extract(payload, '$.tool_error') AS TEXT) END, '') || char(10) ||
      COALESCE(CASE WHEN json_valid(payload) THEN CAST(json_extract(payload, '$.error') AS TEXT) END, '') || char(10) ||
      COALESCE(CASE WHEN json_valid(payload) THEN CAST(json_extract(payload, '$.file_path') AS TEXT) END, '') || char(10) ||
      COALESCE(CASE WHEN json_valid(payload) THEN CAST(json_extract(payload, '$.input.file_path') AS TEXT) END, '') || char(10) ||
      COALESCE(CASE WHEN json_valid(payload) THEN CAST(json_extract(payload, '$.details.file_path') AS TEXT) END, '')
    FROM conversation_entries
    WHERE (role IS NULL OR role != 'internal')
      AND (message_type IS NULL OR message_type != 'internal')
      AND (content_type IS NULL OR content_type NOT IN ('memory_reflection', 'model_compaction'))
      AND (status IS NULL OR status NOT IN ('streaming', 'running'))
      AND (tool_status IS NULL OR tool_status NOT IN ('streaming', 'running'))
    """

    execute """
    CREATE TRIGGER conversation_entries_fts_ai AFTER INSERT ON conversation_entries
    WHEN (new.role IS NULL OR new.role != 'internal')
      AND (new.message_type IS NULL OR new.message_type != 'internal')
      AND (new.content_type IS NULL OR new.content_type NOT IN ('memory_reflection', 'model_compaction'))
      AND (new.status IS NULL OR new.status NOT IN ('streaming', 'running'))
      AND (new.tool_status IS NULL OR new.tool_status NOT IN ('streaming', 'running'))
    BEGIN
      INSERT INTO conversation_entries_fts(rowid, search_text)
      VALUES (new.id, #{@searchable_text_sql});
    END
    """

    execute """
    CREATE TRIGGER conversation_entries_fts_ad AFTER DELETE ON conversation_entries
    WHEN (old.role IS NULL OR old.role != 'internal')
      AND (old.message_type IS NULL OR old.message_type != 'internal')
      AND (old.content_type IS NULL OR old.content_type NOT IN ('memory_reflection', 'model_compaction'))
      AND (old.status IS NULL OR old.status NOT IN ('streaming', 'running'))
      AND (old.tool_status IS NULL OR old.tool_status NOT IN ('streaming', 'running'))
    BEGIN
      DELETE FROM conversation_entries_fts WHERE rowid = old.id;
    END
    """

    execute """
    CREATE TRIGGER conversation_entries_fts_au_delete AFTER UPDATE ON conversation_entries
    WHEN (old.role IS NULL OR old.role != 'internal')
      AND (old.message_type IS NULL OR old.message_type != 'internal')
      AND (old.content_type IS NULL OR old.content_type NOT IN ('memory_reflection', 'model_compaction'))
      AND (old.status IS NULL OR old.status NOT IN ('streaming', 'running'))
      AND (old.tool_status IS NULL OR old.tool_status NOT IN ('streaming', 'running'))
      AND (
        new.role = 'internal'
        OR new.message_type = 'internal'
        OR new.content_type IN ('memory_reflection', 'model_compaction')
        OR new.status IN ('streaming', 'running')
        OR new.tool_status IN ('streaming', 'running')
      )
    BEGIN
      DELETE FROM conversation_entries_fts WHERE rowid = old.id;
    END
    """

    execute """
    CREATE TRIGGER conversation_entries_fts_au_upsert AFTER UPDATE ON conversation_entries
    WHEN (new.role IS NULL OR new.role != 'internal')
      AND (new.message_type IS NULL OR new.message_type != 'internal')
      AND (new.content_type IS NULL OR new.content_type NOT IN ('memory_reflection', 'model_compaction'))
      AND (new.status IS NULL OR new.status NOT IN ('streaming', 'running'))
      AND (new.tool_status IS NULL OR new.tool_status NOT IN ('streaming', 'running'))
      AND (
        old.role = 'internal'
        OR old.message_type = 'internal'
        OR old.content_type IN ('memory_reflection', 'model_compaction')
        OR old.status IN ('streaming', 'running')
        OR old.tool_status IN ('streaming', 'running')
        OR old.content IS NOT new.content
        OR old.payload IS NOT new.payload
      )
    BEGIN
      DELETE FROM conversation_entries_fts WHERE rowid = old.id;
      INSERT INTO conversation_entries_fts(rowid, search_text)
      VALUES (new.id, #{@searchable_text_sql});
    END
    """
  end

  def down do
    execute "DROP TRIGGER IF EXISTS conversation_entries_fts_au_upsert"
    execute "DROP TRIGGER IF EXISTS conversation_entries_fts_au_delete"
    execute "DROP TRIGGER IF EXISTS conversation_entries_fts_ad"
    execute "DROP TRIGGER IF EXISTS conversation_entries_fts_ai"
    execute "DROP TABLE IF EXISTS conversation_entries_fts"
  end
end
