defmodule Handbean.Storage.Artifact do
  @moduledoc false

  use Ecto.Schema

  @primary_key {:id, :string, autogenerate: false}
  schema "conversation_artifacts" do
    field :conversation_id, :string
    field :slug, :string
    field :title, :string
    field :content, :string
    field :revision, :integer, default: 1
    field :last_edited_by, :string
    timestamps(type: :utc_datetime_usec)
  end
end
