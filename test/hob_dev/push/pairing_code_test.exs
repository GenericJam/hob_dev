defmodule HobDev.Push.PairingCodeTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias HobDev.Push.PairingCode
  alias HobDev.TestSupport.PushGenerators

  defp address do
    one_of([
      tuple({byte(), byte(), byte(), byte()}),
      map(list_of(integer(0..0xFFFF), length: 8), &List.to_tuple/1)
    ])
  end

  defp code do
    fixed_map(%{
      address: address(),
      port: integer(1..65_535),
      fingerprint: PushGenerators.fingerprint(),
      secret: binary(length: 16)
    })
  end

  property "decoding what was encoded gives the same code" do
    check all(code <- code()) do
      assert PairingCode.decode(PairingCode.encode(code)) == {:ok, code}
    end
  end

  property "a code with a character changed is another code or an error" do
    check all(
            code <- code(),
            text = PairingCode.encode(code),
            at <- integer(0..(byte_size(text) - 1)),
            byte <- integer(0..255)
          ) do
      <<start::binary-size(^at), old, rest::binary>> = text
      result = PairingCode.decode(<<start::binary, byte, rest::binary>>)

      if byte == old,
        do: assert(result == {:ok, code}),
        else: assert(result == {:error, :invalid_pairing_code} or result != {:ok, code})
    end
  end

  test "what isn't a whole code is refused" do
    fingerprint = String.duplicate("ab", 32)
    secret = String.duplicate("cd", 16)

    for text <- [
          "",
          "hob-pair://",
          "hob-pair://127.0.0.1:0/#{fingerprint}/#{secret}",
          "hob-pair://127.0.0.1:65536/#{fingerprint}/#{secret}",
          "hob-pair://127.1:4040/#{fingerprint}/#{secret}",
          "hob-pair://localhost:4040/#{fingerprint}/#{secret}",
          "hob-pair://127.0.0.1:4040/#{fingerprint}",
          "hob-pair://127.0.0.1:4040/#{fingerprint}/#{secret}ff",
          "hob-pair://127.0.0.1:4040/#{fingerprint}/#{secret}\n",
          <<"hob-pair://", 255, 254>>
        ] do
      assert PairingCode.decode(text) == {:error, :invalid_pairing_code}
    end
  end

  property "the proof is another one for another secret, target or client" do
    check all(
            [secret, other_secret] <- uniq_list_of(binary(length: 16), length: 2),
            [target, client, other] <- uniq_list_of(PushGenerators.fingerprint(), length: 3)
          ) do
      proof = PairingCode.proof(secret, target, client)

      assert byte_size(proof) == 32
      refute proof == PairingCode.proof(other_secret, target, client)
      refute proof == PairingCode.proof(secret, other, client)
      refute proof == PairingCode.proof(secret, target, other)
      refute proof == PairingCode.proof(secret, client, target)
    end
  end
end
