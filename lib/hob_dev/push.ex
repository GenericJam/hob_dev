defmodule HobDev.Push do
  @moduledoc """
  Client side for pairing with and pushing modules to a `HobDev.Host` over
  pinned mutual TLS 1.3.
  """

  alias HobDev.Push.{Diff, Identity, Manifest, Protocol, Version}

  @default_timeout 15_000
  @frame_overhead 1024

  @type target :: %{
          host: String.t(),
          port: :inet.port_number(),
          fingerprint: String.t()
        }

  @type conn :: %{
          socket: :ssl.sslsocket(),
          max_frame_size: pos_integer(),
          host_version: Version.t(),
          warnings: [Version.mismatch()],
          timeout: pos_integer()
        }

  @type push_summary :: %{
          loaded: [String.t()],
          skipped: [String.t()],
          deleted: [String.t()],
          not_reloaded: [{String.t(), String.t()}],
          failed: [{String.t(), String.t()}]
        }

  @doc """
  Pairs `client_identity` with the host named in `pairing_code`.

  Returns `{:ok, target}` carrying the host address, port and pinned certificate
  fingerprint for later calls to `connect/3`.
  """
  @spec pair(String.t(), Identity.t(), keyword()) :: {:ok, target()} | {:error, term()}
  def pair(pairing_code, %Identity{} = client_identity, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    label = Keyword.get(opts, :label, "hob_dev")
    max_frame_size = Keyword.get(opts, :max_frame_size, Protocol.default_max_frame_size())

    with {:ok, parsed} <- Identity.decode_pairing_code(pairing_code),
         {:ok, sock} <-
           tls_connect(parsed.host, parsed.port, parsed.fingerprint, client_identity, timeout) do
      try do
        proof = Identity.pairing_proof(parsed.secret, parsed.fingerprint, client_identity.fingerprint)

        with :ok <-
               Protocol.send_message(sock, {:pair_request, %{proof: proof, label: label}},
                 max_frame_size: max_frame_size
               ),
             {:ok, reply} <-
               Protocol.recv_message(sock, max_frame_size: max_frame_size, timeout: timeout) do
          case reply do
            {:pair_response, %{ok: true}} ->
              {:ok, %{host: parsed.host, port: parsed.port, fingerprint: parsed.fingerprint}}

            {:pair_response, %{ok: false, message: message}} ->
              {:error, {:pairing_refused, message}}

            {:error, %{code: code, message: message}} ->
              {:error, {code, message}}

            other ->
              {:error, {:unexpected_reply, other}}
          end
        end
      after
        :ssl.close(sock)
      end
    end
  end

  @doc """
  Connects to a paired `target` over strict mutual TLS 1.3 and runs the `:hello`
  version check.

  Returns `{:error, {:version_mismatch, explanation, mismatches}}` if any
  version mismatch is fatal.
  """
  @spec connect(target(), Identity.t(), keyword()) :: {:ok, conn()} | {:error, term()}
  def connect(%{host: host, port: port, fingerprint: fp}, %Identity{} = client_identity, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    max_frame_size = Keyword.get(opts, :max_frame_size, Protocol.default_max_frame_size())

    version =
      Keyword.get_lazy(opts, :version, fn ->
        Version.current(native_lib: Keyword.get(opts, :native_lib))
      end)

    with {:ok, sock} <- tls_connect(host, port, fp, client_identity, timeout) do
      case handshake_hello(sock, version, max_frame_size, timeout) do
        {:ok, host_version, warnings} ->
          {:ok,
           %{
             socket: sock,
             max_frame_size: max_frame_size,
             host_version: host_version,
             warnings: warnings,
             timeout: timeout
           }}

        {:error, _reason} = error ->
          :ssl.close(sock)
          error
      end
    end
  end

  @doc "Closes an open connection."
  @spec close(conn()) :: :ok
  def close(%{socket: sock}), do: :ssl.close(sock)

  @doc "Reads the host's current managed manifest."
  @spec remote_manifest(conn()) :: {:ok, Manifest.t()} | {:error, term()}
  def remote_manifest(conn) do
    case rpc(conn, {:manifest_request, %{}}) do
      {:ok, {:manifest_response, %{manifest: manifest}}} -> {:ok, manifest}
      {:ok, {:error, %{code: code, message: msg}}} -> {:error, {code, msg}}
      {:ok, other} -> {:error, {:unexpected_reply, other}}
      {:error, _reason} = error -> error
    end
  end

  @doc "Reads the host's status, including loaded MD5 digests for managed modules."
  @spec status(conn()) :: {:ok, map()} | {:error, term()}
  def status(conn) do
    case rpc(conn, {:status_request, %{}}) do
      {:ok, {:status_response, status}} -> {:ok, status}
      {:ok, {:error, %{code: code, message: msg}}} -> {:error, {code, msg}}
      {:ok, other} -> {:error, {:unexpected_reply, other}}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Diffs `new_manifest` against the host's manifest, deletes removed modules, and
  pushes changed modules in size-bounded batches.

  `beam_paths` maps module name strings to local `.beam` file paths (as
  returned by `Manifest.from_dirs/1` and `Manifest.from_build/3`).
  """
  @spec push(conn(), Manifest.t(), %{String.t() => Path.t()}) ::
          {:ok, push_summary()} | {:error, term()}
  def push(conn, %Manifest{} = new_manifest, beam_paths) when is_map(beam_paths) do
    with {:ok, remote} <- remote_manifest(conn),
         diff = Diff.compute(remote, new_manifest),
         {:ok, payloads} <- read_payloads(diff.send, new_manifest, beam_paths),
         {:ok, batches} <- batch_payloads(payloads, conn.max_frame_size),
         {:ok, delete_summary} <- maybe_delete(conn, diff.delete),
         {:ok, push_summary} <- push_batches(conn, batches) do
      {:ok, merge_summaries(delete_summary, push_summary)}
    end
  end

  @doc "Connects, pushes `{app, ebin_dir}` manifests, and always closes the socket."
  @spec push_dirs(target(), Identity.t(), [{String.t(), Path.t()}], keyword()) ::
          {:ok, push_summary()} | {:error, term()}
  def push_dirs(target, %Identity{} = client_identity, app_dirs, opts \\ []) do
    with {:ok, manifest, paths} <- Manifest.from_dirs(app_dirs),
         {:ok, conn} <- connect(target, client_identity, opts) do
      try do
        push(conn, manifest, paths)
      after
        close(conn)
      end
    end
  end

  defp handshake_hello(sock, version, max_frame_size, timeout) do
    with :ok <-
           Protocol.send_message(sock, {:hello, version}, max_frame_size: max_frame_size),
         {:ok, reply} <-
           Protocol.recv_message(sock, max_frame_size: max_frame_size, timeout: timeout) do
      case reply do
        {:hello_reply, %{status: :ok, version: host_version, mismatches: warnings}} ->
          {:ok, host_version, warnings}

        {:hello_reply, %{status: :warning, version: host_version, mismatches: warnings}} ->
          {:ok, host_version, warnings}

        {:hello_reply, %{status: :error, mismatches: mismatches}} ->
          {:error, {:version_mismatch, Version.format_mismatches(mismatches), mismatches}}

        {:error, %{code: code, message: message}} ->
          {:error, {code, message}}

        other ->
          {:error, {:unexpected_reply, other}}
      end
    end
  end

  defp tls_connect(host, port, expected_fp, client_identity, timeout) do
    opts = [
      :binary,
      active: false,
      packet: :raw,
      versions: [:"tlsv1.3"],
      cert: client_identity.cert_der,
      key: client_identity.key,
      cacerts: [],
      verify: :verify_peer,
      verify_fun: Identity.pin_verify_fun(expected_fp),
      server_name_indication: :disable
    ]

    :ssl.connect(String.to_charlist(host), port, opts, timeout)
  end

  defp rpc(conn, msg) do
    with :ok <- Protocol.send_message(conn.socket, msg, max_frame_size: conn.max_frame_size) do
      Protocol.recv_message(conn.socket, max_frame_size: conn.max_frame_size, timeout: conn.timeout)
    end
  end

  defp read_payloads(names, %Manifest{modules: modules}, beam_paths) do
    Enum.reduce_while(names, {:ok, []}, fn name, {:ok, acc} ->
      with {:ok, path} <- fetch_path(beam_paths, name),
           {:ok, beam} <- File.read(path),
           entry = Map.fetch!(modules, name) do
        payload = %{
          name: name,
          app: entry.app,
          hash: entry.hash,
          raw_hash: entry.raw_hash,
          md5: entry.md5,
          loads_nif: entry.loads_nif,
          beam: beam
        }

        {:cont, {:ok, [payload | acc]}}
      else
        {:error, reason} -> {:halt, {:error, {name, reason}}}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
      {:error, _reason} = error -> error
    end
  end

  defp fetch_path(beam_paths, name) do
    case Map.fetch(beam_paths, name) do
      {:ok, path} -> {:ok, path}
      :error -> {:error, :missing_beam_path}
    end
  end

  defp batch_payloads(payloads, max_frame_size) do
    Enum.reduce_while(payloads, {:ok, [], [], 4}, fn payload, {:ok, batches, current, size} ->
      item_size = estimate_payload_size(payload)

      cond do
        item_size + 4 > max_frame_size ->
          {:halt, {:error, {:module_too_large, payload.name, item_size, max_frame_size}}}

        current != [] and size + item_size > max_frame_size ->
          {:cont, {:ok, [Enum.reverse(current) | batches], [payload], 4 + item_size}}

        true ->
          {:cont, {:ok, batches, [payload | current], size + item_size}}
      end
    end)
    |> case do
      {:ok, batches, [], _size} -> {:ok, Enum.reverse(batches)}
      {:ok, batches, current, _size} -> {:ok, Enum.reverse([Enum.reverse(current) | batches])}
      {:error, _reason} = error -> error
    end
  end

  defp estimate_payload_size(%{name: name, app: app, beam: beam}) do
    byte_size(name) + byte_size(app) + byte_size(beam) + @frame_overhead
  end

  defp empty_summary, do: %{loaded: [], skipped: [], deleted: [], not_reloaded: [], failed: []}

  defp maybe_delete(_conn, []), do: {:ok, empty_summary()}

  defp maybe_delete(conn, names) do
    case rpc(conn, {:delete_modules, %{names: names}}) do
      {:ok, {:apply_response, summary}} -> {:ok, summary}
      {:ok, {:error, %{code: code, message: msg}}} -> {:error, {code, msg}}
      {:ok, other} -> {:error, {:unexpected_reply, other}}
      {:error, _reason} = error -> error
    end
  end

  defp push_batches(_conn, []), do: {:ok, empty_summary()}

  defp push_batches(conn, batches) do
    Enum.reduce_while(batches, {:ok, empty_summary()}, fn batch, {:ok, acc} ->
      case rpc(conn, {:push_modules, %{modules: batch}}) do
        {:ok, {:apply_response, summary}} -> {:cont, {:ok, merge_summaries(acc, summary)}}
        {:ok, {:error, %{code: code, message: msg}}} -> {:halt, {:error, {code, msg}}}
        {:ok, other} -> {:halt, {:error, {:unexpected_reply, other}}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp merge_summaries(left, right) do
    %{
      loaded: left.loaded ++ right.loaded,
      skipped: left.skipped ++ right.skipped,
      deleted: left.deleted ++ right.deleted,
      not_reloaded: left.not_reloaded ++ right.not_reloaded,
      failed: left.failed ++ right.failed
    }
  end
end
