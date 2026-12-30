defmodule HobDev.Push.Identity do
  @moduledoc """
  The key a machine proves itself with, and the check of the other machine's key.

  Each side has one Ed25519 key in a certificate it signed itself. Nobody vouches for these
  certificates: a machine is known by the SHA-256 of its certificate, its fingerprint, and TLS
  proves that it holds the key. So the certificate names nobody, and it never expires: a date would
  only lock out a machine whose clock is wrong.

  `:crypto` and `:public_key` make the certificate, so no `openssl` program is needed.
  """

  require Record

  alias HobDev.Push.PrivateFile

  for {name, record} <- [
        tbs_certificate: :OTPTBSCertificate,
        public_key_info: :OTPSubjectPublicKeyInfo,
        validity: :Validity,
        signature_algorithm: :SignatureAlgorithm,
        public_key_algorithm: :PublicKeyAlgorithm,
        attribute: :AttributeTypeAndValue,
        extension: :Extension,
        ec_point: :ECPoint,
        ec_private_key: :ECPrivateKey,
        basic_constraints: :BasicConstraints
      ] do
    Record.defrecordp(
      name,
      record,
      Record.extract(record, from_lib: "public_key/include/public_key.hrl")
    )
  end

  @ed25519 {1, 3, 101, 112}
  @common_name {2, 5, 4, 3}
  @basic_constraints {2, 5, 29, 19}
  @key_usage {2, 5, 29, 15}

  @enforce_keys [:certificate, :key, :fingerprint]
  defstruct [:certificate, :key, :fingerprint]

  @typedoc """
  `certificate` is DER and `fingerprint` lowercase hex. `key` is a function that returns the key's DER:
  a crash prints the state it happened in, and no log format prints what is inside a function.
  """
  @type t :: %__MODULE__{certificate: binary(), key: (-> binary()), fingerprint: String.t()}

  @doc "Makes a new key and its certificate."
  @spec generate() :: t()
  def generate do
    {public, private} = :crypto.generate_key(:eddsa, :ed25519)

    key =
      ec_private_key(
        version: 1,
        privateKey: private,
        parameters: {:namedCurve, @ed25519},
        publicKey: public
      )

    name = {:rdnSequence, [[attribute(type: @common_name, value: {:utf8String, "hob_dev"})]]}

    certificate =
      :public_key.pkix_sign(
        tbs_certificate(
          version: :v3,
          serialNumber: 1,
          signature: signature_algorithm(algorithm: @ed25519, parameters: :asn1_NOVALUE),
          issuer: name,
          # The second is X.509's date for "never" (RFC 5280, 4.1.2.5).
          validity:
            validity(
              notBefore: {:utcTime, ~c"700101000000Z"},
              notAfter: {:generalTime, ~c"99991231235959Z"}
            ),
          subject: name,
          subjectPublicKeyInfo:
            public_key_info(
              algorithm: public_key_algorithm(algorithm: @ed25519, parameters: :asn1_NOVALUE),
              subjectPublicKey: ec_point(point: public)
            ),
          extensions: [
            extension(
              extnID: @basic_constraints,
              critical: true,
              extnValue: basic_constraints(cA: false)
            ),
            extension(extnID: @key_usage, critical: true, extnValue: [:digitalSignature])
          ]
        ),
        key
      )

    new(certificate, :public_key.der_encode(:ECPrivateKey, key))
  end

  @doc """
  Reads the identity in `path`, making one if there is no file.

  A damaged file is an error and stays as it is. A new key in its place would make this machine a
  stranger to every machine it is paired with, without anyone being told why. A file that others can read
  or write is an error too: the key in it may not be this machine's alone.
  """
  @spec load_or_create(Path.t()) ::
          {:ok, t()} | {:error, {:damaged | :open_to_others | File.posix(), Path.t()}}
  def load_or_create(path) do
    case load(path) do
      {:error, {:enoent, ^path}} -> create(path)
      result -> result
    end
  end

  defp load(path) do
    with :ok <- PrivateFile.check_private(path) do
      case File.read(path) do
        {:ok, text} -> decode(text, path)
        {:error, reason} -> {:error, {reason, path}}
      end
    end
  end

  # Two programs may start at once for the first time. The one that comes second takes the first's. It
  # looks once only: a link that leads nowhere is there and can't be read, however often one looks.
  defp create(path) do
    identity = generate()

    case PrivateFile.create(path, encode(identity)) do
      :ok -> {:ok, identity}
      {:error, :eexist} -> load(path)
      {:error, reason} -> {:error, {reason, path}}
    end
  end

  defp encode(%__MODULE__{certificate: certificate, key: key}) do
    key = key.()

    JSON.encode!(%{
      certificate: hex(certificate),
      key: hex(key),
      sha256: checksum(certificate, key)
    })
  end

  defp decode(text, path) do
    with {:ok, %{"certificate" => certificate, "key" => key, "sha256" => sha256}}
         when is_binary(certificate) and is_binary(key) <- JSON.decode(text),
         {:ok, certificate} <- Base.decode16(certificate, case: :lower),
         {:ok, key} <- Base.decode16(key, case: :lower),
         ^sha256 <- checksum(certificate, key) do
      {:ok, new(certificate, key)}
    else
      _damaged -> {:error, {:damaged, path}}
    end
  end

  defp checksum(certificate, key), do: hex(:crypto.hash(:sha256, [certificate, key]))

  # Not Base64, whose last character may have bits that mean nothing: a file could then be changed and
  # still be taken for whole.
  defp hex(bytes), do: Base.encode16(bytes, case: :lower)

  defp new(certificate, key),
    do: %__MODULE__{
      certificate: certificate,
      key: fn -> key end,
      fingerprint: fingerprint(certificate)
    }

  @doc "The SHA-256 of a certificate (DER), in lowercase hex."
  @spec fingerprint(binary()) :: String.t()
  def fingerprint(certificate), do: hex(:crypto.hash(:sha256, certificate))

  @doc """
  The TLS options both sides use: TLS 1.3, this machine's key, and the other side's certificate
  accepted only if `trusted?` says so of its fingerprint.

  Session tickets stay off. A resumed session sends no certificate, so nothing would be checked.
  """
  @spec tls_options(t(), (String.t() -> boolean())) :: keyword()
  def tls_options(%__MODULE__{} = identity, trusted?) do
    [
      versions: [:"tlsv1.3"],
      cert: identity.certificate,
      key: {:ECPrivateKey, identity.key.()},
      verify: :verify_peer,
      cacerts: [],
      verify_fun: {&verify(&1, &2, &3, &4, trusted?), nil},
      session_tickets: :disabled
    ]
  end

  # `:ssl` asks this about every certificate it can't trace to an authority. One that is alone and
  # signed itself is the only kind this protocol has; anything else is refused whatever it says.
  defp verify(_certificate, der, {:bad_cert, :selfsigned_peer}, state, trusted?) do
    if trusted?.(fingerprint(der)), do: {:valid, state}, else: {:fail, {:bad_cert, :unknown_ca}}
  end

  defp verify(_certificate, _der, _event, _state, _trusted?),
    do: {:fail, {:bad_cert, :unknown_ca}}
end
