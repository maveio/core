defmodule MaveCoreWeb.RequestLimitsTest do
  use ExUnit.Case, async: true

  import Phoenix.ConnTest, only: [assert_error_sent: 2]

  @limit 2_000_000

  test "JSON and form bodies keep their existing limits" do
    for {type, prefix, suffix} <- [
          {"application/json", ~s({"data":"), ~s("})},
          {"application/x-www-form-urlencoded", "data=", ""}
        ] do
      value = :binary.copy("a", @limit - byte_size(prefix) - byte_size(suffix))
      assert request(type, prefix <> value <> suffix).body_params["data"] == value

      assert_error_sent 413, fn ->
        request(type, prefix <> value <> "a" <> suffix)
      end
    end
  end

  test "uploaded files and form fields share one budget, including repeated fields" do
    field = :binary.copy("a", 600_000)
    file = :binary.copy("b", 1_100_000)

    assert %{"file" => %Plug.Upload{path: path}, "data" => ^field} =
             upload([field], file).body_params

    assert File.read!(path) == file
    assert_error_sent 413, fn -> upload([field, field], file) end
    assert_error_sent 413, fn -> upload([], :binary.copy("a", @limit + 1)) end
  end

  defp upload(fields, file) do
    parts =
      for field <- fields do
        ["--boundary\r\ncontent-disposition: form-data; name=\"data\"\r\n\r\n", field, "\r\n"]
      end

    body = [
      parts,
      "--boundary\r\ncontent-disposition: form-data; name=\"file\"; filename=\"sample.bin\"\r\n\r\n",
      file,
      "\r\n--boundary--\r\n"
    ]

    request("multipart/form-data; boundary=boundary", IO.iodata_to_binary(body))
  end

  # An unsigned request reaches the hook only after the endpoint parsed it.
  defp request(type, body) do
    conn =
      Plug.Test.conn(:post, "/internal/upload-hooks/tusd", body)
      |> Plug.Conn.put_req_header("content-type", type)
      |> MaveCoreWeb.Endpoint.call([])

    assert conn.status == 403
    conn
  end
end
