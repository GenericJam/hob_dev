defmodule HobDev.HostTest do
  # The host runs in this VM here, because nothing in this file loads a module.
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Bitwise
  import ExUnit.CaptureLog

  alias HobDev.{Host, Push}
  alias HobDev.Push.{Identity, PairingCode, Protocol, Version}
  alias HobDev.TestSupport.{Files, PushGenerators, Wire}

  @moduletag :capture_log
  @localhost {127, 0, 0, 1}
  @connections 16

  setup do
    %{dir: Files.temp_dir()}
  end

  defp start(dir, options \\ []) do
    start_supervised!(%{id: make_ref(), start: {Host, :start_link, [[dir: dir] ++ options]}})
  end

  defp start_error(options) do
    Process.flag(:trap_exit, true)
    {:error, reason} = Host.start_link(options)
    reason
  end

  defp paired(host) do
    identity = Identity.generate()
    {:ok, target} = Push.pair(Host.open_pairing(host), identity, "laptop")
    {target, identity}
  end

  defp secret(host) do
    {:ok, %{secret: secret, fingerprint: fingerprint}} =
      PairingCode.decode(Host.open_pairing(host))

    {secret, fingerprint}
  end

  defp ask(tls, message, answer) do
    :ok = Protocol.send_message(tls, message)
    Protocol.recv_message(tls, [answer], 10_000)
  end

  describe "the address" do
    # The person who owns this project hasn't decided how a target trusts a machine across a network.
    # Until then no option may open the port to one.
    test "is refused unless it is loopback, and nothing listens", %{dir: dir} do
      for ip <- [
            {0, 0, 0, 0},
            {192, 168, 1, 20},
            {10, 0, 0, 1},
            {128, 0, 0, 1},
            {126, 255, 255, 255},
            {0, 0, 0, 0, 0, 0, 0, 0},
            {0xFE80, 0, 0, 0, 0, 0, 0, 1},
            {0x2001, 0xDB8, 0, 0, 0, 0, 0, 1},
            {0, 0, 0, 0, 0, 0, 0, 2},
            # Two ways to write an IPv4 address in IPv6: any address, and this machine's.
            {0, 0, 0, 0, 0, 0xFFFF, 0, 0},
            {0, 0, 0, 0, 0, 0xFFFF, 0x7F00, 1},
            :any,
            :loopback,
            "127.0.0.1",
            ~c"127.0.0.1",
            {:local, Path.join(dir, "socket")},
            nil
          ] do
        assert start_error(dir: dir, ip: ip) == {:not_loopback, ip}
      end

      # Refused before anything was done.
      assert File.ls!(dir) == []
    end

    property "of any other network is refused", %{dir: dir} do
      ipv4 = filter(tuple({byte(), byte(), byte(), byte()}), &(elem(&1, 0) != 127))
      ipv6 = map(list_of(integer(0..0xFFFF), length: 8), &List.to_tuple/1)

      check all(ip <- one_of([ipv4, ipv6]), ip != {0, 0, 0, 0, 0, 0, 0, 1}) do
        assert start_error(dir: dir, ip: ip) == {:not_loopback, ip}
      end
    end

    test "that is given by default can't be reached from outside this machine", %{dir: dir} do
      port = Host.port(start(dir))
      assert {:ok, socket} = :gen_tcp.connect(@localhost, port, [])
      :gen_tcp.close(socket)

      {:ok, interfaces} = :inet.getifaddrs()

      for {_name, properties} <- interfaces,
          {:addr, {a, _, _, _} = ip} when a != 127 <- properties do
        assert {:error, _refused} = :gen_tcp.connect(ip, port, [], 5_000)
      end
    end

    test "can be IPv6's loopback", %{dir: dir} do
      host = start(dir, ip: {0, 0, 0, 0, 0, 0, 0, 1})
      {target, identity} = paired(host)
      assert target.address == {0, 0, 0, 0, 0, 0, 0, 1}
      assert {:ok, connection} = Push.connect(target, identity)
      assert Push.manifest(connection) == {:ok, %{}}
    end
  end

  describe "the files" do
    test "keep the key and the trusted machines when the host starts again", %{dir: dir} do
      host = start(dir)
      {target, identity} = paired(host)
      :ok = GenServer.stop(host)

      host = start(dir)
      assert Host.peers(host) == {:ok, %{identity.fingerprint => "laptop"}}
      assert {:ok, _connection} = Push.connect(%{target | port: Host.port(host)}, identity)
    end

    test "stop the host from starting when the key is damaged, and aren't replaced", %{dir: dir} do
      _paired = paired(start(dir))
      path = Path.join(dir, "identity.json")
      half = binary_part(File.read!(path), 0, 200)
      File.write!(path, half)

      assert start_error(dir: dir) == {:damaged, path}
      assert File.read!(path) == half
    end

    # Whoever can write there can make a file with a key of their own.
    test "are refused in a directory that others can write to", %{dir: dir} do
      host = start(dir)
      :ok = GenServer.stop(host)

      for path <- [dir, Path.join(dir, "trusted")] do
        File.chmod!(path, 0o777)
        assert start_error(dir: dir) == {:open_to_others, path}
        File.chmod!(path, 0o700)
      end

      File.chmod!(Path.join(dir, "identity.json"), 0o644)
      assert {:open_to_others, _key} = start_error(dir: dir)
    end

    # Each host used to keep a copy of the list and write it back.
    test "hold for every host that uses them", %{dir: dir} do
      [one, two] = [start(dir), start(dir)]
      {target, revoked} = paired(one)
      at_two = %{target | port: Host.port(two)}
      assert {:ok, connection} = Push.connect(at_two, revoked)

      assert Host.forget(one, revoked.fingerprint) == :ok
      assert Push.manifest(connection) == {:error, {:no_answer, :closed}}
      assert Push.connect(at_two, revoked) == {:error, :not_trusted}

      {_target, other} = paired(two)
      expected = {:ok, %{other.fingerprint => "laptop"}}
      for host <- [one, two, start(dir)], do: assert(Host.peers(host) == expected)
    end

    test "decide: a pairing that can't be written down isn't one", %{dir: dir} do
      host = start(dir)
      code = Host.open_pairing(host)
      trusted = Path.join(dir, "trusted")
      File.chmod!(trusted, 0o500)
      result = Push.pair(code, Identity.generate(), "laptop")
      File.chmod!(trusted, 0o700)

      assert {:error, {:not_paired, text}} = result
      assert text =~ "couldn't write down"
      assert Host.peers(host) == {:ok, %{}}
      assert {:error, :not_trusted} = Push.pair(code, Identity.generate(), "laptop")
    end
  end

  describe "pairing" do
    test "trusts one machine, under the name it gives", %{dir: dir} do
      host = start(dir)
      {target, identity} = paired(host)

      assert Host.peers(host) == {:ok, %{identity.fingerprint => "laptop"}}
      assert {:ok, connection} = Push.connect(target, identity)
      assert connection.notes == []
    end

    # All of them are past the handshake with the right code in hand before the first one uses it.
    test "takes one of many that use the code at the same time", %{dir: dir} do
      host = start(dir)
      {secret, host_fingerprint} = secret(host)

      connections =
        for _nth <- 1..12 do
          identity = Identity.generate()
          {:ok, tls} = Wire.connect(Host.port(host), identity)
          proof = PairingCode.proof(secret, host_fingerprint, identity.fingerprint)
          {tls, identity, {:pair_request, %{proof: proof, label: "laptop"}}}
        end

      # The server ends its side of the handshake later than the client. Every connection has to be
      # let in before the pairing is used up, so the host is held until all requests are there.
      :ok = :sys.suspend(host)
      for {tls, _identity, request} <- connections, do: :ok = Protocol.send_message(tls, request)
      wait_until(fn -> waiting_calls(host) == 12 end)
      :ok = :sys.resume(host)

      paired =
        for {tls, identity, _request} <- connections,
            {:ok, {:pair_reply, %{paired?: true}}} <-
              [Protocol.recv_message(tls, [:pair_reply], 10_000)],
            do: identity.fingerprint

      assert [fingerprint] = paired
      assert Host.peers(host) == {:ok, %{fingerprint => "laptop"}}
    end

    test "closes after five wrong codes, for the right one too", %{dir: dir} do
      host = start(dir)
      code = Host.open_pairing(host)
      {:ok, right} = PairingCode.decode(code)
      wrong = PairingCode.encode(%{right | secret: PairingCode.new_secret()})

      texts =
        for _nth <- 1..5 do
          assert {:error, {:not_paired, text}} = Push.pair(wrong, Identity.generate(), "guess")
          text
        end

      assert List.last(texts) =~ "last attempt"
      assert Push.pair(code, Identity.generate(), "laptop") == {:error, :not_trusted}
      assert Host.peers(host) == {:ok, %{}}
    end

    test "doesn't take a proof made for another key", %{dir: dir} do
      host = start(dir)
      {secret, host_fingerprint} = secret(host)
      proof = PairingCode.proof(secret, host_fingerprint, Identity.generate().fingerprint)
      {:ok, tls} = Wire.connect(Host.port(host), Identity.generate())

      request = {:pair_request, %{proof: proof, label: "thief"}}
      assert {:ok, {:pair_reply, %{paired?: false}}} = ask(tls, request, :pair_reply)
      assert Host.peers(host) == {:ok, %{}}
    end

    test "lets an unknown key do nothing else", %{dir: dir} do
      host = start(dir)
      _code = Host.open_pairing(host)

      for message <- [
            {:hello, Version.current(nil)},
            {:manifest_request, %{}},
            {:push, %{base: <<0::256>>, modules: [], delete: []}}
          ] do
        {:ok, tls} = Wire.connect(Host.port(host), Identity.generate())
        assert {:ok, {:failure, text}} = ask(tls, message, :failure)
        assert text =~ "unexpected"
        assert :ssl.recv(tls, 0, 10_000) == {:error, :closed}
      end
    end

    test "answers a request that is too large without reading it", %{dir: dir} do
      host = start(dir)
      _code = Host.open_pairing(host)
      {:ok, tls} = Wire.connect(Host.port(host), Identity.generate())

      # Only the header is sent, so an answer means that the rest wasn't waited for.
      :ok = :ssl.send(tls, <<"HOBP", 1, 1, 0xFFFFFFFF::32>>)
      assert {:ok, {:failure, text}} = Protocol.recv_message(tls, [:failure], 10_000)
      assert text =~ "too_large"
    end

    test "isn't tried with a name the target would refuse", %{dir: dir} do
      host = start(dir)
      code = Host.open_pairing(host)
      assert Push.pair(code, Identity.generate(), "\e[2J") == {:error, :invalid_label}

      assert Push.pair("hob-pair://", Identity.generate(), "laptop") ==
               {:error, :invalid_pairing_code}
    end
  end

  describe "a key" do
    test "the host doesn't know is refused in the handshake", %{dir: dir} do
      host = start(dir)
      {target, _identity} = paired(host)
      stranger = Identity.generate()

      assert Push.connect(target, stranger) == {:error, :not_trusted}

      # Not by a message from the host's own code, but by TLS.
      {:ok, tls} = Wire.connect(target.port, stranger)
      assert {:error, {:tls_alert, {:unknown_ca, _text}}} = :ssl.recv(tls, 0, 10_000)
    end

    test "is required", %{dir: dir} do
      options = [:binary, active: false, verify: :verify_none, versions: [:"tlsv1.3"]]
      host = start(dir)
      _code = Host.open_pairing(host)
      {:ok, tls} = :ssl.connect(@localhost, Host.port(host), options, 10_000)
      assert {:error, {:tls_alert, {:certificate_required, _text}}} = :ssl.recv(tls, 0, 10_000)
    end

    # What a machine shows isn't secret. This one has a certificate from an authority of its own and
    # sends the trusted machine's along with it.
    test "of its own with a trusted one attached is refused", %{dir: dir} do
      host = start(dir)
      {target, identity} = paired(host)
      options = [digest: :sha256, key: {:namedCurve, :secp256r1}]
      chain = %{root: options, intermediates: [], peer: options}

      %{client_config: config} =
        :public_key.pkix_test_data(%{server_chain: chain, client_chain: chain})

      for certificates <- [
            [config[:cert]],
            [config[:cert] | config[:cacerts]],
            [config[:cert], identity.certificate]
          ] do
        options =
          identity
          |> Identity.tls_options(fn _any -> true end)
          |> Keyword.merge(cert: certificates, key: config[:key], active: false)

        {:ok, tls} = :ssl.connect(@localhost, target.port, options, 10_000)
        assert {:error, {:tls_alert, {:unknown_ca, _text}}} = :ssl.recv(tls, 0, 10_000)
      end
    end

    # Made as this program makes its own. All of these have the same name in them, so OTP takes the trusted
    # certificate for the one that signed the other.
    test "of another machine with a trusted one attached is refused on both sides", %{dir: dir} do
      {target, identity} = paired(start(dir))
      attacker = Identity.generate()
      chain = [attacker.certificate, identity.certificate]

      {:ok, tls} = Wire.connect(target.port, attacker, cert: chain)
      assert {:error, {:tls_alert, {:unknown_ca, _text}}} = :ssl.recv(tls, 0, 10_000)

      {port, impostor} =
        Wire.start_fake(attacker, &:ssl.recv(&1, 0, 10_000),
          cert: [attacker.certificate, target_certificate(target)]
        )

      assert Push.connect(%{target | port: port}, identity) == {:error, :wrong_key}
      assert {:error, {:tls_alert, _alert}} = Task.await(impostor, 30_000)
    end

    # The answer reaches a client before, while or after it sends its first message.
    test "that is refused is always reported as that", %{dir: dir} do
      {target, _identity} = paired(start(dir))
      stranger = Identity.generate()

      results =
        1..600
        |> Task.async_stream(fn _nth -> Push.connect(target, stranger) end,
          max_concurrency: 16,
          timeout: 60_000
        )
        |> Enum.frequencies()

      assert results == %{{:ok, {:error, :not_trusted}} => 600}
    end

    test "that is forgotten is refused, also on a connection it has open", %{dir: dir} do
      host = start(dir)
      {target, identity} = paired(host)
      {:ok, connection} = Push.connect(target, identity)
      assert Push.manifest(connection) == {:ok, %{}}

      assert Host.forget(host, identity.fingerprint) == :ok
      assert Push.manifest(connection) == {:error, {:no_answer, :closed}}
      assert Push.connect(target, identity) == {:error, :not_trusted}

      :ok = GenServer.stop(host)
      assert Host.peers(start(dir)) == {:ok, %{}}
    end

    # A resumed session shows no certificate, so the host would have nothing to check.
    test "is shown every time: the host gives no session tickets", %{dir: dir} do
      host = start(dir)
      {target, identity} = paired(host)
      {:ok, tls} = Wire.connect(target.port, identity, session_tickets: :manual)

      # A ticket would come before the first answer.
      hello = {:hello, Version.current(nil)}
      assert {:ok, {:hello_reply, %{accepted?: true}}} = ask(tls, hello, :hello_reply)
      refute_received {:ssl, :session_ticket, _ticket}
    end

    test "of the target that is another one is noticed before anything is sent", %{dir: dir} do
      {target, identity} = paired(start(dir))
      {port, impostor} = Wire.start_fake(Identity.generate(), &:ssl.recv(&1, 0, 10_000))

      assert Push.connect(%{target | port: port}, identity) == {:error, :wrong_key}
      # The impostor accepts any key, and still never gets as far as reading.
      assert {:error, {:tls_alert, {:unknown_ca, _text}}} = Task.await(impostor, 30_000)
    end

    test "of the target is checked when pairing too", %{dir: dir} do
      {:ok, code} = PairingCode.decode(Host.open_pairing(start(dir)))
      {port, impostor} = Wire.start_fake(Identity.generate(), &:ssl.recv(&1, 0, 10_000))

      code = PairingCode.encode(%{code | port: port})
      assert Push.pair(code, Identity.generate(), "laptop") == {:error, :wrong_key}
      assert {:error, {:tls_alert, _alert}} = Task.await(impostor, 30_000)
    end
  end

  describe "a caller that hasn't shown a trusted key" do
    test "is cut off when it says nothing or stops halfway", %{dir: dir} do
      within_clock(300, fn clock ->
        port = Host.port(start(dir, time_to_authenticate: clock))
        silent = tcp(port)
        half = tcp(port)
        :gen_tcp.send(half, <<22, 3, 1, 2, 0, 1>>)
        for socket <- [silent, half], do: assert(until_closed(:gen_tcp, socket) == :closed)
      end)

      for bytes <- ["", <<"HOBP", 1>>, <<"HOBP", 1, 1, 40::32, 0>>] do
        within_clock(300, fn clock ->
          host = start(dir, time_to_authenticate: clock)
          _code = Host.open_pairing(host)

          with {:ok, tls} <- Wire.connect(Host.port(host), Identity.generate()),
               :ok <- :ssl.send(tls, bytes) do
            assert until_closed(:ssl, tls) == :closed
          else
            {:error, _cut_off} -> :too_slow
          end
        end)
      end
    end

    # What it is sent piles up on the host's side, and closing the socket used to wait for that.
    test "is cut off when it never reads", %{dir: dir} do
      within_clock(1_000, fn clock ->
        host = start(dir, time_to_authenticate: clock)
        _code = Host.open_pairing(host)
        port = Host.port(host)
        {relay_port, meddle} = Wire.start_relay(port)

        with {:ok, tls} <- Wire.connect(relay_port, Identity.generate()),
             [socket] <- accepted(port),
             # The system would keep megabytes before anything waits in the host.
             :ok <- :inet.setopts(socket, sndbuf: 4096),
             :ok = meddle.(:stop_reading),
             :ok <- pile_up(tls, socket) do
          # Their clocks start after this one's, one after the other. The host sends for up to 30 s.
          for _nth <- 1..2, do: assert(until_closed(:gen_tcp, tcp(port)) == :closed)
          assert Port.info(socket) == nil
        else
          _cut_off -> :too_slow
        end
      end)
    end

    test "leaves no crash in the log when it breaks off right after the handshake", %{dir: dir} do
      host = start(dir)
      _code = Host.open_pairing(host)
      port = Host.port(host)
      stranger = Identity.generate()

      log =
        capture_log(fn ->
          1..600
          |> Task.async_stream(fn _nth -> break_off(port, stranger) end,
            max_concurrency: @connections,
            timeout: 60_000
          )
          |> Stream.run()
        end)

      refute log =~ "terminating"
    end

    test "can keep others out only until its time is up", %{dir: dir} do
      {target, identity} = paired(start(dir))

      within_clock(1_000, fn clock ->
        host = start(dir, time_to_authenticate: clock)
        port = Host.port(host)
        silent = for _nth <- 1..(@connections * 2), do: tcp(port)
        assert connections(host) <= @connections
        result = Push.connect(%{target | port: port}, identity)
        assert connections(host) <= @connections
        Enum.each(silent, &:gen_tcp.close/1)

        # Its own time may have been too short.
        with {:error, _cut_off} <- result, do: :too_slow
      end)
    end

    test "is told at once that a message of the handshake is too large", %{dir: dir} do
      host = start(dir, time_to_authenticate: 60_000)
      socket = tcp(Host.port(host))

      # The start of a first message of 20,000 bytes. An answer means that the rest isn't waited for.
      start_of_hello = <<1, 20_000::24, 0::800>>

      :ok =
        :gen_tcp.send(socket, <<22, 3, 1, byte_size(start_of_hello)::16, start_of_hello::binary>>)

      assert {:ok, <<21, _alert::binary>>} = :gen_tcp.recv(socket, 0, 30_000)
    end

    # The host is held for longer than the clock allows. It used to trust the machine and not tell it.
    test "is told that it is paired however long the host takes", %{dir: dir} do
      within_clock(300, fn clock ->
        host = start(dir, time_to_authenticate: clock)
        code = Host.open_pairing(host)
        :ok = :sys.suspend(host)
        identity = Identity.generate()
        pairing = Task.async(fn -> Push.pair(code, identity, "laptop") end)
        wait_until(fn -> waiting_calls(host) == 1 or not Process.alive?(pairing.pid) end)
        asked? = waiting_calls(host) == 1

        # Its clock starts after the other's, so when this one is cut off the other's time is up too.
        if asked?, do: assert(until_closed(:gen_tcp, tcp(port_in(code))) == :closed)
        :ok = :sys.resume(host)
        result = Task.await(pairing, 30_000)

        if asked? do
          assert {:ok, _target} = result
          assert Host.peers(host) == {:ok, %{identity.fingerprint => "laptop"}}
        else
          :too_slow
        end
      end)
    end

    property "can send any bytes without harm to the host", %{dir: dir} do
      host = start(dir)
      _code = Host.open_pairing(host)
      port = Host.port(host)

      log =
        capture_log(fn ->
          check all(bytes <- one_of([binary(), PushGenerators.damaged_frame()]), max_runs: 100) do
            {:ok, tcp} = :gen_tcp.connect(@localhost, port, [:binary, active: false])
            :gen_tcp.send(tcp, bytes)
            :gen_tcp.close(tcp)

            {:ok, tls} = Wire.connect(port, Identity.generate())
            :ssl.send(tls, bytes)

            # Half a message would be waited for otherwise. An error if the host has hung up already.
            :ssl.shutdown(tls, :write)
            assert until_closed(:ssl, tls) != :timeout
            :ssl.close(tls)
          end

          # Every process that ended is replaced, a moment later.
          wait_until(fn -> connections(host) == @connections end)
        end)

      # One that crashed would be replaced as well.
      refute log =~ "terminating"
      assert Host.peers(host) == {:ok, %{}}
    end
  end

  # Made-up modules can't pass their SHA-256, so nothing is loaded into this VM.
  test "a trusted machine can send any bytes and the host goes on", %{dir: dir} do
    host = start(dir)
    {target, identity} = paired(host)

    log =
      capture_log(fn ->
        check all(bytes <- PushGenerators.damaged_frame(), max_runs: 150) do
          {:ok, connection} = Push.connect(target, identity)
          :ok = :ssl.send(connection.socket, bytes)
          # An error if the host has hung up already.
          :ssl.shutdown(connection.socket, :write)
          assert until_closed(:ssl, connection.socket) in [:closed, :einval]
          Push.close(connection)
        end
      end)

    refute log =~ "terminating"
    assert Host.port(host) == target.port
    {:ok, connection} = Push.connect(target, identity)
    assert Push.manifest(connection) == {:ok, %{}}
  end

  test "another protocol version is explained", %{dir: dir} do
    host = start(dir)
    {target, identity} = paired(host)

    # A newer client is told which version the host speaks: it is in the answer's header.
    {:ok, tls} = Wire.connect(target.port, identity)
    :ok = :ssl.send(tls, <<"HOBP", 2, 3, 0::32>>)
    assert {:ok, <<"HOBP", 1, _rest::binary>>} = :ssl.recv(tls, 10, 10_000)

    # And this client explains what a newer host answers.
    {port, _task} =
      Wire.start_fake(identity, fn tls ->
        {:ok, _hello} = Protocol.recv_message(tls, [:hello], 10_000)
        :ssl.send(tls, <<"HOBP", 2, 4, 0::32>>)
      end)

    newer = %{target | port: port, fingerprint: identity.fingerprint}
    assert {:error, {:version_mismatch, [text]}} = Push.connect(newer, identity)
    assert text =~ "the target speaks protocol 2, this machine 1"
  end

  test "a trusted machine isn't on the clock any more", %{dir: dir} do
    {target, identity} = paired(start(dir))

    within_clock(300, fn clock ->
      port = Host.port(start(dir, time_to_authenticate: clock))

      case Push.connect(%{target | port: port}, identity) do
        {:ok, connection} ->
          # Its clock starts after the other's would have, so when it is cut off the other's time is up
          # too.
          assert until_closed(:gen_tcp, tcp(port)) == :closed
          assert Push.manifest(connection) == {:ok, %{}}

        {:error, _cut_off} ->
          :too_slow
      end
    end)
  end

  test "a message that isn't for the host doesn't end it", %{dir: dir} do
    host = start(dir)
    send(host, :hello)
    send(host, {:EXIT, self(), :normal})
    assert {:ok, %{}} = Host.peers(host)
  end

  test "the host stops when its listener is gone, instead of trying forever", %{dir: dir} do
    Process.flag(:trap_exit, true)
    {:ok, host} = Host.start_link(dir: dir)
    :gen_tcp.close(:sys.get_state(host).connection.listener)
    assert_receive {:EXIT, ^host, {:shutdown, :listener_closed}}, 10_000
  end

  test "stopping the host ends the connections it is serving", %{dir: dir} do
    host = start(dir)
    {target, identity} = paired(host)
    {:ok, connection} = Push.connect(target, identity)
    :ok = GenServer.stop(host)
    assert :ssl.recv(connection.socket, 0, 10_000) == {:error, :closed}
    assert {:error, {:connect, :econnrefused}} = Push.connect(target, identity)
  end

  test "the files are the owner's alone", %{dir: dir} do
    _paired = paired(start(dir))

    assert Enum.sort(File.ls!(dir)) == ["identity.json", "trusted"]

    for path <- Path.wildcard(dir <> "/**") do
      assert (File.stat!(path).mode &&& 0o077) == 0
    end
  end

  defp tcp(port) do
    {:ok, socket} = :gen_tcp.connect(@localhost, port, [:binary, active: false])
    socket
  end

  defp port_in(code) do
    {:ok, %{port: port}} = PairingCode.decode(code)
    port
  end

  # What a target shows to anyone who connects.
  defp target_certificate(%{port: port, fingerprint: fingerprint}) do
    {:ok, tls} = Wire.connect(port, Identity.generate())
    {:ok, certificate} = :ssl.peercert(tls)
    ^fingerprint = Identity.fingerprint(certificate)
    certificate
  end

  # The host is linked to its connections and to whoever started it.
  defp connections(host) do
    {:links, links} = Process.info(host, :links)
    Enum.count(links, &is_pid/1) - 1
  end

  defp waiting_calls(host) do
    {:messages, messages} = Process.info(host, :messages)
    Enum.count(messages, &match?({:"$gen_call", _from, {:pair, _request}}, &1))
  end

  # Fails by the test's own time limit, so a slow machine only makes it take longer.
  defp wait_until(condition) do
    if not condition.() do
      Process.sleep(5)
      wait_until(condition)
    end
  end

  # Right behind the handshake comes something that isn't TLS, so the host's side of the connection may be
  # gone by the time the host looks at it.
  defp break_off(port, identity) do
    socket = tcp(port)
    options = Identity.tls_options(identity, fn _any -> true end)
    {:ok, _tls} = :ssl.connect(socket, options, 30_000)
    :gen_tcp.send(socket, <<23, 3, 3, 20::16, 0::160>>)
    :gen_tcp.close(socket)
  end

  # Runs a test in which something has to be done before the host's clock runs out. On a machine that is
  # too busy for that, it says so and gets twice the time.
  defp within_clock(clock, test) do
    if test.(clock) == :too_slow, do: within_clock(clock * 2, test), else: :ok
  end

  # The host's sockets for its callers. The host runs in this VM.
  defp accepted(port) do
    for socket <- Port.list(),
        Port.info(socket, :name) == {:name, ~c"tcp_inet"},
        {:ok, {_ip, ^port}} <- [:inet.sockname(socket)],
        {:ok, _caller} <- [:inet.peername(socket)],
        do: socket
  end

  # Asks for new keys, which the host has to answer, until answers are waiting to be sent.
  defp pile_up(tls, socket) do
    case Port.info(socket, :queue_size) do
      {:queue_size, 0} -> with :ok <- :ssl.update_keys(tls, :read_write), do: pile_up(tls, socket)
      {:queue_size, _waiting} -> :ok
      nil -> :closed
    end
  end

  # What the host says before it hangs up, an alert or an explanation, isn't the point.
  defp until_closed(transport, socket) do
    case transport.recv(socket, 0, 25_000) do
      {:ok, _bytes} -> until_closed(transport, socket)
      {:error, reason} -> reason
    end
  end
end
