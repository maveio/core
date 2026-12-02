defmodule MaveCore.Playback.ObjectAccessTest do
  use MaveCore.DataCase, async: false

  import Plug.Conn

  alias MaveCore.Embeds.Embed
  alias MaveCore.Media.Storage
  alias MaveCore.Spaces.Space

  setup {Req.Test, :verify_on_exit!}

  setup do
    previous_req = Req.default_options()
    previous_providers = Application.get_env(:mave_core, :storage_providers)
    previous_spaces = Application.get_env(:mave_core, :object_acl_playback_spaces, [])

    Req.default_options(plug: {Req.Test, __MODULE__})
    Application.put_env(:mave_core, :object_acl_playback_spaces, ["demo1"])

    Application.put_env(:mave_core, :storage_providers, %{
      "eu" => [
        endpoint: "https://s3.example.test",
        access_key_id: "test-access",
        secret_access_key: "test-secret",
        region: "fr-par",
        object_acl: true
      ]
    })

    on_exit(fn ->
      Req.default_options(previous_req)
      Application.put_env(:mave_core, :storage_providers, previous_providers || %{})
      Application.put_env(:mave_core, :object_acl_playback_spaces, previous_spaces)
    end)

    space = Repo.insert!(%Space{hash: "demo1", region: "eu"})
    embed = Repo.insert!(%Embed{space_id: space.id, hash: "video00001"})
    %{space: space, embed: embed, bucket: Storage.bucket_for_space(space.hash, space.region)}
  end

  test "an ordinary write stages the object privately before granting public read", context do
    %{space: space, embed: embed, bucket: bucket} = context
    key = embed.hash <> "/v0/original"

    Req.Test.expect(__MODULE__, fn conn ->
      assert conn.method == "PUT"
      assert conn.query_string == ""
      assert get_req_header(conn, "x-amz-acl") == ["private"]
      send_resp(conn, 200, "")
    end)

    expect_public_acl(key)
    assert {:ok, _} = Storage.put_public(bucket, key, "original", "video/mp4", space.region)
  end

  test "worker PUT and multipart destinations are private from issuance", context do
    %{space: space, embed: embed, bucket: bucket} = context
    key = embed.hash <> "/v0/segment_001.m4s"
    Req.Test.set_req_test_to_shared()

    assert {:ok, %{"headers" => %{"x-amz-acl" => "private"}}} =
             Storage.presigned_put_url(bucket, key, space.region, "video/mp4", 10)

    Req.Test.expect(__MODULE__, fn conn ->
      assert conn.method == "POST"
      assert conn.query_string == "uploads"
      assert get_req_header(conn, "x-amz-acl") == ["private"]

      send_resp(
        conn,
        200,
        "<InitiateMultipartUploadResult><UploadId>upload</UploadId></InitiateMultipartUploadResult>"
      )
    end)

    assert {:ok, _session} =
             Storage.start_presigned_multipart_upload(bucket, key, space.region, "video/mp4",
               max_bytes: 10
             )
  end

  test "late worker uploads use current protecting, private, publishing and deleted states",
       context do
    %{space: space, embed: embed, bucket: bucket} = context
    key = embed.hash <> "/v1/late.mp4"

    for status <- [:protecting, :private, :publishing] do
      embed |> change(playback_status: status) |> Repo.update!()
      assert :ok = Storage.publish_written_objects(bucket, [key], space.region)
    end

    embed |> Repo.reload!() |> change(playback_status: :public) |> Repo.update!()
    expect_public_acl(key)
    assert :ok = Storage.publish_written_objects(bucket, [key], space.region)

    embed |> change(deleted_at: DateTime.utc_now()) |> Repo.update!()
    assert :ok = Storage.publish_written_objects(bucket, [key], space.region)
  end

  defp expect_public_acl(key) do
    Req.Test.expect(__MODULE__, fn conn ->
      assert conn.method == "PUT"
      assert String.ends_with?(conn.request_path, "/" <> key)
      assert conn.query_string == "acl"
      assert get_req_header(conn, "x-amz-acl") == ["public-read"]
      send_resp(conn, 200, "")
    end)
  end
end
