defmodule MelodyStudio.Studio.Take do
  @moduledoc "The original directions and music request for one attempt at a track."
  use Ecto.Schema

  schema "track_takes" do
    belongs_to :song, MelodyStudio.Studio.Song
    field :track_id, :integer
    field :instrument, :string
    field :song_description, :string
    field :description, :string
    field :prompt, :string
    field :sent_at, :utc_datetime
    field :prediction_id, :string
    timestamps(type: :utc_datetime)
  end

  def directed?(text), do: is_binary(text) and String.trim(text) != ""
end
