defmodule MaveCoreWeb.MultipartParams do
  @moduledoc """
  Keeps a shared budget for file and field data across a multipart form.
  Plug 1.21 limits the two separately. Count every part as Plug decodes it,
  before repeated keys can replace earlier values in the resulting map.
  """

  alias Plug.Conn.Query

  def parser(limit) do
    {:multipart,
     length: limit, file_length: limit, total_length: limit, multipart_to_params: __MODULE__}
  end

  def decode_init(opts), do: {Keyword.fetch!(opts, :total_length), Query.decode_init(opts)}

  def decode_each({_name, headers, body} = part, {remaining, decoder}) do
    remaining = remaining - header_bytes(headers) - body_bytes(body)
    if remaining < 0, do: raise(Plug.Parsers.RequestTooLargeError)

    {remaining, Query.decode_each(part, decoder)}
  end

  def decode_done({_remaining, decoder}), do: Query.decode_done(decoder)

  defp body_bytes(%Plug.Upload{path: path}), do: File.stat!(path).size
  defp body_bytes(data), do: byte_size(data)

  # Preserve Plug 1.20's framing allowance (36 bytes per part and 56 per header).
  defp header_bytes(headers) do
    Enum.reduce(headers, 36, fn {key, value}, size ->
      size + byte_size(key) + byte_size(value) + 56
    end)
  end
end
