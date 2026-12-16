defmodule MelodyStudio.Repo.Migrations.AddTrackTakes do
  use Ecto.Migration

  def change do
    alter table(:songs) do
      add :directions, :map, null: false, default: %{}
    end

    create table(:track_takes) do
      add :song_id, references(:songs, on_delete: :delete_all), null: false
      # Rebuilding deletes the original tracks. Keep their IDs for history.
      add :track_id, :bigint
      add :instrument, :string, null: false
      add :song_description, :text
      add :description, :text
      add :prompt, :text
      add :sent_at, :utc_datetime
      add :prediction_id, :string
      timestamps(type: :utc_datetime)
    end

    create index(:track_takes, [:song_id, :id])
    create index(:track_takes, [:track_id, :id])

    execute """
            INSERT INTO track_takes (song_id, track_id, instrument, prompt, prediction_id, sent_at, inserted_at, updated_at)
            SELECT song_id, id, instrument, prompt, prediction_id,
                   CASE WHEN prediction_id IS NOT NULL THEN updated_at END, inserted_at, updated_at
            FROM tracks WHERE instrument <> 'melody'
            """,
            ""
  end
end
