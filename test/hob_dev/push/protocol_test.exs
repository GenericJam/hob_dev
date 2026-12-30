defmodule HobDev.Push.ProtocolTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias HobDev.Push.Protocol
  alias HobDev.TestSupport.PushGenerators

  test "decode_header rejects oversized length before reading payload" do
    header = <<"HOBP", 1, 7, 1024::unsigned-big-32>>
    assert {:error, {:frame_too_large, 1024, 512}} = Protocol.decode_header(header, max_frame_size: 512)
  end

  test "decode_frame rejects bad magic and unsupported protocol version" do
    bad_magic = <<"NOPE", 1, 5, 0::unsigned-big-32>>
    bad_ver = <<"HOBP", 99, 5, 0::unsigned-big-32>>

    assert {:error, :invalid_magic} = Protocol.decode_frame(bad_magic)
    assert {:error, {:unsupported_protocol, 99}} = Protocol.decode_frame(bad_ver)
  end

  test "decode_message rejects trailing bytes, invalid utf8, and invalid booleans" do
    assert {:error, :trailing_bytes} = Protocol.decode_message(:manifest_request, <<1>>)
    assert {:error, :invalid_boolean} = Protocol.decode_message(:pair_response, <<2, 0, 0>>)
    assert {:error, :invalid_utf8} = Protocol.decode_message(:pair_response, <<1, 0, 1, 0xFF>>)
  end

  property "every valid message roundtrips through encode_frame and decode_frame" do
    check all msg <- PushGenerators.protocol_message() do
      assert {:ok, frame} = Protocol.encode_frame(msg)
      assert {:ok, ^msg, <<>>} = Protocol.decode_frame(frame)
    end
  end

  property "any proper prefix of a valid frame returns incomplete" do
    check all msg <- PushGenerators.protocol_message(),
              {:ok, frame} = Protocol.encode_frame(msg),
              prefix_len <- StreamData.integer(0..(byte_size(frame) - 1)) do
      prefix = binary_part(frame, 0, prefix_len)
      assert {:incomplete, needed} = Protocol.decode_frame(prefix)
      assert needed > 0
    end
  end

  property "any arbitrary bytes from the network give ok, incomplete, or error and never crash" do
    check all bytes <- StreamData.binary(max_length: 512) do
      result = Protocol.decode_frame(bytes, max_frame_size: 256)

      assert match?({:ok, _, _}, result) or
               match?({:incomplete, _}, result) or
               match?({:error, _}, result)
    end
  end

  property "any arbitrary bytes passed to decode_message give ok or error and never crash" do
    check all kind <- StreamData.member_of(Protocol.message_kinds()),
              bytes <- StreamData.binary(max_length: 256) do
      result = Protocol.decode_message(kind, bytes)
      assert match?({:ok, _}, result) or match?({:error, _}, result)
    end
  end
end
