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
  end

  @tag skip: match?({:win32, _name}, :os.type()) && "Windows has no modes"
  test "is made for the owner alone", %{path: path} do
    {:ok, _identity} = Identity.load_or_create(path)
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

  test "the key doesn't show when an identity is printed, by Elixir or by Erlang" do
    identity = Identity.generate()
    bytes = identity.key.() |> :binary.bin_to_list() |> Enum.join(",")

    for text <- [
          inspect(identity, limit: :infinity),
          :io_lib.format(~c"~tp ~w", [identity, identity])
        ] do
      text = text |> IO.chardata_to_string() |> String.replace(~r/\s/, "")
      # Proves that the rest is there, and in the form the key would be in.
      assert text =~ identity.certificate |> :binary.bin_to_list() |> Enum.join(",")
      refute text =~ bytes
    end
  end

  @tag skip: match?({:win32, _name}, :os.type()) && "Windows has no modes"
  test "a file that others can read or write is refused", %{path: path} do
    {:ok, _identity} = Identity.load_or_create(path)

    for mode <- [0o640, 0o604, 0o620, 0o602] do
      File.chmod!(path, mode)
      assert Identity.load_or_create(path) == {:error, {:open_to_others, path}}
    end
  end

  # It used to try for ever.
  @tag skip: Files.no_links()
  test "a link that leads nowhere is an error", %{path: path} do
    File.ln_s!(path <> ".missing", path)
    assert Identity.load_or_create(path) == {:error, {:enoent, path}}
    # Not read_link/1, which Windows refuses for such a link.
    assert File.lstat!(path).type == :symlink
  end

  # `:ssl` may ask about a certificate in more ways than a test can provoke.
  test "a certificate is accepted in one case only" do
    {verify, state} = Identity.tls_options(Identity.generate(), fn _any -> true end)[:verify_fun]
    verify = &verify.(:certificate, "der", &1, state)

    assert {:valid, _state} = verify.({:bad_cert, :selfsigned_peer})

    for event <- [
          :valid,
          :valid_peer,
          {:bad_cert, :unknown_ca},
          {:bad_cert, :cert_expired},
          {:bad_cert, :invalid_signature},
          {:bad_cert, :max_path_length_reached},
          {:extension, :any}
        ] do
      assert {:fail, _reason} = verify.(event)
    end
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
    File.touch!(path)
    File.chmod!(path, 0o600)

    check all(bytes <- binary()) do
      File.write!(path, bytes)
      assert Identity.load_or_create(path) == {:error, {:damaged, path}}
    end
  end

  test "a file that can't be read is an error", %{path: path} do
    File.mkdir!(path)
    File.chmod!(path, 0o700)
    assert Identity.load_or_create(path) == {:error, {:eisdir, path}}
  end
end
