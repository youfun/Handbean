defmodule Handbean.Repo.Migrations.CreateConversationArtifacts do
  use Ecto.Migration

  def change do
    create table(:conversation_artifacts, primary_key: false) do
      add :id, :string, primary_key: true

      add :conversation_id, references(:conversations, type: :string, on_delete: :delete_all),
        null: false

      add :slug, :string, null: false
      add :title, :string, null: false
      add :content, :text, null: false
      add :revision, :integer, null: false, default: 1
      add :last_edited_by, :string, null: false
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:conversation_artifacts, [:conversation_id, :slug])
  end
end
