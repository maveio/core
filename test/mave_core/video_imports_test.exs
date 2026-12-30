defmodule MaveCore.VideoImportsTest do
  use MaveCore.DataCase, async: false
  use Oban.Testing, repo: MaveCore.Repo

  import MaveCore.TestSupport.VimeoStub, only: [video: 1, video: 2]

  alias MaveCore.Accounts
  alias MaveCore.Assets.Subtitle
  alias MaveCore.Embeds
  alias MaveCore.Embeds.Embed
  alias MaveCore.Flow.Run
  alias MaveCore.TestSupport.VimeoStub
  alias MaveCore.VideoImports
  alias MaveCore.VideoImports.Import
  alias MaveCore.Workers.VideoImportWorker

  @connection %{access_token: "member-token", account_id: "/users/1", account_name: "Studio"}

  defmodule OneVideoLimit do
    @behaviour MaveCore.UsageLimits

    def can_create_video_embed?(space) do
      if MaveCore.PublicApi.count_videos(space, show_collections: true) < 1,
        do: :ok,
        else: {:error, :embed_limit_reached}
    end

    def can_add_space_member?(_space, _role), do: :ok

    def can_upload_file?(_space, size) when size > 5000,
      do: {:error, :upload_file_size_limit_exceeded}

    def can_upload_file?(_space, _size), do: :ok
  end

  defmodule PrivatePlayback do
    def available?(_space), do: true
    def apply_visibility(_embed, _visibility), do: :ok
  end

  setup do
    {:ok, user} =
      Accounts.create_user("video-import-#{System.unique_integer([:positive])}@example.com")

    {:ok, user} = Accounts.ensure_default_space(user)
    {:ok, user: user, space: user.current_space_membership.space}
  end

  describe "listing" do
    test "lists every page and explains what cannot be imported", context do
      VimeoStub.install(%{
        videos: [
          video(1),
          video(2, %{"download" => [], "play" => nil}),
          video(3, %{"status" => "transcoding"}),
          video(4, %{"privacy" => %{"view" => "password", "embed" => "public"}}),
          video(5, %{"privacy" => %{"view" => "unlisted", "embed" => "whitelist"}})
        ]
      })

      import = list(context)

      assert import.status == :ready
      summary = VideoImports.summary(import)
      assert %{total: 5, pending: 2, skipped: 3, domain_restricted: 1} = summary
      assert Enum.sort(summary.reasons) == [{"no_file", 1}, {"not_ready", 1}, {"private", 1}]

      # Vimeo's oldest video comes last, like in the video library.
      assert ["Video 5" | _] = import |> VideoImports.report() |> Enum.map(& &1.title)

      assert Enum.map(VideoImports.report(import), & &1.external_embed_url) |> List.last() ==
               "https://player.vimeo.com/video/1"
    end

    test "stores the token encrypted and only lets one import run per space", context do
      VimeoStub.install(%{videos: [video(1)]})
      import = list(context)

      refute import.access_token =~ "member-token"
      refute inspect(import) =~ import.access_token

      assert {:error, :different_account} =
               connect(context, %{@connection | account_id: "/users/2"})

      assert Repo.aggregate(Import, :count) == 1
    end

    test "waits for the rate limit and ends when access was withdrawn", context do
      VimeoStub.install(%{status: 429})
      {:ok, import} = connect(context)
      assert {:snooze, seconds} = run(import, "list")
      assert seconds in 80..90

      VimeoStub.serve(%{status: 401})
      assert :ok = run(import, "list")

      assert %Import{status: :failed, reason: "reconnect", access_token: nil} =
               Repo.reload(import)
    end
  end

  describe "copying" do
    test "keeps the title, nested folder and supplied subtitles", context do
      VimeoStub.install(%{
        videos: [
          video(1, %{
            "name" => "Launch v1.2",
            "parent_project" => %{"uri" => "/users/1/projects/20"}
          })
        ],
        folders: [
          folder(10, "Campaigns", nil),
          folder(20, "Launch", "/users/1/projects/10")
        ],
        tracks: %{
          "1" => [
            track("en-US", "user_uploaded"),
            track("nl", "autogen_speech_to_text")
          ]
        }
      })

      import = context |> list() |> start()
      assert {:snooze, 15} = run(import, "copy")

      assert [%{status: :processing, embed: embed}] = VideoImports.report(import)
      embed = Repo.preload(embed, asset: :current_video)
      assert embed.asset.name == "Launch v1.2"

      # Vimeo's redirect is resolved, because processing refuses redirects.
      assert %Run{} = flow_run = latest_run(context.space, embed)
      assert inspect(flow_run.input) =~ "https://storage.example.com/original/1"

      assert folder_path(context.space, embed) == ["Campaigns", "Launch"]

      finish(flow_run, "succeeded")
      assert :ok = run(import, "copy")

      assert [%{status: :completed, reason: nil, subtitles: subtitles}] =
               VideoImports.report(import)

      assert subtitles == %{}
      assert [%Subtitle{language: "en"}] = Repo.all(Subtitle)

      # Vimeo's terms require removing the token once it is no longer needed.
      assert %Import{status: :completed, access_token: nil} = Repo.reload(import)
      assert_received {:vimeo, "DELETE", "/tokens"}
    end

    test "copies a few videos at a time and continues after a failed one", context do
      VimeoStub.install(%{videos: Enum.map(1..7, &video/1)})
      import = context |> list() |> start()

      assert {:snooze, 15} = run(import, "copy")
      assert %{processing: 5, pending: 2} = VideoImports.summary(import)

      [first | _] = processing(import)
      context.space |> latest_run(first.embed) |> finish("failed")

      assert {:snooze, 15} = run(import, "copy")
      assert %{processing: 5, pending: 1, failed: 1} = VideoImports.summary(import)
    end

    test "never makes a private video public", context do
      private = video(1, %{"privacy" => %{"view" => "nobody", "embed" => "private"}})
      VimeoStub.install(%{videos: [video(1), video(2)]})
      import = context |> list() |> start()

      # The owner made it private after the list was reviewed.
      VimeoStub.serve(%{videos: [private, video(2)]})
      run(import, "copy")

      assert %{skipped: 1, processing: 1, reasons: [{"private", 1}]} =
               VideoImports.summary(import)

      put_env(:playback_adapter, PrivatePlayback)
      stop(import)
      VimeoStub.serve(%{videos: [private]})
      import = context |> list() |> start()
      run(import, "copy")

      assert [%{embed: %Embed{playback_visibility: :private}}] = VideoImports.report(import)
    end

    test "pauses at the space limit and continues once there is room", context do
      put_env(:usage_limits_backend, OneVideoLimit)

      large = [
        %{"quality" => "source", "size" => 6000, "link" => "https://files.example.com/a/1"}
      ]

      VimeoStub.install(%{videos: [video(1), video(2), video(3, %{"download" => large})]})
      import = context |> list() |> start()

      assert {:snooze, 15} = run(import, "copy")
      assert %Import{status: :paused, reason: "embed_limit_reached"} = Repo.reload(import)
      assert %{processing: 1, pending: pending} = VideoImports.summary(import)
      assert pending > 0

      put_env(:usage_limits_backend, nil)
      import |> Repo.reload() |> start()
      assert {:snooze, 15} = run(import, "copy")
      assert %{pending: 0} = VideoImports.summary(import)
    end

    test "leaves out files above the size limit", context do
      put_env(:usage_limits_backend, OneVideoLimit)

      large = [
        %{"quality" => "source", "size" => 6000, "link" => "https://files.example.com/a/1"}
      ]

      VimeoStub.install(%{videos: [video(1, %{"download" => large})]})
      import = context |> list() |> start()

      assert :ok = run(import, "copy")
      assert %{reasons: [{"too_large", 1}]} = VideoImports.summary(import)
      assert Repo.aggregate(Embed, :count) == 0
    end

    test "continues with a new token when access expires", context do
      library = %{videos: [video(1)]}
      VimeoStub.install(library)
      import = context |> list() |> start()

      VimeoStub.serve(Map.put(library, :status, 401))
      assert :ok = run(import, "copy")
      assert %Import{status: :paused, reason: "reconnect"} = Repo.reload(import)

      VimeoStub.serve(library)
      assert {:ok, %Import{status: :running}} = connect(context)
      assert {:snooze, 15} = run(import, "copy")
      assert %{processing: 1} = VideoImports.summary(import)
    end

    test "stopping removes the token and leaves out what was not copied", context do
      VimeoStub.install(%{videos: Enum.map(1..6, &video/1)})
      import = context |> list() |> start()
      run(import, "copy")

      assert {:ok, %Import{status: :cancelled, access_token: nil}} = stop(import)
      assert_received {:vimeo, "DELETE", "/tokens"}
      assert %{processing: 5, skipped: 1} = VideoImports.summary(import)

      # Videos that were already copied still finish.
      for item <- processing(import),
          do: context.space |> latest_run(item.embed) |> finish("succeeded")

      assert :ok = run(import, "copy")
      assert %{completed: 5, skipped: 1} = VideoImports.summary(import)
      assert Repo.reload(import).status == :cancelled
    end

    test "a second import only copies what is missing", context do
      VimeoStub.install(%{videos: [video(1), video(2)]})
      import = context |> list() |> start()
      run(import, "copy")

      [newest, oldest] = VideoImports.report(import)
      context.space |> latest_run(newest.embed) |> finish("succeeded")
      context.space |> latest_run(oldest.embed) |> finish("failed")
      assert :ok = run(import, "copy")

      VimeoStub.serve(%{videos: [video(1), video(2), video(3)]})
      import = list(context)

      assert %{pending: 2, reasons: [{"already_imported", 1}]} = VideoImports.summary(import)

      # The list still maps the earlier video to its embed.
      assert Enum.find(VideoImports.report(import), &(&1.external_id == "/videos/2")).embed_id ==
               newest.embed_id
    end
  end

  test "pauses instead of appearing busy when copying keeps failing", context do
    VimeoStub.install(%{videos: [video(1)]})
    import = context |> list() |> start()
    Req.Test.stub(MaveCore.VideoImports.Vimeo, fn _conn -> raise "synthetic failure" end)

    assert_raise RuntimeError, fn -> run(import, "copy", attempt: 1) end
    assert Repo.reload(import).status == :running
    assert_raise RuntimeError, fn -> run(import, "copy", attempt: 5) end
    assert %Import{status: :paused, reason: "interrupted"} = Repo.reload(import)
  end

  test "disconnects an import that nobody finished", context do
    VimeoStub.install(%{videos: [video(1)]})
    import = list(context)

    assert [%{scheduled_at: scheduled_at}] =
             all_enqueued(worker: VideoImportWorker, args: %{step: "expire"})

    assert DateTime.diff(scheduled_at, DateTime.utc_now(), :day) in 29..30

    running = start(import)
    assert {:snooze, _seconds} = run(running, "expire")

    VideoImports.interrupt(import.id)
    assert :ok = run(import, "expire")
    assert %Import{status: :cancelled, access_token: nil} = Repo.reload(import)
    assert_received {:vimeo, "DELETE", "/tokens"}
  end

  test "an import is only found through its own space", context do
    VimeoStub.install(%{videos: [video(1)]})
    import = list(context)
    {:ok, other} = Accounts.create_user("other-#{System.unique_integer([:positive])}@example.com")
    {:ok, other} = Accounts.ensure_default_space(other)

    assert VideoImports.get(context.space, import.id)
    refute VideoImports.get(other.current_space_membership.space, import.id)
    refute VideoImports.current(other.current_space_membership.space)
  end

  # Processing itself is covered elsewhere, so its jobs stay queued.
  defp manual(fun), do: Oban.Testing.with_testing_mode(:manual, fun)

  defp connect(%{space: space, user: user}, connection \\ @connection),
    do: manual(fn -> VideoImports.connect(space, user, connection) end)

  defp list(context) do
    {:ok, import} = connect(context)
    assert :ok = run(import, "list")
    Repo.reload(import)
  end

  defp start(import) do
    {:ok, import} = manual(fn -> VideoImports.start(import) end)
    import
  end

  defp stop(import), do: manual(fn -> VideoImports.stop(import) end)

  defp run(import, step, opts \\ []) do
    manual(fn ->
      perform_job(VideoImportWorker, %{"import_id" => import.id, "step" => step}, opts)
    end)
  end

  defp processing(import),
    do: import |> VideoImports.report() |> Enum.filter(&(&1.status == :processing))

  defp latest_run(space, embed), do: Embeds.latest_flow_run(space.hash, embed.hash)
  defp finish(run, status), do: run |> Ecto.Changeset.change(status: status) |> Repo.update!()

  defp folder(id, name, parent) do
    %{
      "uri" => "/users/1/projects/#{id}",
      "name" => name,
      "metadata" => %{"connections" => %{"parent_folder" => parent && %{"uri" => parent}}}
    }
  end

  defp track(language, provenance) do
    %{
      "uri" => "/texttracks/#{language}",
      "active" => true,
      "type" => "subtitles",
      "language" => language,
      "provenance" => provenance,
      "link" => "https://files.example.com/subtitles/#{language}"
    }
  end

  defp folder_path(space, embed) do
    embed
    |> Stream.unfold(fn embed ->
      folder = Embeds.parent_folder(embed, space)
      folder && {folder, folder}
    end)
    |> Enum.map(&Repo.preload(&1, :collection).collection.name)
    |> Enum.reverse()
  end

  defp put_env(key, value) do
    previous = Application.get_env(:mave_core, key)

    set =
      &if(&1,
        do: Application.put_env(:mave_core, key, &1),
        else: Application.delete_env(:mave_core, key)
      )

    set.(value)
    on_exit(fn -> set.(previous) end)
  end
end
