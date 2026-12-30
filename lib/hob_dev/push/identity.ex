defmodule HobDev.Push.Identity do
  @moduledoc """
  Ed25519 identity, self-signed X.509 v3 certificate generation, fingerprint
  pinning and pairing URI codec for mutual TLS 1.3 between `HobDev.Push` and
  `HobDev.Host`.

  Certificates are generated directly with `:crypto` and `:public_key`, with no
  external `openssl` binary required on Windows, macOS or Linux.
  """

  require Record

  Record.defrecordp(
    :tbs_cert,
    :OTPTBSCertificate,
    Record.extract(:OTPTBSCertificate, from_lib: "public_key/include/public_key.hrl")
  )

  Record.defrecordp(
    :spki,
    :OTPSubjectPublicKeyInfo,
    Record.extract(:OTPSubjectPublicKeyInfo, from_lib: "public_key/include/public_key.hrl")
  )

  Record.defrecordp(
    :validity,
    :Validity,
    Record.extract(:Validity, from_lib: "public_key/include/public_key.hrl")
  )

  Record.defrecordp(
    :sig_alg,
    :SignatureAlgorithm,
    Record.extract(:SignatureAlgorithm, from_lib: "public_key/include/public_key.hrl")
  )

  Record.defrecordp(
    :pub_alg,
    :PublicKeyAlgorithm,
    Record.extract(:PublicKeyAlgorithm, from_lib: "public_key/include/public_key.hrl")
  )

  Record.defrecordp(
    :attr_tv,
    :AttributeTypeAndValue,
    Record.extract(:AttributeTypeAndValue, from_lib: "public_key/include/public_key.hrl")
  )

  Record.defrecordp(
    :ext,
    :Extension,
    Record.extract(:Extension, from_lib: "public_key/include/public_key.hrl")
  )

  Record.defrecordp(
    :ec_point,
    :ECPoint,
    Record.extract(:ECPoint, from_lib: "public_key/include/public_key.hrl")
  )

  Record.defrecordp(
    :ec_priv,
    :ECPrivateKey,
    Record.extract(:ECPrivateKey, from_lib: "public_key/include/public_key.hrl")
  )

  Record.defrecordp(
    :basic_constraints,
    :BasicConstraints,
    Record.extract(:BasicConstraints, from_lib: "public_key/include/public_key.hrl")
  )

  @oid_ed25519 {1, 3, 101, 112}
  @oid_cn {2, 5, 4, 3}
  @oid_basic_constraints {2, 5, 29, 19}
  @oid_key_usage {2, 5, 29, 15}
  @pair_domain "hob-pair-v1\0"
  @pair_scheme "hob-pair://"
  @default_validity_days 3650
  @max_pairing_code_bytes 512

  @type t :: %__MODULE__{
          cert_der: binary(),
          key: {:ECPrivateKey, binary()},
          fingerprint: String.t()
        }

  @enforce_keys [:cert_der, :key, :fingerprint]
  defstruct [:cert_der, :key, :fingerprint]

  @doc "Generates a new Ed25519 identity with a self-signed X.509 v3 certificate."
  @spec generate(String.t(), keyword()) :: t()
  def generate(common_name \\ "hob_dev", opts \\ []) when is_binary(common_name) do
    validity_days = Keyword.get(opts, :validity_days, @default_validity_days)
    {pub, priv} = :crypto.generate_key(:eddsa, :ed25519)

    priv_record =
      ec_priv(
        version: 1,
        privateKey: priv,
        parameters: {:namedCurve, @oid_ed25519},
        publicKey: pub
      )

    name = {:rdnSequence, [[attr_tv(type: @oid_cn, value: {:utf8String, common_name})]]}
    {not_before, not_after} = validity_window(validity_days)
    <<serial::unsigned-120>> = :crypto.strong_rand_bytes(15)
    alg = sig_alg(algorithm: @oid_ed25519, parameters: :asn1_NOVALUE)

    tbs =
      tbs_cert(
        version: :v3,
        serialNumber: max(serial, 1),
        signature: alg,
        issuer: name,
        validity: validity(notBefore: not_before, notAfter: not_after),
        subject: name,
        subjectPublicKeyInfo:
          spki(
            algorithm: pub_alg(algorithm: @oid_ed25519, parameters: :asn1_NOVALUE),
            subjectPublicKey: ec_point(point: pub)
          ),
        extensions: [
          ext(
            extnID: @oid_basic_constraints,
            critical: true,
            extnValue: basic_constraints(cA: false)
          ),
          ext(extnID: @oid_key_usage, critical: true, extnValue: [:digitalSignature])
        ]
      )

    cert_der = :public_key.pkix_sign(tbs, priv_record)
    key = {:ECPrivateKey, :public_key.der_encode(:ECPrivateKey, priv_record)}

    %__MODULE__{
      cert_der: cert_der,
      key: key,
      fingerprint: fingerprint_hex(cert_der)
    }
  end

  @doc "SHA-256 fingerprint (raw 32 bytes) of a DER-encoded certificate."
  @spec fingerprint_bytes(binary()) :: binary()
  def fingerprint_bytes(cert_der) when is_binary(cert_der),
    do: :crypto.hash(:sha256, cert_der)

  @doc "SHA-256 fingerprint (64-char lowercase hex) of a DER-encoded certificate."
  @spec fingerprint_hex(binary()) :: String.t()
  def fingerprint_hex(cert_der) when is_binary(cert_der),
    do: cert_der |> fingerprint_bytes() |> Base.encode16(case: :lower)

  @doc "Saves `cert.der` and `key.der` under `dir` with owner-only permissions."
  @spec save!(t(), Path.t()) :: :ok
  def save!(%__MODULE__{cert_der: cert_der, key: {:ECPrivateKey, key_der}}, dir) do
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    write_private!(Path.join(dir, "cert.der"), cert_der)
    write_private!(Path.join(dir, "key.der"), key_der)
    :ok
  end

  @doc "Loads an identity previously saved with `save!/2`."
  @spec load(Path.t()) :: {:ok, t()} | {:error, term()}
  def load(dir) do
    with {:ok, cert_der} <- File.read(Path.join(dir, "cert.der")),
         {:ok, key_der} <- File.read(Path.join(dir, "key.der")) do
      {:ok,
       %__MODULE__{
         cert_der: cert_der,
         key: {:ECPrivateKey, key_der},
         fingerprint: fingerprint_hex(cert_der)
       }}
    end
  end

  @doc """
  `:ssl` `verify_fun` that accepts a peer certificate only when `allow_fun`
  returns `true` for its lowercase hex SHA-256 fingerprint and the cert itself
  is only flagged as self-signed or unknown-CA (never expired or bad-signature).
  """
  @spec verify_fun((String.t() -> boolean())) :: {function(), :ok}
  def verify_fun(allow_fun) when is_function(allow_fun, 1) do
    callback = fn
      _cert, {:extension, _ext}, state ->
        {:unknown, state}

      cert, event, state
      when event in [
             :valid,
             :valid_peer,
             {:bad_cert, :selfsigned_peer},
             {:bad_cert, :unknown_ca}
           ] ->
        der = cert_to_der(cert)
        fp = fingerprint_hex(der)

        if allow_fun.(fp),
          do: {:valid, state},
          else: {:fail, {:bad_cert, :pin_mismatch}}

      _cert, {:bad_cert, reason}, _state ->
        {:fail, {:bad_cert, reason}}
    end

    {callback, :ok}
  end

  @doc "`:ssl` `verify_fun` pinning a single expected lowercase hex SHA-256 fingerprint."
  @spec pin_verify_fun(String.t()) :: {function(), :ok}
  def pin_verify_fun(expected_fp_hex) when is_binary(expected_fp_hex) do
    expected_bytes = String.downcase(expected_fp_hex)

    verify_fun(fn fp ->
      byte_size(fp) == byte_size(expected_bytes) and :crypto.hash_equals(fp, expected_bytes)
    end)
  end

  @doc """
  Computes the HMAC-SHA256 pairing proof binding `secret` to both certificates.
  """
  @spec pairing_proof(binary(), String.t(), String.t()) :: binary()
  def pairing_proof(secret, host_fp_hex, client_fp_hex)
      when is_binary(secret) and is_binary(host_fp_hex) and is_binary(client_fp_hex) do
    host_bytes = Base.decode16!(String.downcase(host_fp_hex), case: :lower)
    client_bytes = Base.decode16!(String.downcase(client_fp_hex), case: :lower)
    :crypto.mac(:hmac, :sha256, secret, [@pair_domain, host_bytes, client_bytes])
  end

  @doc "Encodes a pairing URI containing host, port, host fingerprint and one-time secret."
  @spec encode_pairing_code(String.t(), :inet.port_number(), String.t(), binary()) :: String.t()
  def encode_pairing_code(host, port, host_fp_hex, secret)
      when is_binary(host) and is_integer(port) and port in 1..65_535 and is_binary(host_fp_hex) and
             is_binary(secret) do
    formatted_host = if String.contains?(host, ":"), do: "[#{host}]", else: host
    secret_hex = Base.encode16(secret, case: :lower)
    "#{@pair_scheme}#{formatted_host}:#{port}/#{String.downcase(host_fp_hex)}/#{secret_hex}"
  end

  @doc """
  Parses and validates a pairing URI produced by `encode_pairing_code/4`.
  Never raises on arbitrary binaries.
  """
  @spec decode_pairing_code(binary()) ::
          {:ok,
           %{
             host: String.t(),
             port: :inet.port_number(),
             fingerprint: String.t(),
             secret: binary()
           }}
          | {:error, atom()}
  def decode_pairing_code(uri) when is_binary(uri) and byte_size(uri) <= @max_pairing_code_bytes do
    with true <- String.valid?(uri),
         true <- String.starts_with?(uri, @pair_scheme),
         rest <- binary_part(uri, byte_size(@pair_scheme), byte_size(uri) - byte_size(@pair_scheme)),
         [authority, fp_hex, secret_hex] <- String.split(rest, "/"),
         {:ok, host, port} <- parse_authority(authority),
         {:ok, fp_norm} <- decode_hex(fp_hex, 32, :invalid_fingerprint),
         {:ok, secret} <- decode_hex(secret_hex, 16, :invalid_secret) do
      {:ok, %{host: host, port: port, fingerprint: fp_norm, secret: secret}}
    else
      {:error, _reason} = error -> error
      _invalid -> {:error, :invalid_pairing_code}
    end
  end

  def decode_pairing_code(uri) when is_binary(uri), do: {:error, :pairing_code_too_long}
  def decode_pairing_code(_other), do: {:error, :invalid_pairing_code}

  defp parse_authority("[" <> rest) do
    with [host, port_str] when host != "" <- String.split(rest, "]:", parts: 2),
         {:ok, port} <- parse_port(port_str) do
      {:ok, host, port}
    else
      _ -> {:error, :invalid_authority}
    end
  end

  defp parse_authority(authority) do
    with [host, port_str] when host != "" <- String.split(authority, ":", parts: 2),
         false <- String.contains?(host, [" ", "/", "\\"]),
         {:ok, port} <- parse_port(port_str) do
      {:ok, host, port}
    else
      _ -> {:error, :invalid_authority}
    end
  end

  defp parse_port(str) do
    case Integer.parse(str) do
      {port, ""} when port in 1..65_535 -> {:ok, port}
      _ -> {:error, :invalid_port}
    end
  end

  defp decode_hex(hex, expected_bytes, error_tag) do
    expected_len = expected_bytes * 2

    if byte_size(hex) == expected_len do
      case Base.decode16(String.downcase(hex), case: :lower) do
        {:ok, raw} ->
          if error_tag == :invalid_fingerprint,
            do: {:ok, String.downcase(hex)},
            else: {:ok, raw}

        :error ->
          {:error, error_tag}
      end
    else
      {:error, error_tag}
    end
  end

  defp cert_to_der(cert) when is_binary(cert), do: cert
  defp cert_to_der(cert), do: :public_key.pkix_encode(:OTPCertificate, cert, :otp)

  defp validity_window(days) do
    now_secs = :calendar.datetime_to_gregorian_seconds(:calendar.universal_time())
    start_dt = :calendar.gregorian_seconds_to_datetime(now_secs - 60)
    end_dt = :calendar.gregorian_seconds_to_datetime(now_secs + days * 86_400)
    {format_general_time(start_dt), format_general_time(end_dt)}
  end

  defp format_general_time({{y, m, d}, {h, min, s}}) do
    formatted =
      :io_lib.format(~c"~4..0B~2..0B~2..0B~2..0B~2..0B~2..0BZ", [y, m, d, h, min, s])
      |> IO.iodata_to_binary()

    {:generalTime, formatted}
  end

  defp write_private!(path, data) do
    tmp = "#{path}.#{System.unique_integer([:positive])}.tmp"

    try do
      File.write!(tmp, data, [:exclusive])
      File.chmod!(tmp, 0o600)
      File.rename!(tmp, path)
    after
      File.rm(tmp)
    end
  end
end
