defmodule HobDev.Push.Protocol do
  @moduledoc """
  Length-prefixed binary wire protocol for `HobDev.Push` and `HobDev.Host`.

  Frame layout:

      <<"HOBP", version::8, kind::8, length::32-big, payload::binary-size(length)>>

  Every decode path validates magic, version, frame length, element counts,
  string lengths, UTF-8 validity, booleans and trailing bytes. No
  `:erlang.binary_to_term/1` is used and no atoms are created from wire input.
  """

  alias HobDev.Push.{Manifest, Version}

  @magic "HOBP"
  @proto_version 1
  @header_size 10
  @default_max_frame_size 16 * 1024 * 1024
  @max_entries 10_000
  @max_name_bytes 512
  @max_string_bytes 4_096
  @max_beam_bytes 15 * 1024 * 1024
  @default_timeout 15_000

  @kind_to_code %{
    pair_request: 0x01,
    pair_response: 0x02,
    hello: 0x03,
    hello_reply: 0x04,
    manifest_request: 0x05,
    manifest_response: 0x06,
    push_modules: 0x07,
    delete_modules: 0x08,
    apply_response: 0x09,
    error: 0x0A,
    status_request: 0x0B,
    status_response: 0x0C
  }

  @code_to_kind Map.new(@kind_to_code, fn {k, v} -> {v, k} end)

  @type message :: {atom(), map()}

  @doc "Default maximum payload size in bytes for one frame."
  @spec default_max_frame_size() :: pos_integer()
  def default_max_frame_size, do: @default_max_frame_size

  @doc "Header size in bytes."
  @spec header_size() :: pos_integer()
  def header_size, do: @header_size

  @doc "Protocol byte placed in every frame header."
  @spec protocol_version() :: pos_integer()
  def protocol_version, do: @proto_version

  @doc "All known message kind atoms."
  @spec message_kinds() :: [atom()]
  def message_kinds, do: Map.keys(@kind_to_code) |> Enum.sort()

  @doc "Encodes a `{kind, payload_map}` message into a complete wire frame."
  @spec encode_frame(message(), keyword()) :: {:ok, binary()} | {:error, term()}
  def encode_frame({kind, payload}, opts \\ []) when is_atom(kind) and is_map(payload) do
    max_frame = Keyword.get(opts, :max_frame_size, @default_max_frame_size)

    with {:ok, code} <- fetch_code(kind),
         {:ok, body_iodata} <- encode_message(kind, payload) do
      body = IO.iodata_to_binary(body_iodata)
      len = byte_size(body)

      if len <= max_frame do
        {:ok, <<@magic, @proto_version::unsigned-8, code::unsigned-8, len::unsigned-big-32, body::binary>>}
      else
        {:error, {:frame_too_large, len, max_frame}}
      end
    end
  end

  @doc """
  Decodes the first frame from `data`.

  Returns `{:ok, message, rest}`, `{:incomplete, bytes_needed}`, or
  `{:error, reason}`. Never raises on arbitrary binaries.
  """
  @spec decode_frame(binary(), keyword()) ::
          {:ok, message(), binary()} | {:incomplete, pos_integer()} | {:error, term()}
  def decode_frame(data, opts \\ [])

  def decode_frame(data, _opts) when is_binary(data) and byte_size(data) < @header_size do
    {:incomplete, @header_size - byte_size(data)}
  end

  def decode_frame(<<@magic, version::unsigned-8, code::unsigned-8, len::unsigned-big-32, rest::binary>>, opts) do
    max_frame = Keyword.get(opts, :max_frame_size, @default_max_frame_size)

    with :ok <- check_version(version),
         :ok <- check_length(len, max_frame),
         {:ok, kind} <- fetch_kind(code) do
      if byte_size(rest) < len do
        {:incomplete, len - byte_size(rest)}
      else
        <<payload::binary-size(len), trailing::binary>> = rest

        case decode_message(kind, payload) do
          {:ok, msg} -> {:ok, {kind, msg}, trailing}
          {:error, _reason} = error -> error
        end
      end
    end
  end

  def decode_frame(data, _opts) when is_binary(data), do: {:error, :invalid_magic}
  def decode_frame(_other, _opts), do: {:error, :invalid_frame}

  @doc "Decodes a frame header alone, checking magic, version, kind and size limit."
  @spec decode_header(binary(), keyword()) ::
          {:ok, atom(), non_neg_integer()} | {:error, term()}
  def decode_header(<<@magic, version::unsigned-8, code::unsigned-8, len::unsigned-big-32>>, opts) do
    max_frame = Keyword.get(opts, :max_frame_size, @default_max_frame_size)

    with :ok <- check_version(version),
         :ok <- check_length(len, max_frame),
         {:ok, kind} <- fetch_kind(code) do
      {:ok, kind, len}
    end
  end

  def decode_header(header, _opts) when is_binary(header) and byte_size(header) == @header_size,
    do: {:error, :invalid_magic}

  def decode_header(header, _opts) when is_binary(header), do: {:error, :truncated}
  def decode_header(_other, _opts), do: {:error, :invalid_header}

  @doc """
  Decodes a message payload for `kind`. Never raises on arbitrary binaries.
  """
  @spec decode_message(atom(), binary()) :: {:ok, map()} | {:error, term()}
  def decode_message(kind, payload) when is_atom(kind) and is_binary(payload) do
    case decode_payload(kind, payload) do
      {:ok, map, <<>>} -> {:ok, map}
      {:ok, _map, _trailing} -> {:error, :trailing_bytes}
      {:error, _reason} = error -> error
    end
  end

  def decode_message(_kind, _payload), do: {:error, :invalid_message}

  @doc "Encodes and sends one message over `socket` (default transport `:ssl`)."
  @spec send_message(term(), message(), keyword()) :: :ok | {:error, term()}
  def send_message(socket, message, opts \\ []) do
    transport = Keyword.get(opts, :transport, :ssl)

    with {:ok, frame} <- encode_frame(message, opts) do
      transport.send(socket, frame)
    end
  end

  @doc """
  Receives, header-checks and decodes one message from `socket`.

  Reads the 10-byte header first and rejects oversized frames before reading
  payload bytes. Returns `{:error, :closed}` on clean EOF before a frame starts,
  and `{:error, :truncated}` if the peer closes mid-header or mid-payload.
  """
  @spec recv_message(term(), keyword()) :: {:ok, message()} | {:error, term()}
  def recv_message(socket, opts \\ []) do
    transport = Keyword.get(opts, :transport, :ssl)
    timeout = Keyword.get(opts, :timeout, @default_timeout)

    with {:ok, first} <- transport.recv(socket, 1, timeout),
         {:ok, rest_hdr} <- recv_required(transport, socket, @header_size - 1, timeout),
         {:ok, kind, len} <- decode_header(first <> rest_hdr, opts),
         {:ok, payload} <- recv_required(transport, socket, len, timeout),
         {:ok, msg} <- decode_message(kind, payload) do
      {:ok, {kind, msg}}
    end
  end

  # In raw passive mode recv(sock, 0) reads any available bytes instead of zero.
  defp recv_required(_transport, _socket, 0, _timeout), do: {:ok, <<>>}

  defp recv_required(transport, socket, size, timeout) do
    case transport.recv(socket, size, timeout) do
      {:ok, bin} when byte_size(bin) == size -> {:ok, bin}
      {:ok, _short} -> {:error, :truncated}
      {:error, :closed} -> {:error, :truncated}
      {:error, _reason} = error -> error
    end
  end

  defp fetch_code(kind) do
    case Map.fetch(@kind_to_code, kind) do
      {:ok, code} -> {:ok, code}
      :error -> {:error, {:unknown_kind, kind}}
    end
  end

  defp fetch_kind(code) do
    case Map.fetch(@code_to_kind, code) do
      {:ok, kind} -> {:ok, kind}
      :error -> {:error, {:unknown_kind, code}}
    end
  end

  defp check_version(@proto_version), do: :ok
  defp check_version(other), do: {:error, {:unsupported_protocol, other}}

  defp check_length(len, max_frame) when len <= max_frame, do: :ok
  defp check_length(len, max_frame), do: {:error, {:frame_too_large, len, max_frame}}

  # Encoders

  defp encode_message(:pair_request, %{proof: proof, label: label})
       when is_binary(proof) and byte_size(proof) == 32 do
    with {:ok, label_enc} <- encode_str(label, @max_name_bytes) do
      {:ok, [proof, label_enc]}
    end
  end

  defp encode_message(:pair_response, %{ok: ok, message: message}) when is_boolean(ok) do
    with {:ok, msg_enc} <- encode_str(message, @max_string_bytes) do
      {:ok, [bool_byte(ok), msg_enc]}
    end
  end

  defp encode_message(:hello, %Version{} = version), do: encode_version(version)

  defp encode_message(:hello_reply, %{status: status, version: %Version{} = version, mismatches: list})
       when is_list(list) do
    with {:ok, status_byte} <- encode_status(status),
         {:ok, vsn_enc} <- encode_version(version),
         {:ok, mm_enc} <- encode_list(list, &encode_mismatch/1) do
      {:ok, [status_byte, vsn_enc, mm_enc]}
    end
  end

  defp encode_message(:manifest_request, %{}), do: {:ok, <<>>}

  defp encode_message(:manifest_response, %{manifest: %Manifest{modules: modules}}) do
    entries = Enum.sort_by(modules, fn {name, _entry} -> name end)
    encode_list(entries, &encode_manifest_entry/1)
  end

  defp encode_message(:push_modules, %{modules: modules}) when is_list(modules) do
    encode_list(modules, &encode_module_payload/1)
  end

  defp encode_message(:delete_modules, %{names: names}) when is_list(names) do
    encode_list(names, &encode_str(&1, @max_name_bytes))
  end

  defp encode_message(:apply_response, %{
         loaded: loaded,
         skipped: skipped,
         deleted: deleted,
         not_reloaded: not_reloaded,
         failed: failed
       }) do
    with {:ok, l} <- encode_list(loaded, &encode_str(&1, @max_name_bytes)),
         {:ok, s} <- encode_list(skipped, &encode_str(&1, @max_name_bytes)),
         {:ok, d} <- encode_list(deleted, &encode_str(&1, @max_name_bytes)),
         {:ok, nr} <- encode_list(not_reloaded, &encode_name_reason/1),
         {:ok, f} <- encode_list(failed, &encode_name_reason/1) do
      {:ok, [l, s, d, nr, f]}
    end
  end

  defp encode_message(:error, %{code: code, message: message}) do
    with {:ok, code_enc} <- encode_str(code, @max_name_bytes),
         {:ok, msg_enc} <- encode_str(message, @max_string_bytes) do
      {:ok, [code_enc, msg_enc]}
    end
  end

  defp encode_message(:status_request, %{}), do: {:ok, <<>>}

  defp encode_message(:status_response, %{
         version: %Version{} = version,
         trusted_peers: count,
         modules: modules
       })
       when is_integer(count) and count >= 0 and is_list(modules) do
    with {:ok, vsn_enc} <- encode_version(version),
         {:ok, mods_enc} <- encode_list(modules, &encode_status_module/1) do
      {:ok, [vsn_enc, <<count::unsigned-big-32>>, mods_enc]}
    end
  end

  defp encode_message(kind, _payload), do: {:error, {:invalid_payload, kind}}

  defp encode_version(%Version{} = v) when is_integer(v.protocol) and v.protocol >= 0 do
    with {:ok, otp} <- encode_str(v.otp_release, @max_name_bytes),
         {:ok, ex} <- encode_str(v.elixir, @max_name_bytes),
         {:ok, nif} <- encode_str(v.nif_version, @max_name_bytes),
         {:ok, arch} <- encode_str(v.arch, @max_name_bytes),
         {:ok, native} <- encode_native_lib(v.native_lib) do
      {:ok, [<<v.protocol::unsigned-big-32>>, otp, ex, nif, arch, native]}
    end
  end

  defp encode_version(_other), do: {:error, :invalid_version}

  defp encode_native_lib(nil), do: {:ok, <<0>>}

  defp encode_native_lib(%{version: vsn, variant: variant, sources_digest: digest}) do
    with {:ok, v} <- encode_str(vsn, @max_name_bytes),
         {:ok, var} <- encode_str(variant, @max_name_bytes),
         {:ok, dig} <- encode_str(digest, @max_name_bytes) do
      {:ok, [<<1>>, v, var, dig]}
    end
  end

  defp encode_native_lib(_other), do: {:error, :invalid_native_lib}

  defp encode_mismatch(%{
         field: field,
         expected: expected,
         actual: actual,
         severity: severity,
         message: message
       }) do
    with {:ok, sev} <- encode_severity(severity),
         {:ok, f} <- encode_str(field, @max_name_bytes),
         {:ok, e} <- encode_str(expected, @max_string_bytes),
         {:ok, a} <- encode_str(actual, @max_string_bytes),
         {:ok, m} <- encode_str(message, @max_string_bytes) do
      {:ok, [sev, f, e, a, m]}
    end
  end

  defp encode_mismatch(_other), do: {:error, :invalid_mismatch}

  defp encode_manifest_entry({name, %{hash: h, raw_hash: rh, md5: md5, size: size, app: app, loads_nif: nif}})
       when is_integer(size) and size >= 0 and size <= 0xFFFFFFFF and is_boolean(nif) do
    with {:ok, name_enc} <- encode_str(name, @max_name_bytes),
         {:ok, app_enc} <- encode_str(app, @max_name_bytes),
         {:ok, h_bin} <- decode_fixed_hex(h, 32),
         {:ok, rh_bin} <- decode_fixed_hex(rh, 32),
         {:ok, md5_bin} <- decode_fixed_hex(md5, 16) do
      {:ok, [name_enc, h_bin, rh_bin, md5_bin, <<size::unsigned-big-32>>, app_enc, bool_byte(nif)]}
    end
  end

  defp encode_manifest_entry(_other), do: {:error, :invalid_manifest_entry}

  defp encode_module_payload(%{
         name: name,
         app: app,
         hash: h,
         raw_hash: rh,
         md5: md5,
         loads_nif: nif,
         beam: beam
       })
       when is_boolean(nif) and is_binary(beam) and byte_size(beam) <= @max_beam_bytes do
    with {:ok, name_enc} <- encode_str(name, @max_name_bytes),
         {:ok, app_enc} <- encode_str(app, @max_name_bytes),
         {:ok, h_bin} <- decode_fixed_hex(h, 32),
         {:ok, rh_bin} <- decode_fixed_hex(rh, 32),
         {:ok, md5_bin} <- decode_fixed_hex(md5, 16) do
      {:ok, [name_enc, app_enc, h_bin, rh_bin, md5_bin, bool_byte(nif), <<byte_size(beam)::unsigned-big-32>>, beam]}
    end
  end

  defp encode_module_payload(_other), do: {:error, :invalid_module_payload}

  defp encode_name_reason({name, reason}) do
    with {:ok, n} <- encode_str(name, @max_name_bytes),
         {:ok, r} <- encode_str(reason, @max_string_bytes) do
      {:ok, [n, r]}
    end
  end

  defp encode_name_reason(_other), do: {:error, :invalid_name_reason}

  defp encode_status_module({name, nil}) do
    with {:ok, n} <- encode_str(name, @max_name_bytes) do
      {:ok, [n, <<0>>]}
    end
  end

  defp encode_status_module({name, md5_hex}) when is_binary(md5_hex) do
    with {:ok, n} <- encode_str(name, @max_name_bytes),
         {:ok, md5_bin} <- decode_fixed_hex(md5_hex, 16) do
      {:ok, [n, <<1>>, md5_bin]}
    end
  end

  defp encode_status_module(_other), do: {:error, :invalid_status_module}

  defp encode_status(:ok), do: {:ok, <<0>>}
  defp encode_status(:warning), do: {:ok, <<1>>}
  defp encode_status(:error), do: {:ok, <<2>>}
  defp encode_status(_other), do: {:error, :invalid_status}

  defp encode_severity(:warning), do: {:ok, <<0>>}
  defp encode_severity(:error), do: {:ok, <<1>>}
  defp encode_severity(_other), do: {:error, :invalid_severity}

  defp encode_str(str, max) when is_binary(str) and byte_size(str) <= max do
    if String.valid?(str),
      do: {:ok, <<byte_size(str)::unsigned-big-16, str::binary>>},
      else: {:error, :invalid_utf8}
  end

  defp encode_str(str, max) when is_binary(str), do: {:error, {:string_too_long, byte_size(str), max}}
  defp encode_str(_other, _max), do: {:error, :invalid_string}

  defp encode_list(items, encoder) when length(items) <= @max_entries do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
      case encoder.(item) do
        {:ok, encoded} -> {:cont, {:ok, [encoded | acc]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, [<<length(items)::unsigned-big-32>> | Enum.reverse(reversed)]}
      {:error, _reason} = error -> error
    end
  end

  defp encode_list(items, _encoder), do: {:error, {:too_many_entries, length(items), @max_entries}}

  defp decode_fixed_hex(hex, expected_bytes) when is_binary(hex) do
    if byte_size(hex) == expected_bytes * 2 do
      case Base.decode16(hex, case: :lower) do
        {:ok, bin} -> {:ok, bin}
        :error -> {:error, :invalid_hex}
      end
    else
      {:error, :invalid_hex}
    end
  end

  defp decode_fixed_hex(_other, _expected_bytes), do: {:error, :invalid_hex}

  defp bool_byte(true), do: <<1>>
  defp bool_byte(false), do: <<0>>

  # Decoders

  defp decode_payload(:pair_request, <<proof::binary-size(32), rest::binary>>) do
    with {:ok, label, rest} <- decode_str(rest, @max_name_bytes) do
      {:ok, %{proof: proof, label: label}, rest}
    end
  end

  defp decode_payload(:pair_response, <<flag::unsigned-8, rest::binary>>) do
    with {:ok, ok} <- decode_bool(flag),
         {:ok, message, rest} <- decode_str(rest, @max_string_bytes) do
      {:ok, %{ok: ok, message: message}, rest}
    end
  end

  defp decode_payload(:hello, bin), do: decode_version(bin)

  defp decode_payload(:hello_reply, <<status_byte::unsigned-8, rest::binary>>) do
    with {:ok, status} <- decode_status(status_byte),
         {:ok, version, rest} <- decode_version(rest),
         {:ok, mismatches, rest} <- decode_list(rest, &decode_mismatch/1) do
      {:ok, %{status: status, version: version, mismatches: mismatches}, rest}
    end
  end

  defp decode_payload(:manifest_request, rest), do: {:ok, %{}, rest}

  defp decode_payload(:manifest_response, bin) do
    with {:ok, entries, rest} <- decode_list(bin, &decode_manifest_entry/1) do
      {:ok, %{manifest: Manifest.new(Map.new(entries))}, rest}
    end
  end

  defp decode_payload(:push_modules, bin) do
    with {:ok, modules, rest} <- decode_list(bin, &decode_module_payload/1) do
      {:ok, %{modules: modules}, rest}
    end
  end

  defp decode_payload(:delete_modules, bin) do
    with {:ok, names, rest} <- decode_list(bin, &decode_str(&1, @max_name_bytes)) do
      {:ok, %{names: names}, rest}
    end
  end

  defp decode_payload(:apply_response, bin) do
    with {:ok, loaded, rest} <- decode_list(bin, &decode_str(&1, @max_name_bytes)),
         {:ok, skipped, rest} <- decode_list(rest, &decode_str(&1, @max_name_bytes)),
         {:ok, deleted, rest} <- decode_list(rest, &decode_str(&1, @max_name_bytes)),
         {:ok, not_reloaded, rest} <- decode_list(rest, &decode_name_reason/1),
         {:ok, failed, rest} <- decode_list(rest, &decode_name_reason/1) do
      {:ok,
       %{
         loaded: loaded,
         skipped: skipped,
         deleted: deleted,
         not_reloaded: not_reloaded,
         failed: failed
       }, rest}
    end
  end

  defp decode_payload(:error, bin) do
    with {:ok, code, rest} <- decode_str(bin, @max_name_bytes),
         {:ok, message, rest} <- decode_str(rest, @max_string_bytes) do
      {:ok, %{code: code, message: message}, rest}
    end
  end

  defp decode_payload(:status_request, rest), do: {:ok, %{}, rest}

  defp decode_payload(:status_response, bin) do
    with {:ok, version, <<count::unsigned-big-32, rest::binary>>} <- decode_version(bin),
         {:ok, modules, rest} <- decode_list(rest, &decode_status_module/1) do
      {:ok, %{version: version, trusted_peers: count, modules: modules}, rest}
    else
      {:ok, _version, _short} -> {:error, :truncated}
      {:error, _reason} = error -> error
    end
  end

  defp decode_payload(_kind, _bin), do: {:error, :truncated}

  defp decode_version(<<protocol::unsigned-big-32, rest::binary>>) do
    with {:ok, otp, rest} <- decode_str(rest, @max_name_bytes),
         {:ok, ex, rest} <- decode_str(rest, @max_name_bytes),
         {:ok, nif, rest} <- decode_str(rest, @max_name_bytes),
         {:ok, arch, rest} <- decode_str(rest, @max_name_bytes),
         {:ok, native, rest} <- decode_native_lib(rest) do
      {:ok,
       %Version{
         protocol: protocol,
         otp_release: otp,
         elixir: ex,
         nif_version: nif,
         arch: arch,
         native_lib: native
       }, rest}
    end
  end

  defp decode_version(_short), do: {:error, :truncated}

  defp decode_native_lib(<<0, rest::binary>>), do: {:ok, nil, rest}

  defp decode_native_lib(<<1, rest::binary>>) do
    with {:ok, vsn, rest} <- decode_str(rest, @max_name_bytes),
         {:ok, variant, rest} <- decode_str(rest, @max_name_bytes),
         {:ok, digest, rest} <- decode_str(rest, @max_name_bytes) do
      {:ok, %{version: vsn, variant: variant, sources_digest: digest}, rest}
    end
  end

  defp decode_native_lib(<<_other, _rest::binary>>), do: {:error, :invalid_native_lib}
  defp decode_native_lib(<<>>), do: {:error, :truncated}

  defp decode_mismatch(<<sev_byte::unsigned-8, rest::binary>>) do
    with {:ok, severity} <- decode_severity(sev_byte),
         {:ok, field, rest} <- decode_str(rest, @max_name_bytes),
         {:ok, expected, rest} <- decode_str(rest, @max_string_bytes),
         {:ok, actual, rest} <- decode_str(rest, @max_string_bytes),
         {:ok, message, rest} <- decode_str(rest, @max_string_bytes) do
      {:ok,
       %{field: field, expected: expected, actual: actual, severity: severity, message: message},
       rest}
    end
  end

  defp decode_mismatch(<<>>), do: {:error, :truncated}

  defp decode_manifest_entry(bin) do
    with {:ok, name,
          <<h::binary-size(32), rh::binary-size(32), md5::binary-size(16), size::unsigned-big-32,
            rest::binary>>} <- decode_str(bin, @max_name_bytes),
         {:ok, app, <<nif_byte::unsigned-8, rest::binary>>} <- decode_str(rest, @max_name_bytes),
         {:ok, loads_nif} <- decode_bool(nif_byte) do
      entry = %{
        hash: Base.encode16(h, case: :lower),
        raw_hash: Base.encode16(rh, case: :lower),
        md5: Base.encode16(md5, case: :lower),
        size: size,
        app: app,
        loads_nif: loads_nif
      }

      {:ok, {name, entry}, rest}
    else
      {:error, _reason} = error -> error
      _short -> {:error, :truncated}
    end
  end

  defp decode_module_payload(bin) do
    with {:ok, name, rest} <- decode_str(bin, @max_name_bytes),
         {:ok, app,
          <<h::binary-size(32), rh::binary-size(32), md5::binary-size(16), nif_byte::unsigned-8,
            beam_len::unsigned-big-32, rest::binary>>} <- decode_str(rest, @max_name_bytes),
         {:ok, loads_nif} <- decode_bool(nif_byte),
         :ok <- check_beam_len(beam_len),
         {:ok, beam, rest} <- take_bytes(rest, beam_len) do
      {:ok,
       %{
         name: name,
         app: app,
         hash: Base.encode16(h, case: :lower),
         raw_hash: Base.encode16(rh, case: :lower),
         md5: Base.encode16(md5, case: :lower),
         loads_nif: loads_nif,
         beam: beam
       }, rest}
    else
      {:error, _reason} = error -> error
      _short -> {:error, :truncated}
    end
  end

  defp decode_name_reason(bin) do
    with {:ok, name, rest} <- decode_str(bin, @max_name_bytes),
         {:ok, reason, rest} <- decode_str(rest, @max_string_bytes) do
      {:ok, {name, reason}, rest}
    end
  end

  defp decode_status_module(bin) do
    with {:ok, name, rest} <- decode_str(bin, @max_name_bytes) do
      case rest do
        <<0, rest2::binary>> -> {:ok, {name, nil}, rest2}
        <<1, md5::binary-size(16), rest2::binary>> -> {:ok, {name, Base.encode16(md5, case: :lower)}, rest2}
        <<flag, _rest2::binary>> when flag not in [0, 1] -> {:error, :invalid_boolean}
        _short -> {:error, :truncated}
      end
    end
  end

  defp decode_str(<<len::unsigned-big-16, rest::binary>>, max) when len <= max do
    with {:ok, bytes, rest2} <- take_bytes(rest, len) do
      if String.valid?(bytes), do: {:ok, bytes, rest2}, else: {:error, :invalid_utf8}
    end
  end

  defp decode_str(<<len::unsigned-big-16, _rest::binary>>, max),
    do: {:error, {:string_too_long, len, max}}

  defp decode_str(_short, _max), do: {:error, :truncated}

  defp decode_list(<<count::unsigned-big-32, rest::binary>>, decoder) when count <= @max_entries do
    decode_items(count, rest, decoder, [])
  end

  defp decode_list(<<count::unsigned-big-32, _rest::binary>>, _decoder),
    do: {:error, {:too_many_entries, count, @max_entries}}

  defp decode_list(_short, _decoder), do: {:error, :truncated}

  defp decode_items(0, rest, _decoder, acc), do: {:ok, Enum.reverse(acc), rest}

  defp decode_items(count, rest, decoder, acc) do
    case decoder.(rest) do
      {:ok, item, rest2} -> decode_items(count - 1, rest2, decoder, [item | acc])
      {:error, _reason} = error -> error
    end
  end

  defp take_bytes(bin, len) when byte_size(bin) >= len do
    <<bytes::binary-size(len), rest::binary>> = bin
    {:ok, bytes, rest}
  end

  defp take_bytes(_bin, _len), do: {:error, :truncated}

  defp check_beam_len(len) when len <= @max_beam_bytes, do: :ok
  defp check_beam_len(len), do: {:error, {:beam_too_large, len, @max_beam_bytes}}

  defp decode_bool(0), do: {:ok, false}
  defp decode_bool(1), do: {:ok, true}
  defp decode_bool(_other), do: {:error, :invalid_boolean}

  defp decode_status(0), do: {:ok, :ok}
  defp decode_status(1), do: {:ok, :warning}
  defp decode_status(2), do: {:ok, :error}
  defp decode_status(_other), do: {:error, :invalid_status}

  defp decode_severity(0), do: {:ok, :warning}
  defp decode_severity(1), do: {:ok, :error}
  defp decode_severity(_other), do: {:error, :invalid_severity}
end
