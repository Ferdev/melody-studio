defmodule MelodyStudio.Workers.GenerateStem do
  @moduledoc """
  Makes the audio of one track with the AI music model. The job starts the
  remote generation, then checks it again every few seconds until the audio is
  ready, and stores the file.
  """
  use Oban.Worker,
    queue: :generation,
    max_attempts: 5,
    unique: [
      keys: [:track_id, :take_id],
      states: [:available, :scheduled, :executing, :retryable]
    ]

  alias MelodyStudio.{AI, Stems, Storage, Studio}
  alias MelodyStudio.Studio.Track

  @poll_seconds 5
  @timeout_seconds 20 * 60

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"track_id" => track_id}} = job) do
    case Studio.get_track_for_job(track_id) do
      %Track{status: status} = track when status in ["pending", "generating"] ->
        take = Studio.latest_take(track)
        if Map.get(job.args, "take_id", take.id) == take.id, do: run(track, take, job), else: :ok

      _ ->
        :ok
    end
  end

  defp run(track, take, job) do
    cond do
      not Stems.configured?() ->
        Studio.update_track_from_job(track, %{status: "sketch"})
        :ok

      timed_out?(job) ->
        fail(track, "Making this track took too long. Please try again.")

      track.prediction_id ->
        poll(track, job)

      is_nil(take.prompt) ->
        with {:ok, prompt} <- AI.track_prompt(track.song, track, take),
             {:ok, take} <- Studio.prepare_take(track, take, prompt) do
          start(track, take)
        else
          _ -> prompt_failed(track)
        end

      AI.valid_prompt?(take.prompt) ->
        start(track, take)

      true ->
        prompt_failed(track)
    end
  end

  defp prompt_failed(track) do
    fail(track, "Failed to prepare this track. We saved your description. Try again, please.")
  end

  defp start(track, take) do
    request = %{
      prompt: take.prompt,
      duration: duration(track.song),
      melody_audio: melody_audio(track.song)
    }

    # A lost response can mean a prediction was already billed. Never submit twice.
    case Stems.start(request, fn -> Studio.mark_sent(take) end) do
      {:ok, id} ->
        Studio.record_prediction(track, take, id)
        {:snooze, @poll_seconds}

      {:error, _} ->
        fail(track, "The AI music service did not answer. Please try again later.")
    end
  end

  defp poll(track, job) do
    case Stems.status(track.prediction_id) do
      :processing ->
        {:snooze, @poll_seconds}

      {:succeeded, url} ->
        path = Storage.song_path(track.song_id, "track-#{track.id}")

        with {:ok, audio} <- Stems.download(url),
             :ok <- Storage.put(path, audio, "audio/wav") do
          Studio.update_track_from_job(track, %{status: "ready", audio_path: path, error: nil})
          Storage.delete(track.audio_path)
          :ok
        else
          {:error, reason} -> retry_or_fail(track, job, reason)
        end

      {:failed, message} ->
        fail(track, message)

      {:error, reason} ->
        retry_or_fail(track, job, reason)
    end
  end

  defp retry_or_fail(track, job, reason) do
    if job.attempt >= job.max_attempts do
      fail(track, "The AI music service did not answer. Please try again later.")
    else
      {:error, reason}
    end
  end

  defp fail(track, message) do
    Studio.update_track_from_job(track, %{status: "failed", error: message})
    :ok
  end

  defp duration(song) do
    song
    |> Studio.song_seconds()
    |> ceil()
    |> max(5)
    |> min(Stems.max_duration())
  end

  defp melody_audio(%{melody: %{audio_path: path}}) when is_binary(path) do
    case Storage.get(path) do
      {:ok, binary} -> binary
      _ -> nil
    end
  end

  defp melody_audio(_), do: nil

  defp timed_out?(%Oban.Job{inserted_at: inserted_at}) do
    DateTime.diff(DateTime.utc_now(), inserted_at) > @timeout_seconds
  end
end
