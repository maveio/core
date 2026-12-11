defmodule MaveCore.Assets.AudioDescriptionPublicationTest do
  use MaveCore.DataCase, async: false

  alias MaveCore.Assets
  alias MaveCore.Assets.{Asset, AudioDescription, AudioTrack, Rendition, Video}
  alias MaveCore.Embeds.{Embed, ManifestPublisher}
  alias MaveCore.Flow
  alias MaveCore.Flow.StepRun
  alias MaveCore.Spaces.Space
  alias MaveCore.TestSupport.FlowStorageAdapterStub, as: Storage

  setup do
    previous = Application.get_env(:mave_core, :flow_storage_adapter)
    previous_purger = Application.get_env(:mave_core, :cdn_cache_purger)
    Application.put_env(:mave_core, :flow_storage_adapter, Storage)
    Application.put_env(:mave_core, :cdn_cache_purger, fn _, _, _ -> :ok end)
    Storage.reset!()

    on_exit(fn ->
      restore_env(:flow_storage_adapter, previous)
      restore_env(:cdn_cache_purger, previous_purger)
      Storage.reset!()
    end)

    :ok
  end

  test "the rebuilt HLS master lists audio descriptions next to the original audio" do
    embed = embed_fixture()
    description(embed, "en")
    description(embed, "nl")

    assert :ok = Assets.refresh_hls_master_playlist(embed)
    {:ok, body} = Storage.get("space-abcde", "abcdefghij/playlist.m3u8", "eu")

    assert body =~
             ~s|NAME="English (original)",LANGUAGE="en",DEFAULT=YES,AUTOSELECT=YES,CHANNELS="2"|

    for {language, name} <- [{"en", "English"}, {"nl", "Dutch"}] do
      assert body =~
               ~s|NAME="#{name} (AD)",LANGUAGE="#{language}",DEFAULT=NO,AUTOSELECT=YES,| <>
                 ~s|CHARACTERISTICS="public.accessibility.describes-video",CHANNELS="2",| <>
                 ~s|URI="audio_description_#{language}_hls/playlist.m3u8"|
    end
  end

  test "the manifest has audio descriptions only when there are some" do
    embed = embed_fixture()

    assert {:ok, manifest} = ManifestPublisher.current(embed)
    refute Map.has_key?(manifest, "audio_descriptions")
    assert [%{"filename" => "audio.mp3"}] = manifest["audio_tracks"]

    description(embed, "nl")
    assert {:ok, manifest} = ManifestPublisher.current(embed)

    assert [
             %{
               "language" => "nl",
               "label" => "Dutch (AD)",
               "audio" => %{
                 "path" => mp3,
                 "hls_playlist" => "audio_description_nl_hls/playlist.m3u8"
               },
               "vtt" => %{"path" => vtt}
             }
           ] = manifest["audio_descriptions"]

    assert String.ends_with?(mp3, "/abcdefghij/audio_description_nl.mp3")
    assert String.ends_with?(vtt, "/abcdefghij/descriptions_nl.vtt")
    assert [%{"filename" => "audio.mp3"}] = manifest["audio_tracks"]
  end

  test "a later HLS master step preserves already published audio descriptions" do
    embed = embed_fixture()
    description(embed, "nl")
    assert :ok = Assets.refresh_audio_outputs(embed)

    {:ok, template} =
      Flow.create_template(%{"slug" => "late-hls-master", "name" => "Late HLS master"})

    {:ok, _} =
      Flow.create_version(template.id, %{
        "definition" => %{
          "steps" => [
            %{"id" => "variant", "type" => "media.package_hls_variant", "name" => "Variant"},
            %{
              "id" => "master",
              "type" => "media.build_hls_master",
              "name" => "Master",
              "depends_on" => ["variant"]
            },
            %{
              "id" => "remaining",
              "type" => "source.resolve",
              "name" => "Remaining work",
              "depends_on" => ["master"]
            }
          ]
        }
      })

    {:ok, run} =
      Flow.start_run(
        template.slug,
        %{"space_hash" => embed.space.hash, "embed_hash" => embed.hash, "region" => "eu"},
        enqueue: false
      )

    Repo.get_by!(StepRun, flow_run_id: run.id, step_id: "variant")
    |> StepRun.changeset(%{
      status: "succeeded",
      output: %{
        "status" => "ok",
        "step_type" => "media.package_hls_variant",
        "size" => "hd",
        "codec" => "h264",
        "playlist_path" => "h264_hd_hls/playlist.m3u8"
      }
    })
    |> Repo.update!()

    assert {:ok, _} = Flow.reconcile_run(run.id, enqueue_jobs: false)

    assert {:ok, %{"status" => "ok", "audio_track_count" => 0}} =
             Flow.execute_step(run.id, "master", enqueue_coordinator: false)

    assert {:ok, playlist} = Storage.get("space-abcde", "abcdefghij/playlist.m3u8", "eu")
    assert playlist =~ "audio_description_nl_hls/playlist.m3u8"
    assert playlist =~ "public.accessibility.describes-video"
    assert playlist =~ "audio_hls/playlist.m3u8"
  end

  test "deletion republishes the playlist and removes the final description from the manifest" do
    embed = embed_fixture()
    dutch = description(embed, "nl")
    english = description(embed, "en")
    assert :ok = Assets.refresh_audio_outputs(embed)

    assert {:ok, _} = Assets.delete_audio_description_outputs(embed, dutch.id)
    {:ok, playlist} = Storage.get("space-abcde", "abcdefghij/playlist.m3u8", "eu")
    refute playlist =~ "audio_description_nl_hls"
    assert playlist =~ "audio_description_en_hls"
    {:ok, body} = Storage.get("space-abcde", "abcdefghij/manifest.json", "eu")
    assert [%{"language" => "en"}] = Jason.decode!(body)["audio_descriptions"]

    assert {:ok, _} = Assets.delete_audio_description_outputs(embed, english.id)
    {:ok, playlist} = Storage.get("space-abcde", "abcdefghij/playlist.m3u8", "eu")
    refute playlist =~ "audio_description_"
    assert playlist =~ "audio_hls/playlist.m3u8"
    {:ok, body} = Storage.get("space-abcde", "abcdefghij/manifest.json", "eu")
    refute Map.has_key?(Jason.decode!(body), "audio_descriptions")
  end

  test "custom labels are identical in the manifest and HLS playlist" do
    embed = embed_fixture()
    description = description(embed, "nl")

    description
    |> Ecto.Changeset.change(label: "Accessible narration", user_managed: true)
    |> Repo.update!()

    original = Repo.get_by!(AudioTrack, video_id: embed.asset.current_video.id)
    original |> Ecto.Changeset.change(label: "Studio mix") |> Repo.update!()

    assert :ok = Assets.refresh_hls_master_playlist(embed)
    {:ok, body} = Storage.get("space-abcde", "abcdefghij/playlist.m3u8", "eu")
    assert body =~ ~s(NAME="Accessible narration")
    assert body =~ ~s(NAME="Studio mix")
    refute body =~ "Accessible narration (AD)"
    assert {:ok, manifest} = ManifestPublisher.current(embed)
    assert [%{"label" => "Accessible narration"}] = manifest["audio_descriptions"]
    assert [%{"label" => "Studio mix"}] = manifest["audio_tracks"]
  end

  test "late generation updates untouched descriptions and preserves managed or deleted ones" do
    embed = embed_fixture()
    original = description(embed, "en")

    {:ok, template} =
      Flow.create_template(%{"slug" => "description-publication", "name" => "Descriptions"})

    {:ok, _} =
      Flow.create_version(template.id, %{
        "definition" => %{
          "steps" => [
            %{"id" => "mix", "type" => "media.mix_audio_description", "name" => "Mix"}
          ]
        }
      })

    complete_generation = fn filename ->
      {:ok, run} =
        Flow.start_run(
          template.slug,
          %{
            "space_hash" => embed.space.hash,
            "embed_hash" => embed.hash
          },
          enqueue: false
        )

      Repo.get_by!(StepRun, flow_run_id: run.id, step_id: "mix")
      |> StepRun.changeset(%{
        status: "succeeded",
        output: %{
          "status" => "ok",
          "audio_description" => %{
            "language" => "en",
            "audio_filename" => filename,
            "vtt_filename" => "descriptions_en.vtt"
          }
        }
      })
      |> Repo.update!()

      assert {:ok, %{status: "succeeded"}} = Flow.reconcile_run(run.id, enqueue_jobs: false)
    end

    original |> Ecto.Changeset.change(generation_language: "en") |> Repo.update!()
    complete_generation.("regenerated.mp3")
    assert Repo.get!(AudioDescription, original.id).audio_filename == "regenerated.mp3"

    original
    |> Ecto.Changeset.change(user_managed: true, label: "Custom", language: "nl")
    |> Repo.update!()

    complete_generation.("late.mp3")
    managed = Repo.get!(AudioDescription, original.id)
    assert managed.audio_filename == "regenerated.mp3"
    assert managed.label == "Custom"
    assert managed.language == "nl"

    managed |> Ecto.Changeset.change(deleted_at: DateTime.utc_now()) |> Repo.update!()
    complete_generation.("later.mp3")
    assert Repo.get!(AudioDescription, original.id).deleted_at
    assert Assets.list_audio_descriptions(embed.asset.current_video.id) == []
  end

  test "a description-only run publishes an additional track without replacing existing media" do
    embed = embed_fixture()
    video = embed.asset.current_video
    video = video |> Ecto.Changeset.change(status: "ready") |> Repo.update!()
    original_audio = Assets.audio_tracks_for_video(video.id)

    assert {:ok, run} =
             Flow.start_run(
               "generate_audio_description",
               %{
                 "space_hash" => embed.space.hash,
                 "embed_hash" => embed.hash,
                 "video_id" => video.id,
                 "description_only" => true,
                 "region" => "eu"
               },
               enqueue: false
             )

    for step <- run.step_runs do
      output =
        if step.step_type == "media.mix_audio_description" do
          %{
            "status" => "ok",
            "audio_description" => %{
              "language" => "en",
              "audio_filename" => "audio_description_en.mp3",
              "vtt_filename" => "descriptions_en.vtt",
              "cue_count" => 1,
              "ducked_cue_count" => 1
            }
          }
        else
          %{"status" => "ok"}
        end

      step |> StepRun.changeset(%{status: "succeeded", output: output}) |> Repo.update!()
    end

    assert {:ok, %{status: "succeeded"}} = Flow.reconcile_run(run.id, enqueue_jobs: false)
    assert Assets.audio_tracks_for_video(video.id) == original_audio
    assert Repo.reload!(video) == video
    assert {:ok, body} = Storage.get("space-abcde", "abcdefghij/manifest.json", "eu")
    manifest = Jason.decode!(body)
    assert [%{"filename" => "audio.mp3"}] = manifest["audio_tracks"]
    assert [%{"language" => "en"}] = manifest["audio_descriptions"]
    assert {:ok, playlist} = Storage.get("space-abcde", "abcdefghij/playlist.m3u8", "eu")
    assert playlist =~ "audio_hls/playlist.m3u8"
    assert playlist =~ "audio_description_en_hls/playlist.m3u8"
  end

  defp embed_fixture do
    space = Repo.insert!(%Space{hash: "abcde", region: "eu"})
    asset = Repo.insert!(%Asset{space_id: space.id})
    video = Repo.insert!(%Video{asset_id: asset.id, duration: 10.0})
    asset |> Ecto.Changeset.change(current_video_id: video.id) |> Repo.update!()

    Repo.insert!(%Rendition{
      video_id: video.id,
      rendition_key: "abcdefghij/h264_hd_hls/playlist.m3u8",
      type: :video,
      codec: :h264,
      container: :hls,
      size: :hd,
      progress: 100.0
    })

    Repo.insert!(%AudioTrack{
      video_id: video.id,
      filename: "audio.mp3",
      label: "Original",
      language: "en",
      codec: "mp3",
      default: true
    })

    Repo.insert!(%Embed{space_id: space.id, asset_id: asset.id, hash: "abcdefghij"})
    |> Repo.preload([:space, asset: [:current_video]])
  end

  defp description(embed, language) do
    %AudioDescription{}
    |> AudioDescription.changeset(%{
      video_id: embed.asset.current_video.id,
      language: language,
      audio_filename: "audio_description_#{language}.mp3",
      audio_file_size: 1000,
      vtt_filename: "descriptions_#{language}.vtt",
      vtt_file_size: 100,
      cue_count: 2,
      ducked_cue_count: 1
    })
    |> Repo.insert!()
  end

  defp restore_env(key, nil), do: Application.delete_env(:mave_core, key)
  defp restore_env(key, value), do: Application.put_env(:mave_core, key, value)
end
