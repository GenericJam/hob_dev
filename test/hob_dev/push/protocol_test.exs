defmodule HobDev.Push.ProtocolTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias HobDev.Push.Protocol
  alias HobDev.TestSupport.PushGenerators

  # A whole frame as a reader takes it: the header, then as much as the header says.
  defp read(bytes, allowed \\ Protocol.kinds()) do
    header_size = Protocol.header_size()

    with <<header::binary-size(^header_size), rest::binary>> <- bytes,
         {:ok, kind, size} <- Protocol.decode_header(header, allowed),
         <<payload::binary-size(^size), rest::binary>> <- rest,
         {:ok, message} <- Protocol.decode(kind, payload) do
      {:ok, message, rest}
    else
      too_short when is_binary(too_short) -> {:error, :closed}
      {:error, _reason} = error -> error
    end
  end

  defp frame(message) do
    {:ok, frame} = Protocol.encode(message)
    IO.iodata_to_binary(frame)
  end

  defp header(kind, size) do
    <<start::binary-size(6), _size::32, _payload::binary>> = frame(sample(kind))
    <<start::binary, size::32>>
  end

  defp sample(:push), do: {:push, %{base: <<0::256>>, modules: [], delete: []}}
  defp sample(:manifest_request), do: {:manifest_request, %{}}
  defp sample(:pair_proof), do: {:pair_proof, %{proof: <<0::256>>, label: "x"}}

  property "reading what was written gives the same message and leaves what follows" do
    check all(message <- PushGenerators.message(), rest <- binary()) do
      assert read(frame(message) <> rest) == {:ok, message, rest}
    end
  end

  property "a frame that ends early is never taken for a message" do
    check all(
            message <- PushGenerators.message(),
            frame = frame(message),
            size <- integer(0..(byte_size(frame) - 1))
          ) do
      assert read(binary_part(frame, 0, size)) == {:error, :closed}
    end
  end

  property "a payload that ends early, in a frame that says so, is an error" do
    check all(
            {kind, _body} = message <- PushGenerators.message(),
            <<_header::binary-size(10), payload::binary>> = frame(message),
            payload != "",
            size <- integer(0..(byte_size(payload) - 1))
          ) do
      assert Protocol.decode(kind, binary_part(payload, 0, size)) == {:error, {:malformed, kind}}
    end
  end

  property "a payload with bytes to spare is an error" do
    check all(
            {kind, _body} = message <- PushGenerators.message(),
            <<_header::binary-size(10), payload::binary>> = frame(message),
            more <- binary(min_length: 1)
          ) do
      assert Protocol.decode(kind, payload <> more) == {:error, {:malformed, kind}}
    end
  end

  property "any bytes give a message or an error" do
    check all(bytes <- one_of([binary(), PushGenerators.damaged_frame()]), max_runs: 1000) do
      case read(bytes) do
        {:ok, message, rest} ->
          # Written again it is as long and means the same. A manifest may come in another order.
          assert byte_size(frame(message)) + byte_size(rest) == byte_size(bytes)
          assert read(frame(message)) == {:ok, message, ""}

        {:error, _reason} ->
          :ok
      end
    end
  end

  # Found by the property above: the second entry used to win without a word.
  test "a manifest that names a module twice is an error" do
    entry = <<8::16, "Elixir.A", 0, 0::256>>
    assert {:ok, _manifest} = Protocol.decode(:manifest, <<1::32, entry::binary>>)

    assert Protocol.decode(:manifest, <<2::32, entry::binary, entry::binary>>) ==
             {:error, {:malformed, :manifest}}
  end

  property "reading a message makes no atom of a name in it" do
    check all(name <- string(:alphanumeric, min_length: 20), hash <- binary(length: 32)) do
      push = %{
        base: <<0::256>>,
        modules: [%{name: name <> "1", sha256: hash, beam: ""}],
        delete: [name <> "2"]
      }

      for message <- [{:push, push}, {:manifest, %{modules: %{(name <> "3") => hash}, built: []}}] do
        assert read(frame(message)) == {:ok, message, ""}
      end

      for nth <- 1..3, do: refute(atom?(name <> "#{nth}"))
    end
  end

  defp atom?(name) do
    is_atom(String.to_existing_atom(name))
  rescue
    ArgumentError -> false
  end

  test "the header alone turns away a kind that isn't wanted and a size over the limit" do
    push = header(:push, 0xFFFFFFFF)

    assert Protocol.decode_header(push, [:pair_proof]) == {:error, {:unexpected, :push}}
    assert {:error, {:too_large, 0xFFFFFFFF, _max}} = Protocol.decode_header(push, [:push])

    # All that a machine nobody has paired with can make the other side hold.
    assert Protocol.decode_header(header(:pair_proof, 98), [:pair_proof]) ==
             {:ok, :pair_proof, 98}

    assert Protocol.decode_header(header(:pair_proof, 99), [:pair_proof]) ==
             {:error, {:too_large, 99, 98}}

    assert Protocol.decode_header(header(:manifest_request, 1), [:manifest_request]) ==
             {:error, {:too_large, 1, 0}}
  end

  test "another protocol version is told apart from something else entirely" do
    assert Protocol.decode_header(<<"HOBP", 9, 200, 0::32>>, []) ==
             {:error, {:protocol_version, 9, 3}}

    assert Protocol.decode_header("GET / HTTP", []) == {:error, :not_hob}
  end

  test "a push over the limit isn't written" do
    beam = :binary.copy(<<0>>, 64 * 1024 * 1024)

    push = %{
      base: <<0::256>>,
      modules: [%{name: "Elixir.A", sha256: <<0::256>>, beam: beam}],
      delete: []
    }

    assert {:error, {:too_large, size, 67_108_864}} = Protocol.encode({:push, push})
    assert size > 67_108_864
  end

  test "a list that says it is longer than any app is refused before it is read" do
    assert Protocol.decode(:push, <<0::256, 10_001::32, 0::800>>) == {:error, {:malformed, :push}}
  end

  # The name would otherwise keep the push it came in in memory for as long as the host runs. OTP
  # itself copies up to 64 bytes.
  test "a name that was read doesn't hold on to the message" do
    beam = :binary.copy(<<0>>, 100_000)
    name = "Elixir." <> String.duplicate("a", 80)

    push = %{
      base: <<0::256>>,
      modules: [%{name: name, sha256: <<0::256>>, beam: beam}],
      delete: []
    }

    {:ok, {:push, %{modules: [%{name: name}]}}, ""} = read(frame({:push, push}))
    assert :binary.referenced_byte_size(name) < 100
  end

  test "a label can't be empty, long, or hold what a terminal would obey" do
    assert Protocol.label?("Kevin's Büro-PC")
    refute Protocol.label?("")
    refute Protocol.label?(String.duplicate("a", 65))
    refute Protocol.label?("\e[2Jlaptop")
    refute Protocol.label?("two\nlines")
    refute Protocol.label?(<<255>>)
    refute Protocol.label?(nil)

    payload = <<0::256, 3::16, "a\eb">>
    assert Protocol.decode(:pair_proof, payload) == {:error, {:malformed, :pair_proof}}
  end

  test "a text that is too long is cut between characters, so that a reason always arrives" do
    text = "x" <> String.duplicate("ü", 400)
    assert {:ok, {:failure, cut}, ""} = read(frame({:failure, text}))
    assert byte_size(cut) == 511
    assert String.starts_with?(text, cut)
  end
end
