defmodule HobDev.Push.Version do
  @moduledoc """
  Runtime version information exchanged before pushing or loading modules.

  Comparing versions in `hello` fails loudly before any bytecode travels:

  - Protocol version must match exactly.
  - OTP major release must match exactly (bytecode compiled for one major
    release can fail or misbehave on another).
  - Elixir `major.minor` mismatch is an error (compiler-emitted internals move
    across minor versions); patch or pre-release skew within the same
    `major.minor` is a warning.
  - When either side reports a `native_lib`, its `version`, `variant`,
    `sources_digest` and the VM's `nif_version` must match, because native code
    cannot be hot-pushed.
  - System `arch` is expected to differ across Linux, macOS and Windows and is
    never treated as a mismatch.
  """

  @protocol_version 1

  @type native_lib :: %{
          version: String.t(),
          variant: String.t(),
          sources_digest: String.t()
        }

  @type t :: %__MODULE__{
          protocol: non_neg_integer(),
          otp_release: String.t(),
          elixir: String.t(),
          nif_version: String.t(),
          arch: String.t(),
          native_lib: native_lib() | nil
        }

  @type severity :: :warning | :error

  @type mismatch :: %{
          field: String.t(),
          expected: String.t(),
          actual: String.t(),
          severity: severity(),
          message: String.t()
        }

  @type check_result :: %{
          status: :ok | :warning | :error,
          mismatches: [mismatch()]
        }

  @enforce_keys [:protocol, :otp_release, :elixir, :nif_version, :arch]
  defstruct [:protocol, :otp_release, :elixir, :nif_version, :arch, native_lib: nil]

  @doc "The wire protocol version this build speaks."
  @spec protocol_version() :: pos_integer()
  def protocol_version, do: @protocol_version

  @doc """
  Reads the running BEAM's version info.

  Options: `:native_lib` (a `t:native_lib/0` map or `nil`), `:protocol`
  (defaults to `protocol_version/0`).
  """
  @spec current(keyword()) :: t()
  def current(opts \\ []) do
    %__MODULE__{
      protocol: Keyword.get(opts, :protocol, @protocol_version),
      otp_release: :erlang.system_info(:otp_release) |> List.to_string(),
      elixir: System.version(),
      nif_version: :erlang.system_info(:nif_version) |> List.to_string(),
      arch: :erlang.system_info(:system_architecture) |> List.to_string(),
      native_lib: Keyword.get(opts, :native_lib)
    }
  end

  @doc """
  Compares `host` (expected) against `client` (actual).
  """
  @spec check(t(), t()) :: check_result()
  def check(%__MODULE__{} = host, %__MODULE__{} = client) do
    mismatches =
      []
      |> check_exact("protocol", to_string(host.protocol), to_string(client.protocol), :error, fn ->
        "wire protocol mismatch: host speaks v#{host.protocol}, client speaks v#{client.protocol}; update hob_dev on the older side"
      end)
      |> check_exact("otp_release", host.otp_release, client.otp_release, :error, fn ->
        "OTP release mismatch: host runs OTP #{host.otp_release}, client compiled on OTP #{client.otp_release}; install matching OTP major versions on both machines"
      end)
      |> check_elixir(host.elixir, client.elixir)
      |> check_native(host, client)
      |> Enum.reverse()

    status =
      cond do
        Enum.any?(mismatches, &(&1.severity == :error)) -> :error
        mismatches != [] -> :warning
        true -> :ok
      end

    %{status: status, mismatches: mismatches}
  end

  @doc "Formats mismatches as one plain multi-line explanation."
  @spec format_mismatches([mismatch()]) :: String.t()
  def format_mismatches(mismatches) do
    Enum.map_join(mismatches, "\n", fn m ->
      "[#{m.severity}] #{m.field}: #{m.message}"
    end)
  end

  defp check_exact(acc, _field, expected, expected, _severity, _msg), do: acc

  defp check_exact(acc, field, expected, actual, severity, msg) do
    [
      %{
        field: field,
        expected: expected,
        actual: actual,
        severity: severity,
        message: msg.()
      }
      | acc
    ]
  end

  defp check_elixir(acc, expected, expected), do: acc

  defp check_elixir(acc, expected, actual) do
    case {parse_elixir(expected), parse_elixir(actual)} do
      {{:ok, {maj, min, _patch, _pre}}, {:ok, {maj, min, _other_patch, _other_pre}}} ->
        [
          %{
            field: "elixir",
            expected: expected,
            actual: actual,
            severity: :warning,
            message:
              "Elixir patch/pre-release skew: host runs #{expected}, client runs #{actual}; " <>
                "same major.minor is usually compatible, though pre-release internals can differ"
          }
          | acc
        ]

      {{:ok, _}, {:ok, _}} ->
        [
          %{
            field: "elixir",
            expected: expected,
            actual: actual,
            severity: :error,
            message:
              "Elixir minor version mismatch: host runs #{expected}, client runs #{actual}; " <>
                "compiled code may call stdlib internals missing on the target"
          }
          | acc
        ]

      _unparseable ->
        [
          %{
            field: "elixir",
            expected: expected,
            actual: actual,
            severity: :error,
            message: "unparseable Elixir version (host: #{expected}, client: #{actual})"
          }
          | acc
        ]
    end
  end

  defp check_native(acc, %__MODULE__{native_lib: nil}, %__MODULE__{native_lib: nil}), do: acc

  defp check_native(acc, %__MODULE__{native_lib: host_lib} = host, %__MODULE__{
         native_lib: client_lib
       } = client) do
    acc =
      check_exact(acc, "nif_version", host.nif_version, client.nif_version, :error, fn ->
        "NIF ABI mismatch: host uses NIF #{host.nif_version}, client uses NIF #{client.nif_version}; " <>
          "rebuild the native library on the target with matching OTP"
      end)

    case {host_lib, client_lib} do
      {nil, lib} ->
        [
          %{
            field: "native_lib",
            expected: "none",
            actual: format_native_lib(lib),
            severity: :error,
            message:
              "native library missing on host: client expects #{format_native_lib(lib)}; " <>
                "build the native library on the target"
          }
          | acc
        ]

      {lib, nil} ->
        [
          %{
            field: "native_lib",
            expected: format_native_lib(lib),
            actual: "none",
            severity: :error,
            message:
              "native library mismatch: host has #{format_native_lib(lib)}, client sent none"
          }
          | acc
        ]

      {expected, actual} ->
        acc
        |> check_exact("native_lib.version", expected.version, actual.version, :error, fn ->
          "native library version mismatch: host has #{expected.version}, client expects #{actual.version}; " <>
            "rebuild the native library on the target"
        end)
        |> check_exact("native_lib.variant", expected.variant, actual.variant, :error, fn ->
          "native library variant mismatch: host has #{expected.variant}, client expects #{actual.variant}; " <>
            "rebuild the matching variant on the target"
        end)
        |> check_exact(
          "native_lib.sources_digest",
          expected.sources_digest,
          actual.sources_digest,
          :error,
          fn ->
            "native sources differ: host built #{expected.sources_digest}, client built #{actual.sources_digest}; " <>
              "pushing BEAMs cannot update Rust code — rebuild the native library on the target"
          end
        )
    end
  end

  defp format_native_lib(%{version: v, variant: var, sources_digest: digest}),
    do: "#{v} (#{var}, #{digest})"

  defp parse_elixir(vsn) when is_binary(vsn) do
    {core, pre} =
      case String.split(vsn, "-", parts: 2) do
        [c] -> {c, nil}
        [c, p] -> {c, p}
      end

    case String.split(core, ".") do
      [maj_s, min_s] ->
        parse_parts(maj_s, min_s, "0", pre)

      [maj_s, min_s, patch_s] ->
        parse_parts(maj_s, min_s, patch_s, pre)

      _other ->
        :error
    end
  end

  defp parse_parts(maj_s, min_s, patch_s, pre) do
    with {maj, ""} when maj >= 0 <- Integer.parse(maj_s),
         {min, ""} when min >= 0 <- Integer.parse(min_s),
         {patch, ""} when patch >= 0 <- Integer.parse(patch_s) do
      {:ok, {maj, min, patch, pre}}
    else
      _invalid -> :error
    end
  end
end
