defmodule HobDev.Push.IdentityTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias HobDev.Push.Identity
  alias HobDev.TestSupport.{BeamFixture, PushGenerators}

  setup do
    dir = BeamFixture.temp_dir!("hob-identity")
    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir}
  end

  test "save! and load roundtrip with owner-only permissions", %{dir: dir} do
    id_dir = Path.join(dir, "id")
    id = Identity.generate("test-host")
    assert :ok = Identity.save!(id, id_dir)
    assert {:ok, loaded} = Identity.load(id_dir)
    assert loaded == id
    assert Bitwise.band(File.stat!(id_dir).mode, 0o777) == 0o700
    assert Bitwise.band(File.stat!(Path.join(id_dir, "key.der")).mode, 0o777) == 0o600
  end

  test "pairing_proof changes when secret or either fingerprint changes" do
    host_fp = String.duplicate("11", 32)
    client_fp = String.duplicate("22", 32)
    other_fp = String.duplicate("33", 32)
    secret = :crypto.strong_rand_bytes(16)
    other_secret = :crypto.strong_rand_bytes(16)

    proof = Identity.pairing_proof(secret, host_fp, client_fp)
    refute proof == Identity.pairing_proof(other_secret, host_fp, client_fp)
    refute proof == Identity.pairing_proof(secret, other_fp, client_fp)
    refute proof == Identity.pairing_proof(secret, host_fp, other_fp)
  end

  test "decode_pairing_code handles IPv6 and rejects oversized input" do
    fp = String.duplicate("ab", 32)
    secret = :crypto.strong_rand_bytes(16)
    uri = Identity.encode_pairing_code("::1", 4040, fp, secret)

    assert {:ok, %{host: "::1", port: 4040, fingerprint: ^fp, secret: ^secret}} =
             Identity.decode_pairing_code(uri)

    assert {:error, :pairing_code_too_long} =
             Identity.decode_pairing_code(String.duplicate("x", 600))
  end

  property "pairing URIs roundtrip for valid hosts, ports, fingerprints and secrets" do
    host_gen =
      StreamData.one_of([
        StreamData.constant("127.0.0.1"),
        StreamData.constant("::1"),
        StreamData.string([?a..?z, ?0..?9, ?., ?-], min_length: 1, max_length: 24)
      ])

    check all host <- host_gen,
              port <- StreamData.integer(1..65_535),
              fp <- PushGenerators.hex_string(32),
              secret <- StreamData.binary(length: 16) do
      uri = Identity.encode_pairing_code(host, port, fp, secret)

      assert {:ok, %{host: ^host, port: ^port, fingerprint: ^fp, secret: ^secret}} =
               Identity.decode_pairing_code(uri)
    end
  end

  property "any arbitrary binary passed to decode_pairing_code returns ok or error without crashing" do
    check all bytes <- StreamData.binary(max_length: 600) do
      result = Identity.decode_pairing_code(bytes)
      assert match?({:ok, _}, result) or match?({:error, _}, result)
    end
  end
end
