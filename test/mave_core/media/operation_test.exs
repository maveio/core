defmodule MaveCore.Media.OperationTest do
  use ExUnit.Case, async: true
  alias MaveCore.Media.Operation

  test "a decline unwinds before publication and restores the enclosing processor" do
    command = fn -> Operation.run({:hls_video, "dest"}, "source", fn -> :default end) end
    outer = fn :hls_video, "source", "dest" -> :ok end
    inner = fn _, _, _ -> :decline end
    assert :default = command.()

    Operation.with_processor(outer, fn ->
      assert :declined =
               Operation.with_processor(inner, fn ->
                 command.()
                 flunk("published a declined operation")
               end)

      assert {"", 0} = command.()
      assert :default == Task.async(command) |> Task.await()
      assert :default == Operation.run(nil, "source", fn -> :default end)
    end)

    assert :default = command.()
  end

  test "cancellation is distinct from a decline" do
    assert {:error, :media_operation_cancelled} =
             Operation.with_processor(fn _, _, _ -> :cancelled end, fn ->
               Operation.run({{:peaks, 1}, "file"}, "source", fn ->
                 flunk("unexpected processing")
               end)
             end)
  end
end
