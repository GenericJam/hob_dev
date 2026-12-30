defmodule HobDev.Push.IdentityTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias HobDev.Push.Identity
  alias HobDev.TestSupport.Files

  setup do
    %{path: Path.join(Files.temp_dir(), "identity.json")}
  end

  test "is made once and read from then on", %{path: path} do
    assert {:ok, made} = Identity.load_or_create(path)
    assert Identity.load_or_create(path) == {:ok, made}
    assert Files.mode(path) == 0o600
  end

  test "programs that start at the same time end up with one key", %{path: path} do
    fingerprints =
      1..8
      |> Task.async_stream(fn _nth -> Identity.load_or_create(path) end, max_concurrency: 8)
      |> Enum.map(fn {:ok, {:ok, identity}} -> identity.fingerprint end)

    assert [_one] = Enum.uniq(fingerprints)
  end

  test "the certificate is valid at any date a wrong clock may show" do
    {:OTPCertificate, tbs, _algorithm, _signature} =
      :public_key.pkix_decode_cert(Identity.generate().certificate, :otp)

    assert {:Validity, {:utcTime, ~c"700101000000Z"}, {:generalTime, ~c"99991231235959Z"}} =
             elem(tbs, 5)
  end

  test "the key doesn't show when an identity is printed" do
    identity = Identity.generate()
    refute inspect(identity, limit: :infinity) =~ inspect(identity.key, limit: :infinity)
    refute inspect(identity) =~ "key:"
  end

  # The file is an owner's own and nothing sends it, but it decides who this machine is.
  property "a file with any byte changed is refused and left alone", %{path: path} do
    {:ok, _identity} = Identity.load_or_create(path)
    good = File.read!(path)

    check all(
            at <- integer(0..(byte_size(good) - 1)),
            byte <- integer(0..255),
            <<start::binary-size(^at), old, rest::binary>> = good,
            byte != old
          ) do
      damaged = <<start::binary, byte, rest::binary>>
      File.write!(path, damaged)

      assert Identity.load_or_create(path) == {:error, {:damaged, path}}
      assert File.read!(path) == damaged
    end
  end

  # Found by the property above, when the file was in Base64: the last character before the padding
  # has spare bits, and a change there was taken for the same key.
  test "a file with only the last digit of the key changed is refused", %{path: path} do
    {:ok, _identity} = Identity.load_or_create(path)
    %{"key" => key} = file = JSON.decode!(File.read!(path))
    {start, last} = String.split_at(key, -1)
    other = if last == "0", do: "1", else: "0"

    File.write!(path, JSON.encode!(%{file | "key" => start <> other}))
    assert Identity.load_or_create(path) == {:error, {:damaged, path}}
  end

  property "a file of any bytes is refused", %{path: path} do
    check all(bytes <- binary()) do
      File.write!(path, bytes)
      assert Identity.load_or_create(path) == {:error, {:damaged, path}}
    end
  end

  test "a file that can't be read is an error", %{path: path} do
    File.mkdir!(path)
    assert Identity.load_or_create(path) == {:error, {:eisdir, path}}
  end
end
