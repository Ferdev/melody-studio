defmodule MelodyStudioWeb.MusicPromptsTest do
  use MelodyStudioWeb.ConnCase, async: false
  use Oban.Testing, repo: MelodyStudio.Repo

  import Phoenix.LiveViewTest
  import MelodyStudio.StudioFixtures

  alias MelodyStudio.AI.Claude
  alias MelodyStudio.Stems.Replicate
  alias MelodyStudio.Studio
  alias MelodyStudio.Workers.{ArrangeSong, GenerateStem}

  @song "  Like rain at night.\nKeep it warm.  "
  @drums "  Tap softly, like fingertips.  "
  @first "  Warm pop drums, soft fingertip taps, 100 BPM, C major, C G Am F, solo instrumental stem, no vocals.  "
  @second "Pop drums, 100 BPM, C major, C G Am F, warm brushed snare, solo instrumental stem, no vocals."

  setup :register_and_log_in_user

  setup %{scope: scope} do
    for {provider, key} <- [{Claude, :api_key}, {Replicate, :api_token}] do
      config = Application.fetch_env!(:melody_studio, provider)
      Application.put_env(:melody_studio, provider, Keyword.put(config, key, "fake"))
      on_exit(fn -> Application.put_env(:melody_studio, provider, config) end)
    end

    owner = self()

    Req.Test.stub(Replicate, fn conn ->
      case {conn.method, conn.request_path} do
        {"POST", "/v1/files"} ->
          send(owner, :upload)
          Req.Test.json(conn, %{"urls" => %{"get" => "https://example.test/melody.wav"}})

        {"POST", "/v1/predictions"} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)
          id = "pred-#{System.unique_integer([:positive])}"
          send(owner, {:music, id, Jason.decode!(body)["input"]})
          Req.Test.json(conn, %{"id" => id})

        {"GET", "/v1/predictions/" <> _} ->
          Req.Test.json(conn, %{
            "status" => "succeeded",
            "output" => "https://example.test/out.wav"
          })

        {"GET", "/out.wav"} ->
          Plug.Conn.send_resp(conn, 200, "RIFF-output")
      end
    end)

    song = ready_song_fixture(scope)
    {:ok, _} = Studio.update_song_style(scope, song, %{instruments: ["drums"]})
    {:ok, _} = Studio.save_melody_audio(scope, song, "RIFF-melody")
    %{song: Studio.get_song!(scope, song.id)}
  end

  defp reply(result) do
    owner = self()

    Req.Test.stub(Claude, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)
      send(owner, {:claude, request["system"], hd(request["messages"])["content"]})

      if result == :refusal do
        Req.Test.json(conn, %{"stop_reason" => "refusal"})
      else
        Req.Test.json(conn, %{"content" => [%{"type" => "text", "text" => Jason.encode!(result)}]})
      end
    end)
  end

  defp plan(prompt) do
    %{
      "summary" => "A quiet verse.",
      "sections" => [
        %{"name" => "Verse", "chords" => ~w(C G Am F), "energy" => "low", "melody" => true}
      ],
      "tracks" => [%{"instrument" => "drums", "role" => "pulse", "prompt" => prompt}]
    }
  end

  defp record(take, prompt) do
    args = %{track_id: take.track_id, take_id: take.id}
    assert_enqueued(worker: GenerateStem, args: args)
    assert {:snooze, _} = perform_job(GenerateStem, args)
    assert_received :upload
    assert_received {:music, id, input}
    assert input["prompt"] == prompt
    assert input["model_version"] == "stereo-melody-large"
    assert input["input_audio"] == "https://example.test/melody.wav"
    assert input["duration"] == 10
    assert :ok = perform_job(GenerateStem, args)
    refute_received {:music, _, _}
    id
  end

  test "the build, another take and a rebuild preserve the exact text", %{
    conn: conn,
    song: song,
    scope: scope
  } do
    path = ~p"/songs/#{song}?step=build"
    {:ok, view, _} = live(conn, path)
    reply(plan(@first))
    view |> form("#sound-form", directions: %{song: @song, drums: @drums}) |> render_change()
    view |> element("#build-song") |> render_hook("build_song", %{})
    assert :ok = perform_job(ArrangeSong, %{song_id: song.id})
    assert_received {:claude, system, request}
    assert system =~ "MusicGen"
    assert system =~ "no vocals"

    for value <- [
          Jason.encode!(@song),
          Jason.encode!(@drums),
          "Pop",
          "100 BPM",
          "C major",
          "C4 start",
          "drums"
        ] do
      assert request =~ value
    end

    [first] = Studio.get_song!(scope, song.id).takes
    first_id = record(first, @first)
    refute_received {:claude, _, _}

    change = "  Use brushes instead.\n"
    reply(%{"prompt" => @second})
    view |> form("#regenerate-#{first.track_id}", description: change) |> render_submit()
    [second, _] = Studio.get_song!(scope, song.id).takes
    assert :ok = perform_job(GenerateStem, %{track_id: first.track_id, take_id: first.id})
    refute_received {:claude, _, _}
    second_id = record(second, @second)
    assert_received {:claude, _, rewrite}
    for value <- [@song, change, @first], do: assert(rewrite =~ Jason.encode!(value))
    refute_received {:claude, _, _}

    {:ok, reloaded, _} = live(conn, path)
    assert has_element?(reloaded, "#take-#{first.id}", "soft fingertip taps")
    assert has_element?(reloaded, "#take-#{second.id}", "Use brushes instead")
    [latest, original] = Studio.get_song!(scope, song.id).takes

    assert {original.song_description, original.description, original.prompt,
            original.prediction_id} ==
             {@song, @drums, @first, first_id}

    assert {latest.song_description, latest.description, latest.prompt, latest.prediction_id} ==
             {@song, change, @second, second_id}

    assert latest.track_id == original.track_id

    reloaded |> form("#regenerate-#{first.track_id}", description: "") |> render_submit()
    [third | _] = Studio.get_song!(scope, song.id).takes
    record(third, @second)
    refute_received {:claude, _, _}

    reply(plan(@first))
    reloaded |> element("#build-song") |> render_hook("build_song", %{})
    assert :ok = perform_job(ArrangeSong, %{song_id: song.id})
    {:ok, built, _} = live(conn, path)
    assert has_element?(built, "#previous-takes #take-#{first.id}", "soft fingertip taps")
    assert has_element?(built, "#previous-takes #take-#{second.id}", "warm brushed snare")
  end

  test "added instruments inherit the song sound and keep their own directions", %{
    conn: conn,
    scope: scope,
    song: song
  } do
    reply(plan(@first))
    {:ok, _} = Studio.build_song(scope, song, %{"song" => @song, "drums" => @drums})
    :ok = perform_job(ArrangeSong, %{song_id: song.id})
    assert_received {:claude, _, _}
    {:ok, view, _} = live(conn, ~p"/songs/#{song}?step=build")

    for direction <- ["  Long, slow swells.  ", ""] do
      prompt =
        "Warm pop strings, slow swells, 100 BPM, C major, C G Am F, instrumental only, no vocals."

      reply(%{"prompt" => prompt})

      view
      |> form("#add-track-form", instrument: "strings", description: direction)
      |> render_submit()

      [take | _] = Studio.get_song!(scope, song.id).takes
      assert take.description == direction
      assert take.song_description == @song
      record(take, prompt)
      assert_received {:claude, system, text}
      assert system =~ "MusicGen"

      for value <- [
            Jason.encode!(@song),
            Jason.encode!(direction),
            "Strings",
            "Pop",
            "100 BPM",
            "C major",
            "Verse",
            "Am",
            "C4 start"
          ] do
        assert text =~ value
      end

      refute text =~ @drums
      refute_received {:claude, _, _}
      assert Studio.get_track!(song, take.track_id).prompt == prompt
    end
  end

  test "one arrangement call supplies each selected instrument even if the order changes", %{
    scope: scope,
    song: song
  } do
    {:ok, _} = Studio.update_song_style(scope, song, %{instruments: ["drums", "bass"]})
    song = Studio.get_song!(scope, song.id)
    directions = %{"song" => @song, "drums" => @drums, "bass" => "Round and low."}

    bass =
      "Pop bass, low and warm, 100 BPM, C major, C G Am F, solo instrumental stem, no vocals."

    part = %{"instrument" => "bass", "role" => "pulse", "prompt" => bass}
    reply(Map.update!(plan(@first), "tracks", &[part | &1]))
    {:ok, _} = Studio.build_song(scope, song, directions)
    assert :ok = perform_job(ArrangeSong, %{song_id: song.id})
    assert_received {:claude, _, request}
    assert request =~ Jason.encode!(directions)
    built = Studio.get_song!(scope, song.id)
    assert length(built.takes) == 2

    for take <- built.takes do
      expected = Map.fetch!(%{"drums" => @first, "bass" => bass}, take.instrument)
      assert take.description == directions[take.instrument]
      assert take.song_description == @song
      assert take.prompt == expected
      record(take, expected)
    end

    refute_received {:claude, _, _}

    # The next plan omits bass. Do not send a default for it or replace the old band.
    reply(plan(@first))
    {:ok, _} = Studio.build_song(scope, Studio.get_song!(scope, song.id), directions)
    :ok = perform_job(ArrangeSong, %{song_id: song.id})
    failed = Studio.get_song!(scope, song.id)
    assert failed.status == "failed"
    assert Enum.map(failed.tracks, & &1.id) == Enum.map(built.tracks, & &1.id)
    assert Enum.count(failed.takes, &is_nil(&1.track_id)) == 2
    assert length(all_enqueued(worker: GenerateStem)) == 2
  end

  test "an empty or refused plan never buys default music", %{scope: scope, song: song} do
    for invalid <- [plan("  "), %{}, :refusal, plan(String.duplicate("word ", 60))] do
      reply(invalid)
      {:ok, _} = Studio.build_song(scope, song, %{"song" => @song, "drums" => @drums})
      assert :ok = perform_job(ArrangeSong, %{song_id: song.id})
      failed = Studio.get_song!(scope, song.id)
      assert failed.status == "failed"
      assert hd(failed.takes).description == @drums
      assert hd(failed.takes).song_description == @song
      assert failed.tracks == []
      refute_enqueued(worker: GenerateStem)
    end

    assert length(Studio.get_song!(scope, song.id).takes) == 4
    refute_received :upload
    refute_received {:music, _, _}
  end

  test "a failed rewrite preserves the description and stops before upload", %{
    scope: scope,
    song: song
  } do
    {:ok, _} =
      Studio.apply_arrangement(song, MelodyStudio.AI.basic_arrangement(song, melody_notes()))

    song = Studio.get_song!(scope, song.id)
    {:ok, track} = Studio.add_track(scope, song, "strings", @song)

    for result <- [%{"prompt" => "\n  "}, :refusal] do
      reply(result)
      assert :ok = perform_job(GenerateStem, %{track_id: track.id})
      assert Studio.get_track!(song, track.id).status == "failed"
      [failed | _] = Studio.get_song!(scope, song.id).takes
      assert failed.description == @song
      assert is_nil(failed.prompt)
      assert is_nil(failed.sent_at)
      if result != :refusal, do: assert({:ok, _} = Studio.regenerate_track(scope, song, track.id))
    end

    refute_received :upload
    refute_received {:music, _, _}
  end

  test "a lost prediction response does not trigger a second submission", %{
    scope: scope,
    song: song
  } do
    {:ok, _} =
      Studio.apply_arrangement(song, MelodyStudio.AI.basic_arrangement(song, melody_notes()))

    [take] = Studio.get_song!(scope, song.id).takes
    owner = self()

    Req.Test.stub(Replicate, fn conn ->
      case conn.request_path do
        "/v1/files" ->
          Req.Test.json(conn, %{"urls" => %{"get" => "https://example.test/melody.wav"}})

        "/v1/predictions" ->
          send(owner, :prediction)
          Plug.Conn.send_resp(conn, 503, "Unavailable")
      end
    end)

    args = %{track_id: take.track_id, take_id: take.id}
    assert :ok = perform_job(GenerateStem, args)
    assert :ok = perform_job(GenerateStem, args)
    assert_received :prediction
    refute_received :prediction
    assert Studio.get_track!(song, take.track_id).status == "failed"
  end

  test "an upload failure does not mark a planned prompt as sent", %{scope: scope, song: song} do
    {:ok, _} =
      Studio.apply_arrangement(song, MelodyStudio.AI.basic_arrangement(song, melody_notes()))

    [take] = Studio.get_song!(scope, song.id).takes

    Req.Test.stub(Replicate, fn conn ->
      assert conn.request_path == "/v1/files"
      Plug.Conn.send_resp(conn, 400, "Invalid file")
    end)

    assert :ok = perform_job(GenerateStem, %{track_id: take.track_id, take_id: take.id})
    [failed] = Studio.get_song!(scope, song.id).takes
    assert failed.prompt == take.prompt
    assert is_nil(failed.sent_at)
  end

  test "missing planning credentials cannot silently drop directions", %{scope: scope, song: song} do
    Application.put_env(:melody_studio, Claude, [])
    {:ok, _} = Studio.build_song(scope, song, %{"song" => @song})
    assert :ok = perform_job(ArrangeSong, %{song_id: song.id})
    failed = Studio.get_song!(scope, song.id)
    assert failed.status == "failed"
    assert failed.directions["song"] == @song
    refute_enqueued(worker: GenerateStem)
    refute_received :upload
  end
end
