defmodule MaveCore.Workers.ImageProcessorTest do
  use ExUnit.Case
  import ExUnit.CaptureLog

  alias MaveCore.Media.{Manifest, Storage}
  alias MaveCore.TestSupport.{BusyImageGenerationCoordinator, FlowStorageAdapterStub}
  alias MaveCore.Workers.ImageProcessor

  defmodule ClaimingImageGenerationCoordinator do
    @moduledoc false

    def claim(_key, _ttl_ms), do: {:ok, "image-owner"}
    def release(_key, "image-owner"), do: :ok
  end

  defmodule TimeoutFlameCaller do
    @moduledoc false

    def call(pool, _fun) do
      send(self(), {:image_flame_pool, pool})
      exit(:timeout)
    end
  end

  defmodule PermissiveImageVariantBudget do
    @moduledoc false

    def reserve(_space_hash, _embed_hash, _output_path), do: {:ok, :existing}
  end

  setup do
    original = Application.get_env(:mave_core, :image_variant_budget_module)
    Application.put_env(:mave_core, :image_variant_budget_module, PermissiveImageVariantBudget)

    on_exit(fn -> restore_env(:image_variant_budget_module, original) end)
  end

  defmodule ExhaustedVariantBudget do
    def reserve(_, _, _), do: {:error, :limit_reached}
  end

  defmodule LocalFrameCaller do
    def call(_pool, fun), do: fun.()
  end

  defmodule Renderer do
    @behaviour MaveCore.Media.FrameRenderer

    @impl true
    def render(request, read_segment) do
      send(self(), {:render, request})

      case Process.get(:render) do
        :ok ->
          send(self(), {:segment, read_segment.()})
          {:ok, "rendered"}

        :crash ->
          exit(:timeout)

        :empty ->
          {:ok, ""}

        _ ->
          :fallback
      end
    end
  end

  describe "configured frame renderer" do
    setup do
      for {key, value} <- [
            storage_module: FlowStorageAdapterStub,
            image_frame_renderer: Renderer,
            image_flame_caller: TimeoutFlameCaller,
            image_generation_coordinator_module: ClaimingImageGenerationCoordinator
          ] do
        original = Application.get_env(:mave_core, key)
        Application.put_env(:mave_core, key, value)
        on_exit(fn -> restore_env(key, original) end)
      end

      FlowStorageAdapterStub.reset!()
      on_exit(fn -> FlowStorageAdapterStub.reset!() end)
      region = MaveCore.Spaces.get_region("fast1")
      bucket = FlowStorageAdapterStub.bucket_for_space("fast1", region)
      id = "renderer01"

      put = fn key, data ->
        FlowStorageAdapterStub.put(
          bucket,
          id <> "/" <> key,
          data,
          "application/octet-stream",
          region
        )
      end

      put.("manifest.json", Jason.encode!(%{video: %{version: 1}}))
      put_test_playlists(bucket, id, region, "1920x1080")

      put.("v1/720p/playlist.m3u8", """
      #EXTM3U
      #EXT-X-MAP:URI="init.mp4"
      #EXTINF:4.500000,
      first.m4s
      #EXTINF:4.500000,
      second.m4s
      """)

      put.("v1/720p/init.mp4", "init")
      put.("v1/720p/second.m4s", "part")
      %{id: id, store: put, bucket: bucket, region: region}
    end

    test "uses the selected segment once and reuses the canonical cache", %{id: id} do
      Process.put(:render, :ok)

      assert {:ok, path, "rendered"} =
               ImageProcessor.process("fast1", id, 5.029, format: "jpeg", width: 325)

      assert_received {:render,
                       %{
                         width: 320,
                         height: 180,
                         format: "jpg",
                         offset_us: 500_000,
                         version: 1,
                         purpose: :public_api
                       }}

      assert_received {:segment, {:ok, "initpart"}}
      assert {:ok, ^path, "rendered"} = ImageProcessor.process("fast1", id, 5, width: 320)
      refute_received {:render, _}
      refute_received {:image_flame_pool, _}
    end

    test "a saved thumbnail keeps sub-second precision and checks the current version", %{id: id} do
      Process.put(:render, :ok)
      assert {:error, :not_found} = ImageProcessor.process_thumbnail("fast1", id, 5.02, "webp", 2)
      refute_received {:render, _}
      assert {:ok, _, "rendered"} = ImageProcessor.process_thumbnail("fast1", id, 5.02, "webp", 1)

      assert_received {:render,
                       %{
                         width: 1280,
                         height: 720,
                         format: "webp",
                         offset_us: 520_000,
                         purpose: :published_thumbnail
                       }}
    end

    test "a busy or failed renderer falls back without reading the segment", %{id: id} do
      for mode <- [:fallback, :crash, :empty] do
        Process.put(:render, mode)

        assert {:error, :generation_in_progress} =
                 ImageProcessor.process("fast1", id, 5, format: "avif", height: 360)

        assert_received {:render, %{width: 569, height: 320, format: "avif"}}
        assert_received {:image_flame_pool, _}
        refute_received {:segment, _}
      end
    end

    test "does not dispatch rejected variants", %{id: id} do
      Application.put_env(:mave_core, :image_variant_budget_module, ExhaustedVariantBudget)
      assert {:error, :variant_limit_reached} = ImageProcessor.process("fast1", id, 5)
      refute_received {:render, _}
    end

    test "respects a small portrait source and an explicit box", ctx do
      put_test_playlists(ctx.bucket, ctx.id, ctx.region, "540x960")
      Process.put(:render, :ok)
      assert {:ok, _, "rendered"} = ImageProcessor.process_thumbnail("fast1", ctx.id, 1, "jpg", 1)
      assert_received {:render, %{width: 540, height: 960}}

      assert {:ok, _, "rendered"} =
               ImageProcessor.process("fast1", ctx.id, 1, width: 321, height: 630)

      assert_received {:render, %{width: 320, height: 640}}
    end

    test "a fallback playlist or a non-local segment stays on the standard path", ctx do
      ctx.store.("v1/720p/playlist.m3u8", "#EXTM3U\n#EXTINF:4.5,\n../part.m4s\n")
      assert {:error, :generation_in_progress} = ImageProcessor.process("fast1", ctx.id, 1)
      assert_received {:image_flame_pool, _}
      refute_received {:render, _}

      ctx.store.("manifest.json", Jason.encode!(%{video: %{version: 2}}))

      ctx.store.(
        "playlist.m3u8",
        "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=200000,RESOLUTION=640x360\nsd.m3u8\n"
      )

      ctx.store.("sd.m3u8", "#EXTM3U\n#EXTINF:4.5,\npart.m4s\n")
      assert {:error, :generation_in_progress} = ImageProcessor.process("fast1", ctx.id, 1)
      assert_received {:image_flame_pool, _}
      refute_received {:render, _}
    end
  end

  @tag :tmp_dir
  test "timestamp thumbnails respect the long edge and retain small sources", %{tmp_dir: dir} do
    for {key, value} <- [
          storage_module: FlowStorageAdapterStub,
          image_flame_caller: LocalFrameCaller,
          image_generation_budget: [per_minute: 0, per_day: 0],
          image_variant_budget_module: ExhaustedVariantBudget,
          image_generation_coordinator_module: ClaimingImageGenerationCoordinator
        ] do
      original = Application.get_env(:mave_core, key)
      Application.put_env(:mave_core, key, value)
      on_exit(fn -> restore_env(key, original) end)
    end

    FlowStorageAdapterStub.reset!()
    on_exit(fn -> FlowStorageAdapterStub.reset!() end)
    region = MaveCore.Spaces.get_region("fast1")
    bucket = FlowStorageAdapterStub.bucket_for_space("fast1", region)

    for {size, expected} <- [
          {"1920x1080", "1280x720"},
          {"1080x1920", "720x1280"},
          {"640x360", "640x360"}
        ] do
      id = "test#{size}"
      path = Path.join(dir, "sample.mp4")

      assert {_, 0} =
               System.cmd(
                 "ffmpeg",
                 ~w(-v error -f lavfi -i testsrc2=size=#{size}:rate=5:duration=1 -c:v libx264 -y) ++
                   [path]
               )

      FlowStorageAdapterStub.put(
        bucket,
        "#{id}/manifest.json",
        Jason.encode!(%{video: %{version: 1}}),
        "application/json",
        region
      )

      put_test_playlists(bucket, id, region, size)

      FlowStorageAdapterStub.put(
        bucket,
        "#{id}/v1/720p/segment0.m4s",
        File.read!(path),
        "video/mp4",
        region
      )

      assert {:error, {:rate_limited, _}} =
               ImageProcessor.process("fast1", id, 0.25, purpose: :published_thumbnail)

      assert {:ok, key, data} =
               ImageProcessor.process_thumbnail("fast1", id, 0.25, "jpg", 1)

      assert key =~ "_0.25_edge"
      output = Path.join(dir, "thumbnail.jpg")
      File.write!(output, data)

      assert {dims, 0} =
               System.cmd(
                 "ffprobe",
                 ~w(-v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0:s=x) ++
                   [output]
               )

      assert String.trim(dims) == expected
    end
  end

  test "public image variants remain limited when publishing bypasses public quotas" do
    for {key, value} <- [
          storage_module: FlowStorageAdapterStub,
          image_variant_budget_module: ExhaustedVariantBudget,
          image_generation_coordinator_module: ClaimingImageGenerationCoordinator,
          image_flame_caller: TimeoutFlameCaller
        ] do
      original = Application.get_env(:mave_core, key)
      Application.put_env(:mave_core, key, value)
      on_exit(fn -> restore_env(key, original) end)
    end

    FlowStorageAdapterStub.reset!()
    on_exit(fn -> FlowStorageAdapterStub.reset!() end)
    region = MaveCore.Spaces.get_region("fast1")
    bucket = FlowStorageAdapterStub.bucket_for_space("fast1", region)
    id = "quotaTest1"

    FlowStorageAdapterStub.put(
      bucket,
      "#{id}/manifest.json",
      Jason.encode!(%{video: %{version: 1}}),
      "application/json",
      region
    )

    put_test_playlists(bucket, id, region)
    assert {:error, :variant_limit_reached} = ImageProcessor.process("fast1", id, 0.25)
    refute_received {:image_flame_pool, _}

    assert {:error, :generation_in_progress} =
             ImageProcessor.process_thumbnail("fast1", id, 0.25, "webp", 1)

    assert_received {:image_flame_pool, _}
  end

  test "bounded thumbnails cannot reuse full-resolution cached images" do
    manifest = %Manifest{video: %{version: 1}}
    bounded = ImageProcessor.cache_output_path("example", manifest, 2.0, long_edge: 1280)
    refute bounded == ImageProcessor.cache_output_path("example", manifest, 2.0)
    refute bounded == ImageProcessor.cache_output_path("example", manifest, 2.0, width: 1280)
  end

  test "cache_output_path uses the current manifest version" do
    assert ImageProcessor.cache_output_path("abc123", %Manifest{video: %{version: 0}}, 4.0,
             width: 50
           ) ==
             "abc123/_images/abc123_4.0_w50.jpg"

    assert ImageProcessor.cache_output_path("abc123", %Manifest{video: %{version: 2}}, 4.0,
             width: 50
           ) ==
             "abc123/_images/v2/abc123_4.0_w50.jpg"
  end

  test "process/4 returns not found without FLAME when the source playlist is missing" do
    original_storage_module = Application.get_env(:mave_core, :storage_module)

    Application.put_env(:mave_core, :storage_module, FlowStorageAdapterStub)
    FlowStorageAdapterStub.reset!()

    on_exit(fn ->
      if is_nil(original_storage_module) do
        Application.delete_env(:mave_core, :storage_module)
      else
        Application.put_env(:mave_core, :storage_module, original_storage_module)
      end
    end)

    space_hash = "fast1"
    embed_hash = "NoSource01"
    region = MaveCore.Spaces.get_region(space_hash)
    bucket = FlowStorageAdapterStub.bucket_for_space(space_hash, region)

    manifest_json =
      Jason.encode!(%{
        video: %{version: 1}
      })

    assert {:ok, _} =
             FlowStorageAdapterStub.put(
               bucket,
               "#{embed_hash}/manifest.json",
               manifest_json,
               "application/json",
               region
             )

    log =
      capture_log([level: :info], fn ->
        assert {:error, :not_found} =
                 ImageProcessor.process(space_hash, embed_hash, 0.0, format: "webp")
      end)

    assert log =~ "Skipping image generation for #{space_hash}/#{embed_hash}"
    refute log =~ "generating via FLAME"
    refute log =~ "Starting image generation"
  end

  test "process/4 waits instead of spawning FLAME when generation is already in progress" do
    original_storage_module = Application.get_env(:mave_core, :storage_module)

    original_coordinator_module =
      Application.get_env(:mave_core, :image_generation_coordinator_module)

    original_singleflight = Application.get_env(:mave_core, :image_generation_singleflight)

    Application.put_env(:mave_core, :storage_module, FlowStorageAdapterStub)

    Application.put_env(
      :mave_core,
      :image_generation_coordinator_module,
      BusyImageGenerationCoordinator
    )

    Application.put_env(:mave_core, :image_generation_singleflight,
      lock_ttl_ms: 1_000,
      wait_timeout_ms: 1,
      wait_poll_ms: 1
    )

    FlowStorageAdapterStub.reset!()

    on_exit(fn ->
      restore_env(:storage_module, original_storage_module)
      restore_env(:image_generation_coordinator_module, original_coordinator_module)
      restore_env(:image_generation_singleflight, original_singleflight)
      FlowStorageAdapterStub.reset!()
    end)

    space_hash = "fast1"
    embed_hash = "InFlight01"
    region = MaveCore.Spaces.get_region(space_hash)
    bucket = FlowStorageAdapterStub.bucket_for_space(space_hash, region)

    manifest_json =
      Jason.encode!(%{
        video: %{version: 1}
      })

    assert {:ok, _} =
             FlowStorageAdapterStub.put(
               bucket,
               "#{embed_hash}/manifest.json",
               manifest_json,
               "application/json",
               region
             )

    put_test_playlists(bucket, embed_hash, region)

    log =
      capture_log([level: :info], fn ->
        assert {:error, :generation_in_progress} =
                 ImageProcessor.process(space_hash, embed_hash, 0.0, format: "webp")
      end)

    assert log =~ "Timed out waiting for in-flight image generation"
    refute log =~ "Starting image generation"
    refute log =~ "claimed image generation via FLAME"
  end

  test "process/4 returns generation in progress when image FLAME checkout times out" do
    original_storage_module = Application.get_env(:mave_core, :storage_module)

    original_coordinator_module =
      Application.get_env(:mave_core, :image_generation_coordinator_module)

    original_flame_caller = Application.get_env(:mave_core, :image_flame_caller)
    original_image_flame_pool = Application.get_env(:mave_core, :image_flame_pool)

    Application.put_env(:mave_core, :storage_module, FlowStorageAdapterStub)
    Application.put_env(:mave_core, :image_flame_caller, TimeoutFlameCaller)
    Application.put_env(:mave_core, :image_flame_pool, MaveCore.Workers.ImageFlameRunner)

    Application.put_env(
      :mave_core,
      :image_generation_coordinator_module,
      ClaimingImageGenerationCoordinator
    )

    FlowStorageAdapterStub.reset!()

    on_exit(fn ->
      restore_env(:storage_module, original_storage_module)
      restore_env(:image_generation_coordinator_module, original_coordinator_module)
      restore_env(:image_flame_caller, original_flame_caller)
      restore_env(:image_flame_pool, original_image_flame_pool)
      FlowStorageAdapterStub.reset!()
    end)

    space_hash = "fast1"
    embed_hash = "Timeout01"
    region = MaveCore.Spaces.get_region(space_hash)
    bucket = FlowStorageAdapterStub.bucket_for_space(space_hash, region)

    manifest_json =
      Jason.encode!(%{
        video: %{version: 1}
      })

    assert {:ok, _} =
             FlowStorageAdapterStub.put(
               bucket,
               "#{embed_hash}/manifest.json",
               manifest_json,
               "application/json",
               region
             )

    put_test_playlists(bucket, embed_hash, region)

    log =
      capture_log([level: :warning], fn ->
        assert {:error, :generation_in_progress} =
                 ImageProcessor.process(space_hash, embed_hash, 0.0, format: "webp", width: 100)
      end)

    assert log =~ "Image generation via FLAME timed out"
    assert_received {:image_flame_pool, MaveCore.Workers.ImageFlameRunner}
  end

  test "process/4 serves existing thumbnail for default poster requests before FLAME" do
    original_storage_module = Application.get_env(:mave_core, :storage_module)

    Application.put_env(:mave_core, :storage_module, FlowStorageAdapterStub)
    FlowStorageAdapterStub.reset!()

    on_exit(fn ->
      restore_env(:storage_module, original_storage_module)
      FlowStorageAdapterStub.reset!()
    end)

    space_hash = "fast1"
    embed_hash = "Thumb01"
    region = MaveCore.Spaces.get_region(space_hash)
    bucket = FlowStorageAdapterStub.bucket_for_space(space_hash, region)
    thumbnail_data = "existing webp thumbnail"

    manifest_json =
      Jason.encode!(%{
        video: %{version: 1}
      })

    assert {:ok, _} =
             FlowStorageAdapterStub.put(
               bucket,
               "#{embed_hash}/manifest.json",
               manifest_json,
               "application/json",
               region
             )

    assert {:ok, _} =
             FlowStorageAdapterStub.put_public(
               bucket,
               "#{embed_hash}/thumbnail.webp",
               thumbnail_data,
               "image/webp",
               region
             )

    output_path = "#{embed_hash}/_images/v1/#{embed_hash}_0.0.webp"

    assert {:ok, ^output_path, ^thumbnail_data} =
             ImageProcessor.process(space_hash, embed_hash, 0.0, format: "webp")

    assert {:ok, ^thumbnail_data} = FlowStorageAdapterStub.get(bucket, output_path, region)
    assert FlowStorageAdapterStub.public?(bucket, output_path, region)
  end

  @tag :integration
  test "process/4 generates image data successfully" do
    original_storage_module = Application.get_env(:mave_core, :storage_module)
    Application.put_env(:mave_core, :storage_module, Storage)

    on_exit(fn -> restore_env(:storage_module, original_storage_module) end)

    space = "ubg50"
    embed = "LeDE9v86ye"
    time = 4.0

    {:ok, path, data} = ImageProcessor.process(space, embed, time, width: 50)

    assert is_binary(path)
    assert is_binary(data)
    assert byte_size(data) > 0
    assert String.ends_with?(path, ".jpg")
  end

  defp restore_env(key, nil), do: Application.delete_env(:mave_core, key)
  defp restore_env(key, value), do: Application.put_env(:mave_core, key, value)

  defp put_test_playlists(bucket, embed_hash, region, size \\ "1280x720") do
    assert {:ok, _} =
             FlowStorageAdapterStub.put(
               bucket,
               "#{embed_hash}/v1/playlist.m3u8",
               "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=2800000,RESOLUTION=#{size}\n720p/playlist.m3u8\n",
               "application/vnd.apple.mpegurl",
               region
             )

    assert {:ok, _} =
             FlowStorageAdapterStub.put(
               bucket,
               "#{embed_hash}/v1/720p/playlist.m3u8",
               "#EXTM3U\n#EXTINF:4.500000,\nsegment0.m4s\n#EXT-X-ENDLIST\n",
               "application/vnd.apple.mpegurl",
               region
             )
  end
end
