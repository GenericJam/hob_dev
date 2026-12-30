defmodule HobDev.Host do
  @moduledoc """
  Target-side host server accepting paired mutual TLS 1.3 connections to
  receive, verify and load BEAM modules.

  Listens on loopback (`{127, 0, 0, 1}`) by default. Security rules enforced by
  the host:

  - TLS 1.3 only, `verify: :verify_peer`, `fail_if_no_peer_cert: true`.
  - Unpinned clients are rejected during handshake unless pairing mode is open.
  - A connection accepted only because pairing mode is open may send only
    `:pair_request`; any other message returns an error and closes the socket.
  - Pairing secrets are 128-bit random, single-use, time-limited and
    attempt-limited, verified with constant-time HMAC bound to both certificate
    fingerprints.
  - Authenticated clients must pass `:hello` version checks before any manifest
    read, push, delete or status command is accepted.
  - Every pushed module is verified by raw SHA-256, internal module name,
    content hash and MD5 before `:code.load_binary/3`, and checked against
    `module_info(:md5)` afterwards.
  - Changed NIF modules (importing `:erlang.load_nif/2`) are never reloaded in a
    running VM; they are returned in `not_reloaded`.
  - Only modules present in this host's managed manifest may be deleted, and
    only when `:code.soft_purge/1` succeeds.
  """

  use GenServer

  alias HobDev.Push.{Identity, Manifest, Protocol, Version}

  @default_pairing_ttl_ms 300_000
  @default_pairing_max_attempts 5
  @pair_secret_bytes 16
  @recv_timeout 30_000

  @doc "Starts the host server."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {gen_opts, host_opts} = Keyword.split(opts, [:name])
    GenServer.start_link(__MODULE__, host_opts, gen_opts)
  end

  @doc "Returns the TCP port the host is listening on."
  @spec port(GenServer.server()) :: :inet.port_number()
  def port(host), do: GenServer.call(host, :port)

  @doc "Returns the host's public identity fingerprint and cert."
  @spec identity(GenServer.server()) :: Identity.t()
  def identity(host), do: GenServer.call(host, :identity)

  @doc "Returns the host's version record."
  @spec version(GenServer.server()) :: Version.t()
  def version(host), do: GenServer.call(host, :version)

  @doc "Returns the manifest of modules managed by this host."
  @spec manifest(GenServer.server()) :: Manifest.t()
  def manifest(host), do: GenServer.call(host, :manifest)

  @doc "Returns trusted client peers as `%{fingerprint_hex => label}`."
  @spec trusted_peers(GenServer.server()) :: %{String.t() => String.t()}
  def trusted_peers(host), do: GenServer.call(host, :trusted_peers)

  @doc "Removes a trusted client peer fingerprint."
  @spec revoke_peer(GenServer.server(), String.t()) :: :ok
  def revoke_peer(host, fp_hex) when is_binary(fp_hex),
    do: GenServer.call(host, {:revoke_peer, String.downcase(fp_hex)})

  @doc """
  Opens single-use pairing mode and returns `{:ok, pairing_uri}`.

  Options: `:host` (address embedded in URI, default `"127.0.0.1"`), `:ttl_ms`,
  `:max_attempts`.
  """
  @spec start_pairing(GenServer.server(), keyword()) :: {:ok, String.t()}
  def start_pairing(host, opts \\ []), do: GenServer.call(host, {:start_pairing, opts})

  @doc "Stops the host server cleanly, closing all connections it accepted."
  @spec stop(GenServer.server()) :: :ok
  def stop(host), do: GenServer.stop(host, :normal)

  @impl GenServer
  def init(opts) do
    Process.flag(:trap_exit, true)
    ip = Keyword.get(opts, :ip, {127, 0, 0, 1})
    requested_port = Keyword.get(opts, :port, 0)
    identity = Keyword.get_lazy(opts, :identity, fn -> Identity.generate("hob_host") end)

    version =
      Keyword.get_lazy(opts, :version, fn ->
        Version.current(native_lib: Keyword.get(opts, :native_lib))
      end)

    peers_file = Keyword.get(opts, :peers_file)
    trusted_peers = load_peers(peers_file, Keyword.get(opts, :trusted_peers, %{}))
    max_frame_size = Keyword.get(opts, :max_frame_size, Protocol.default_max_frame_size())

    trust_table = :ets.new(:hob_host_trust, [:set, :protected, read_concurrency: true])
    sync_trust_table(trust_table, trusted_peers, false)

    tls_opts = [
      :binary,
      active: false,
      packet: :raw,
      reuseaddr: true,
      ip: ip,
      versions: [:"tlsv1.3"],
      cert: identity.cert_der,
      key: identity.key,
      cacerts: [],
      verify: :verify_peer,
      fail_if_no_peer_cert: true,
      verify_fun: Identity.verify_fun(fn fp -> allow_cert?(trust_table, fp) end)
    ]

    with {:ok, listen_socket} <- :ssl.listen(requested_port, tls_opts),
         {:ok, {_addr, port}} <- :ssl.sockname(listen_socket) do
      server = self()

      state = %{
        listen_socket: listen_socket,
        port: port,
        ip: ip,
        identity: identity,
        version: version,
        trusted_peers: trusted_peers,
        peers_file: peers_file,
        trust_table: trust_table,
        pairing: nil,
        manifest: Keyword.get(opts, :manifest, Manifest.new()),
        module_dir: Keyword.get(opts, :module_dir),
        max_frame_size: max_frame_size,
        acceptor: nil,
        connections: MapSet.new()
      }

      acceptor = spawn_link(fn -> accept_loop(listen_socket, server, state_config(state)) end)
      {:ok, %{state | acceptor: acceptor}}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl GenServer
  def handle_call(:port, _from, state), do: {:reply, state.port, state}
  def handle_call(:identity, _from, state), do: {:reply, state.identity, state}
  def handle_call(:version, _from, state), do: {:reply, state.version, state}
  def handle_call(:manifest, _from, state), do: {:reply, state.manifest, state}
  def handle_call(:trusted_peers, _from, state), do: {:reply, state.trusted_peers, state}

  def handle_call({:revoke_peer, fp_hex}, _from, state) do
    peers = Map.delete(state.trusted_peers, fp_hex)
    persist_peers!(state.peers_file, peers)
    sync_trust_table(state.trust_table, peers, pairing_open?(state.pairing))
    {:reply, :ok, %{state | trusted_peers: peers}}
  end

  def handle_call({:start_pairing, opts}, _from, state) do
    host_str = Keyword.get(opts, :host, format_ip(state.ip))
    ttl_ms = Keyword.get(opts, :ttl_ms, @default_pairing_ttl_ms)
    max_attempts = Keyword.get(opts, :max_attempts, @default_pairing_max_attempts)
    secret = :crypto.strong_rand_bytes(@pair_secret_bytes)

    pairing = %{
      secret: secret,
      expires_at: System.monotonic_time(:millisecond) + ttl_ms,
      attempts_left: max_attempts
    }

    sync_trust_table(state.trust_table, state.trusted_peers, true)
    uri = Identity.encode_pairing_code(host_str, state.port, state.identity.fingerprint, secret)
    {:reply, {:ok, uri}, %{state | pairing: pairing}}
  end

  def handle_call({:auth_role, client_fp}, _from, state) do
    role =
      cond do
        Map.has_key?(state.trusted_peers, client_fp) -> :authenticated
        pairing_open?(state.pairing) -> :pairing
        true -> :denied
      end

    {:reply, role, state}
  end

  def handle_call({:complete_pair, client_fp, proof, label}, _from, state) do
    now = System.monotonic_time(:millisecond)

    case state.pairing do
      nil ->
        sync_trust_table(state.trust_table, state.trusted_peers, false)
        {:reply, {:error, "pairing is not open"}, state}

      %{expires_at: exp} when now > exp ->
        sync_trust_table(state.trust_table, state.trusted_peers, false)
        {:reply, {:error, "pairing code expired"}, %{state | pairing: nil}}

      %{secret: secret, attempts_left: left} = pairing ->
        expected = Identity.pairing_proof(secret, state.identity.fingerprint, client_fp)

        if :crypto.hash_equals(expected, proof) do
          peers = Map.put(state.trusted_peers, client_fp, label)
          persist_peers!(state.peers_file, peers)
          sync_trust_table(state.trust_table, peers, false)
          {:reply, :ok, %{state | trusted_peers: peers, pairing: nil}}
        else
          remaining = left - 1
          next_pairing = if remaining > 0, do: %{pairing | attempts_left: remaining}, else: nil
          sync_trust_table(state.trust_table, state.trusted_peers, next_pairing != nil)
          msg = if remaining > 0, do: "wrong pairing code", else: "pairing locked after too many attempts"
          {:reply, {:error, msg}, %{state | pairing: next_pairing}}
        end
    end
  end

  def handle_call({:push_modules, modules}, _from, state) do
    {summary, manifest} = apply_push(modules, state.manifest, state.module_dir)
    {:reply, summary, %{state | manifest: manifest}}
  end

  def handle_call({:delete_modules, names}, _from, state) do
    {summary, manifest} = apply_delete(names, state.manifest, state.module_dir)
    {:reply, summary, %{state | manifest: manifest}}
  end

  def handle_call(:status, _from, state) do
    modules =
      state.manifest.modules
      |> Map.keys()
      |> Enum.sort()
      |> Enum.map(fn name -> {name, loaded_md5_hex(name)} end)

    reply = %{
      version: state.version,
      trusted_peers: map_size(state.trusted_peers),
      modules: modules
    }

    {:reply, reply, state}
  end

  @impl GenServer
  def handle_cast({:register_conn, pid}, state) do
    Process.monitor(pid)
    {:noreply, %{state | connections: MapSet.put(state.connections, pid)}}
  end

  @impl GenServer
  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    {:noreply, %{state | connections: MapSet.delete(state.connections, pid)}}
  end

  def handle_info({:EXIT, pid, _reason}, %{acceptor: pid} = state) do
    {:stop, :normal, state}
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, state) do
    if state.acceptor, do: Process.exit(state.acceptor, :shutdown)
    Enum.each(state.connections, &Process.exit(&1, :shutdown))
    :ssl.close(state.listen_socket)
    :ok
  end

  # Connection handling

  defp state_config(state) do
    %{version: state.version, max_frame_size: state.max_frame_size}
  end

  defp accept_loop(listen_socket, server, config) do
    case :ssl.transport_accept(listen_socket, :infinity) do
      {:ok, sock} ->
        pid = spawn(fn -> serve_connection(sock, server, config) end)
        GenServer.cast(server, {:register_conn, pid})

        case :ssl.controlling_process(sock, pid) do
          :ok -> send(pid, :start_handshake)
          {:error, _closed} -> Process.exit(pid, :shutdown)
        end

        accept_loop(listen_socket, server, config)

      {:error, :closed} ->
        :ok

      {:error, _reason} ->
        accept_loop(listen_socket, server, config)
    end
  end

  defp serve_connection(sock, server, config) do
    receive do
      :start_handshake -> :ok
    end

    with {:ok, tls} <- :ssl.handshake(sock, @recv_timeout),
         {:ok, cert_der} <- :ssl.peercert(tls) do
      client_fp = Identity.fingerprint_hex(cert_der)
      role = GenServer.call(server, {:auth_role, client_fp})

      if role == :denied do
        :ssl.close(tls)
      else
        conn = %{tls: tls, server: server, config: config, client_fp: client_fp, role: role, hello_status: nil}
        message_loop(conn)
      end
    else
      {:error, _failed} -> :ssl.close(sock)
    end
  end

  defp message_loop(conn) do
    opts = [max_frame_size: conn.config.max_frame_size, timeout: @recv_timeout]

    case Protocol.recv_message(conn.tls, opts) do
      {:ok, msg} ->
        case handle_message(msg, conn) do
          {:continue, next_conn} -> message_loop(next_conn)
          :close -> :ssl.close(conn.tls)
        end

      {:error, :closed} ->
        :ssl.close(conn.tls)

      {:error, reason} ->
        send_error(conn, "protocol_error", inspect(reason))
        :ssl.close(conn.tls)
    end
  end

  defp handle_message({:pair_request, %{proof: proof, label: label}}, %{role: :pairing} = conn) do
    case GenServer.call(conn.server, {:complete_pair, conn.client_fp, proof, label}) do
      :ok ->
        send_frame(conn, {:pair_response, %{ok: true, message: "paired"}})
        {:continue, %{conn | role: :authenticated}}

      {:error, reason} ->
        send_frame(conn, {:pair_response, %{ok: false, message: reason}})
        :close
    end
  end

  defp handle_message({:pair_request, _payload}, %{role: :authenticated} = conn) do
    send_frame(conn, {:pair_response, %{ok: true, message: "already paired"}})
    {:continue, conn}
  end

  defp handle_message(_other, %{role: :pairing} = conn) do
    send_error(conn, "pairing_required", "unpaired connections may send only pair_request")
    :close
  end

  defp handle_message({:hello, client_version}, conn) do
    check = Version.check(conn.config.version, client_version)

    reply = %{
      status: check.status,
      version: conn.config.version,
      mismatches: check.mismatches
    }

    send_frame(conn, {:hello_reply, reply})
    {:continue, %{conn | hello_status: check.status}}
  end

  defp handle_message(_other, %{hello_status: nil} = conn) do
    send_error(conn, "hello_required", "send hello with runtime versions before pushing or querying")
    :close
  end

  defp handle_message(_other, %{hello_status: :error} = conn) do
    send_error(conn, "version_mismatch", "version check failed; refusing further commands on this session")
    :close
  end

  defp handle_message({:manifest_request, %{}}, conn) do
    manifest = GenServer.call(conn.server, :manifest)
    send_frame(conn, {:manifest_response, %{manifest: manifest}})
    {:continue, conn}
  end

  defp handle_message({:push_modules, %{modules: modules}}, conn) do
    summary = GenServer.call(conn.server, {:push_modules, modules}, 60_000)
    send_frame(conn, {:apply_response, summary})
    {:continue, conn}
  end

  defp handle_message({:delete_modules, %{names: names}}, conn) do
    summary = GenServer.call(conn.server, {:delete_modules, names}, 60_000)
    send_frame(conn, {:apply_response, summary})
    {:continue, conn}
  end

  defp handle_message({:status_request, %{}}, conn) do
    status = GenServer.call(conn.server, :status)
    send_frame(conn, {:status_response, status})
    {:continue, conn}
  end

  defp handle_message({kind, _payload}, conn) do
    send_error(conn, "unexpected_message", "host does not accept #{kind}")
    :close
  end

  defp send_error(conn, code, message) do
    send_frame(conn, {:error, %{code: code, message: message}})
  end

  defp send_frame(conn, msg) do
    Protocol.send_message(conn.tls, msg, max_frame_size: conn.config.max_frame_size)
  end

  # Module verification and loading

  defp apply_push(modules, manifest, module_dir) do
    empty = %{loaded: [], skipped: [], deleted: [], not_reloaded: [], failed: []}

    {acc, next_manifest} =
      Enum.reduce(modules, {empty, manifest}, fn item, {summary, man} ->
        case verify_and_load(item, module_dir) do
          {:loaded, entry} ->
            {%{summary | loaded: [item.name | summary.loaded]},
             %Manifest{modules: Map.put(man.modules, item.name, entry)}}

          {:skipped, entry} ->
            {%{summary | skipped: [item.name | summary.skipped]},
             %Manifest{modules: Map.put(man.modules, item.name, entry)}}

          {:not_reloaded, reason} ->
            {%{summary | not_reloaded: [{item.name, reason} | summary.not_reloaded]}, man}

          {:failed, reason} ->
            {%{summary | failed: [{item.name, reason} | summary.failed]}, man}
        end
      end)

    {reverse_summary(acc), next_manifest}
  end

  defp verify_and_load(
         %{
           name: name,
           app: app,
           hash: hash,
           raw_hash: raw_hash,
           md5: md5,
           loads_nif: loads_nif,
           beam: beam
         },
         module_dir
       ) do
    actual_raw = :crypto.hash(:sha256, beam) |> Base.encode16(case: :lower)

    with :ok <- check_eq(actual_raw, raw_hash, "raw SHA-256 mismatch (tampered or corrupted BEAM)"),
         {:ok, {actual_name, entry}} <- inspect_verified_beam(beam, app),
         :ok <- check_eq(actual_name, name, "module name inside BEAM (#{actual_name}) does not match declared #{name}"),
         :ok <- check_eq(entry.hash, hash, "content hash mismatch"),
         :ok <- check_eq(entry.md5, md5, "BEAM MD5 mismatch"),
         :ok <- check_bool_eq(entry.loads_nif, loads_nif, "NIF import flag mismatch") do
      load_verified_module(name, beam, entry, module_dir)
    else
      {:error, reason} -> {:failed, reason}
    end
  end

  defp inspect_verified_beam(beam, app) do
    case Manifest.inspect_beam(beam, app) do
      {:ok, result} -> {:ok, result}
      {:error, reason} -> {:error, "invalid BEAM: #{inspect(reason)}"}
    end
  end

  defp load_verified_module(name, beam, %{loads_nif: true, md5: md5} = entry, module_dir) do
    case loaded_md5_hex(name) do
      nil ->
        do_load_binary(name, beam, entry, module_dir)

      ^md5 ->
        {:skipped, entry}

      _different ->
        {:not_reloaded, "NIF module cannot be reloaded in a running VM; restart the target"}
    end
  end

  defp load_verified_module(name, beam, entry, module_dir) do
    do_load_binary(name, beam, entry, module_dir)
  end

  defp do_load_binary(name, beam, entry, module_dir) do
    mod_atom = String.to_atom(name)
    fname = ~c"hob_push:#{name}.beam"

    case :code.load_binary(mod_atom, fname, beam) do
      {:module, ^mod_atom} ->
        actual_md5 = mod_atom.module_info(:md5) |> Base.encode16(case: :lower)

        if actual_md5 == entry.md5 do
          maybe_write_beam(module_dir, name, beam)
          {:loaded, entry}
        else
          {:failed, "loaded module MD5 #{actual_md5} does not match expected #{entry.md5}"}
        end

      {:error, :on_load_failure} ->
        {:not_reloaded, "on_load failed; previous module version remains loaded"}

      {:error, reason} ->
        {:failed, "code load failed: #{inspect(reason)}"}
    end
  end

  defp apply_delete(names, manifest, module_dir) do
    empty = %{loaded: [], skipped: [], deleted: [], not_reloaded: [], failed: []}

    {acc, next_manifest} =
      Enum.reduce(names, {empty, manifest}, fn name, {summary, man} ->
        if Map.has_key?(man.modules, name) do
          case delete_managed_module(name, module_dir) do
            :ok ->
              {%{summary | deleted: [name | summary.deleted]},
               %Manifest{modules: Map.delete(man.modules, name)}}

            {:error, reason} ->
              {%{summary | failed: [{name, reason} | summary.failed]}, man}
          end
        else
          {%{summary | failed: [{name, "module is not managed by this host"} | summary.failed]}, man}
        end
      end)

    {reverse_summary(acc), next_manifest}
  end

  defp delete_managed_module(name, module_dir) do
    with {:ok, mod_atom} <- existing_atom(name),
         true <- :code.soft_purge(mod_atom) do
      :code.delete(mod_atom)
      _ = :code.soft_purge(mod_atom)
      maybe_remove_beam(module_dir, name)
      :ok
    else
      :error ->
        maybe_remove_beam(module_dir, name)
        :ok

      false ->
        {:error, "module still has running old code; cannot purge safely"}
    end
  end

  defp existing_atom(name) do
    {:ok, String.to_existing_atom(name)}
  rescue
    ArgumentError -> :error
  end

  defp loaded_md5_hex(name) do
    with {:ok, mod_atom} <- existing_atom(name),
         {:file, _path} <- :code.is_loaded(mod_atom) do
      mod_atom.module_info(:md5) |> Base.encode16(case: :lower)
    else
      _not_loaded -> nil
    end
  end

  defp maybe_write_beam(nil, _name, _beam), do: :ok

  defp maybe_write_beam(dir, name, beam) do
    File.mkdir_p!(dir)
    dest = beam_path(dir, name)
    tmp = "#{dest}.#{System.unique_integer([:positive])}.tmp"

    try do
      File.write!(tmp, beam, [:exclusive])
      File.rename!(tmp, dest)
    after
      File.rm(tmp)
    end
  end

  defp maybe_remove_beam(nil, _name), do: :ok
  defp maybe_remove_beam(dir, name), do: File.rm(beam_path(dir, name))

  defp beam_path(dir, name) do
    safe = :crypto.hash(:sha256, name) |> Base.encode16(case: :lower)
    Path.join(dir, "#{safe}.beam")
  end

  defp reverse_summary(summary) do
    %{
      loaded: Enum.reverse(summary.loaded),
      skipped: Enum.reverse(summary.skipped),
      deleted: Enum.reverse(summary.deleted),
      not_reloaded: Enum.reverse(summary.not_reloaded),
      failed: Enum.reverse(summary.failed)
    }
  end

  defp check_eq(actual, expected, reason) do
    if byte_size(actual) == byte_size(expected) and :crypto.hash_equals(actual, expected),
      do: :ok,
      else: {:error, reason}
  end

  defp check_bool_eq(value, value, _reason), do: :ok
  defp check_bool_eq(_actual, _expected, reason), do: {:error, reason}

  # Trust table and persistence

  defp allow_cert?(table, fp) do
    [{:trusted, trusted}] = :ets.lookup(table, :trusted)
    [{:pairing_open, open?}] = :ets.lookup(table, :pairing_open)
    MapSet.member?(trusted, fp) or open?
  end

  defp sync_trust_table(table, trusted_peers, open?) do
    :ets.insert(table, {:trusted, trusted_peers |> Map.keys() |> MapSet.new()})
    :ets.insert(table, {:pairing_open, open?})
  end

  defp pairing_open?(nil), do: false
  defp pairing_open?(%{expires_at: exp}), do: System.monotonic_time(:millisecond) <= exp

  defp load_peers(nil, initial), do: normalize_peers(initial)

  defp load_peers(path, initial) do
    case File.read(path) do
      {:ok, body} ->
        case JSON.decode(body) do
          {:ok, %{} = map} -> Map.merge(normalize_peers(initial), normalize_peers(map))
          _invalid -> normalize_peers(initial)
        end

      {:error, :enoent} ->
        normalize_peers(initial)
    end
  end

  defp persist_peers!(nil, _peers), do: :ok

  defp persist_peers!(path, peers) do
    dir = Path.dirname(path)
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    tmp = "#{path}.#{System.unique_integer([:positive])}.tmp"

    try do
      File.write!(tmp, JSON.encode!(peers), [:exclusive])
      File.chmod!(tmp, 0o600)
      File.rename!(tmp, path)
    after
      File.rm(tmp)
    end
  end

  defp normalize_peers(peers) do
    Map.new(peers, fn {fp, label} -> {String.downcase(fp), to_string(label)} end)
  end

  defp format_ip(ip), do: ip |> :inet.ntoa() |> List.to_string()
end
