defmodule HobDev.HostTest do
  # The host runs in this VM here, because nothing in this file loads a module.
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Bitwise
  import ExUnit.CaptureLog

  alias HobDev.{Host, Push}
  alias HobDev.Host.Connection
  alias HobDev.Push.{Address, Identity, PairingWords, Protocol, Srp, Version}
  alias HobDev.TestSupport.{Files, PushGenerators, Wire}

  @moduletag :capture_log
  @localhost {127, 0, 0, 1}
  @connections 16
  @per_address 4

  # Only Linux has all of 127.0.0.0/8 without being told.
  @many_addresses if :os.type() == {:unix, :linux}, do: false, else: "needs 127.0.0.2 and more"
  @no_modes match?({:win32, _name}, :os.type()) && "Windows has no modes"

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

  defp port(host), do: host |> Host.address() |> elem(1)

  defp paired(host) do
    identity = Identity.generate()
    {:ok, target, _system} = pair(host, Host.open_pairing(host), identity)
    {target, identity}
  end

  defp pair(host, words, identity) do
    wait_for_place(host)
    Push.pair(Host.address(host), words, identity, "laptop")
  end

  # The host notices a moment later that a caller has gone.
  defp wait_for_place(host), do: wait_until(fn -> places(host) < @per_address end)

  defp connect_until_answered(target, identity) do
    with {:error, {:connect, _hung_up}} <- Push.connect(target, identity),
         do: connect_until_answered(target, identity)
  end

  # The words after these, so that they are wrong for sure.
  defp other_words(words) do
    [first | rest] = String.split(words, "-")
    next = Enum.find(PairingWords.all(), &(&1 != first))
    Enum.join([next | rest], "-")
  end

  # A client's side of the pairing up to its proof, which is returned with the key it was made with.
  # `start` and `seen` replace what an honest one would send and take the proof over.
  defp prepare(tls, words, identity, options \\ []) do
    {a, _private} = keys = Keyword.get_lazy(options, :keys, &Srp.client_keys/0)

    {:ok, {:pair_challenge, %{salt: salt, b: b}}} =
      ask(tls, {:pair_start, %{a: a}}, :pair_challenge)

    {:ok, key} = Srp.client_key(words, salt, keys, b)
    {:ok, certificate} = :ssl.peercert(tls)
    host = Identity.fingerprint(certificate)
    client = Keyword.get(options, :client, identity.fingerprint)
    proof = Srp.client_proof(key, %{host: host, client: client, a: a, b: b}, "laptop")
    {:pair_proof, %{proof: proof, label: "laptop"}}
  end

  defp ask(tls, message, answer) do
    :ok = Protocol.send_message(tls, message)
    Protocol.recv_message(tls, [answer], 10_000)
  end

  describe "the address" do
    test "is refused unless it is loopback or a private one of this machine, and nothing listens",
         %{
           dir: dir
         } do
      for ip <- [
            {0, 0, 0, 0},
            {8, 8, 8, 8},
            {172, 32, 0, 1},
            {192, 169, 0, 1},
            {100, 128, 0, 1},
            {224, 0, 0, 251},
            {255, 255, 255, 255},
            {0, 0, 0, 0, 0, 0, 0, 0},
            {0xFE80, 0, 0, 0, 0, 0, 0, 1},
            {0x2001, 0xDB8, 0, 0, 0, 0, 0, 1},
            {0xFF02, 0, 0, 0, 0, 0, 0, 1},
            # Three ways to write an IPv4 address in IPv6: any address, this machine's, a private one.
            {0, 0, 0, 0, 0, 0xFFFF, 0, 0},
            {0, 0, 0, 0, 0, 0xFFFF, 0x7F00, 1},
            {0, 0, 0, 0, 0, 0xFFFF, 0xC0A8, 1},
            :any,
            :loopback,
            "127.0.0.1",
            ~c"127.0.0.1",
            {:local, Path.join(dir, "socket")},
            nil
          ] do
        assert start_error(dir: dir, ip: ip) == {:not_private, ip}
      end

      foreign = Enum.find(1..254, &({10, 255, 254, &1} not in Address.own()))
      ip = {10, 255, 254, foreign}
      assert start_error(dir: dir, ip: ip) == {:not_this_machine, ip}

      # Refused before anything was done.
      assert File.ls!(dir) == []
    end

    test "that public machines have is refused by the client too, before anything is sent" do
      for ip <- [{8, 8, 8, 8}, {0, 0, 0, 0}, {0x2001, 0xDB8, 0, 0, 0, 0, 0, 1}] do
        assert Push.pair({ip, 4040}, "ivory tunnel goat", Identity.generate(), "laptop") ==
                 {:error, {:not_private, ip}}
      end
    end

    test "that is given by default can't be reached from outside this machine", %{dir: dir} do
      port = port(start(dir))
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
      assert {:ok, _connection} = Push.connect(%{target | port: port(host)}, identity)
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
    @tag skip: @no_modes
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
      at_two = %{target | port: port(two)}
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
      words = Host.open_pairing(host)
      trusted = Path.join(dir, "trusted")

      {result, log} =
        Files.while_unwritable(trusted, fn ->
          with_log(fn -> pair(host, words, Identity.generate()) end)
        end)

      assert result == {:error, {:not_paired, :not_saved}}
      assert log =~ "can't write down the new key: permission denied"
      assert Host.peers(host) == {:ok, %{}}
      assert {:error, :not_trusted} = pair(host, words, Identity.generate())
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

    # All of them have shown the right words before the first one is answered.
    test "takes one of many that use the words at the same time", %{dir: dir} do
      host = start(dir)
      words = Host.open_pairing(host)

      connections =
        for _nth <- 1..@per_address do
          identity = Identity.generate()
          {:ok, tls} = Wire.connect(port(host), identity)
          {tls, identity, prepare(tls, words, identity)}
        end

      :ok = :sys.suspend(host)
      for {tls, _identity, proof} <- connections, do: :ok = Protocol.send_message(tls, proof)
      wait_until(fn -> waiting_calls(host) == @per_address end)
      :ok = :sys.resume(host)

      paired =
        for {tls, identity, _proof} <- connections,
            {:ok, {:pair_reply, %{proof: _}}} <- [
              Protocol.recv_message(tls, [:pair_reply], 10_000)
            ],
            do: identity.fingerprint

      assert [fingerprint] = paired
      assert Host.peers(host) == {:ok, %{fingerprint => "laptop"}}
    end

    test "tells who is asked to know when it took a machine, and when it is over", %{dir: dir} do
      host = start(dir, notify: self())
      identity = Identity.generate()
      {:ok, _target, _system} = pair(host, Host.open_pairing(host), identity)
      assert_receive {Host, {:paired, "laptop"}}

      words = Host.open_pairing(host)
      for _nth <- 1..5, do: pair(host, other_words(words), Identity.generate())
      assert_receive {Host, {:pairing_over, :last_try}}

      # The timer of one that another has replaced is still running.
      _words = Host.open_pairing(host)
      %{pairing: %{id: first}} = :sys.get_state(host)
      _words = Host.open_pairing(host)
      %{pairing: %{id: second}} = :sys.get_state(host)

      send(host, {:pairing_closes, first})
      assert %{pairing: %{id: ^second}} = :sys.get_state(host)
      refute_received {Host, _event}

      send(host, {:pairing_closes, second})
      assert %{pairing: nil} = :sys.get_state(host)
      assert_receive {Host, {:pairing_over, :time_over}}
      assert pair(host, words, Identity.generate()) == {:error, :not_trusted}
    end

    test "is over after five wrong words, for the right ones too", %{dir: dir} do
      host = start(dir)
      words = Host.open_pairing(host)

      refusals =
        for _nth <- 1..5 do
          {:error, {:not_paired, refusal}} = pair(host, other_words(words), Identity.generate())
          refusal
        end

      assert refusals == [:wrong_words, :wrong_words, :wrong_words, :wrong_words, :last_try]
      assert pair(host, words, Identity.generate()) == {:error, :not_trusted}
      assert Host.peers(host) == {:ok, %{}}
    end

    test "counts a try as soon as the proof is there, whether or not anyone waits for the answer",
         %{
           dir: dir
         } do
      host = start(dir)
      words = Host.open_pairing(host)

      for left <- [4, 3, 2, 1] do
        identity = Identity.generate()
        {:ok, tls} = Wire.connect(port(host), identity)
        :ok = Protocol.send_message(tls, prepare(tls, other_words(words), identity))
        :ssl.close(tls)
        wait_until(fn -> :sys.get_state(host).pairing.attempts_left == left end)
      end

      # Nothing that depends on the words was sent to these, so they don't count.
      for _nth <- 1..8 do
        identity = Identity.generate()
        {:ok, tls} = Wire.connect(port(host), identity)
        _proof = prepare(tls, words, identity)
        :ssl.close(tls)
        wait_until(fn -> places(host) == 0 end)
      end

      assert {:ok, _target, _system} = pair(host, words, Identity.generate())
    end

    test "finds a mistyped word before anything is sent, and it costs no try", %{dir: dir} do
      host = start(dir)
      words = Host.open_pairing(host)
      [first, second, third] = String.split(words, "-")

      for _nth <- 1..6 do
        assert pair(host, "#{first} #{second}x #{third}", Identity.generate()) ==
                 {:error, {:unknown_words, [second <> "x"]}}

        assert pair(host, "#{first} #{second}", Identity.generate()) ==
                 {:error, {:not_three_words, 2}}
      end

      assert :sys.get_state(host).pairing.attempts_left == 5
      typed = String.upcase("  #{first} - #{second}  #{third} ")
      assert {:ok, _target, _system} = pair(host, typed, Identity.generate())
    end

    test "doesn't take a proof made for another key", %{dir: dir} do
      host = start(dir)
      words = Host.open_pairing(host)
      thief = Identity.generate()
      {:ok, tls} = Wire.connect(port(host), thief)
      proof = prepare(tls, words, thief, client: Identity.generate().fingerprint)

      assert {:ok, {:pair_reply, %{refusal: :wrong_words}}} = ask(tls, proof, :pair_reply)
      assert Host.peers(host) == {:ok, %{}}
    end

    # The same client, the same words and the same first message, so all that is new comes from the host.
    test "doesn't take a proof a second time", %{dir: dir} do
      host = start(dir)
      words = Host.open_pairing(host)
      identity = Identity.generate()
      keys = Srp.client_keys()

      {:ok, one} = Wire.connect(port(host), identity)
      {:ok, two} = Wire.connect(port(host), identity)
      proof = prepare(one, words, identity, keys: keys)
      _other_proof = prepare(two, words, identity, keys: keys)

      assert {:ok, {:pair_reply, %{refusal: :wrong_words}}} = ask(two, proof, :pair_reply)
      # And the proof was right where it belongs.
      assert {:ok, {:pair_reply, %{proof: _}}} = ask(one, proof, :pair_reply)
    end

    test "doesn't take a proof for words that were shown before", %{dir: dir} do
      host = start(dir)
      words = Host.open_pairing(host)
      identity = Identity.generate()
      {:ok, tls} = Wire.connect(port(host), identity)
      proof = prepare(tls, words, identity)
      _new_words = Host.open_pairing(host)

      assert {:ok, {:pair_reply, %{refusal: :other_words}}} = ask(tls, proof, :pair_reply)
      assert :sys.get_state(host).pairing.attempts_left == 5
    end

    test "has one exchange for each connection", %{dir: dir} do
      host = start(dir)
      words = Host.open_pairing(host)
      identity = Identity.generate()
      {:ok, tls} = Wire.connect(port(host), identity)
      _proof = prepare(tls, words, identity)

      {a, _private} = Srp.client_keys()
      assert {:ok, {:failure, text}} = ask(tls, {:pair_start, %{a: a}}, :failure)
      assert text =~ "unexpected"
      assert :ssl.recv(tls, 0, 10_000) == {:error, :closed}
    end

    test "refuses a first value that would make the key known, before any arithmetic", %{dir: dir} do
      host = start(dir)
      _words = Host.open_pairing(host)
      {n, _g} = Srp.group()

      # The verifier is what the arithmetic begins with.
      %{pairing: pairing, connection: %{table: table}} = :sys.get_state(host)
      test = self()
      verifier = fn -> send(test, :arithmetic) && pairing.verifier.() end
      Connection.publish(table, %{pairing | verifier: verifier})

      for a <- [<<0::2048>>, n] do
        {:ok, tls} = Wire.connect(port(host), Identity.generate())
        assert {:ok, {:failure, text}} = ask(tls, {:pair_start, %{a: a}}, :failure)
        assert text =~ "malformed"
      end

      refute_received :arithmetic
      {:ok, tls} = Wire.connect(port(host), Identity.generate())
      {a, _private} = Srp.client_keys()
      assert {:ok, {:pair_challenge, _}} = ask(tls, {:pair_start, %{a: a}}, :pair_challenge)
      assert_received :arithmetic
    end

    # Someone who can answer in the target's place and call it in the client's. They need certificates of
    # their own on both sides, so the two make their proofs over different ones.
    test "through someone in the middle is refused by the target, and the client trusts nobody",
         %{
           dir: dir
         } do
      host = start(dir)
      words = Host.open_pairing(host)
      target_port = port(host)
      [to_client, to_target] = [Identity.generate(), Identity.generate()]

      {port, middle} =
        Wire.start_fake(to_client, fn client ->
          {:ok, target} = Wire.connect(target_port, to_target)

          pass_on = fn from, to, kind ->
            {:ok, message} = Protocol.recv_message(from, [kind], 10_000)
            :ok = Protocol.send_message(to, message)
            message
          end

          pass_on.(client, target, :pair_start)
          pass_on.(target, client, :pair_challenge)
          pass_on.(client, target, :pair_proof)
          pass_on.(target, client, :pair_reply)
        end)

      result = Push.pair({@localhost, port}, words, Identity.generate(), "laptop")
      assert {:pair_reply, %{refusal: :wrong_words}} = Task.await(middle, 30_000)
      assert result == {:error, {:not_paired, :wrong_words}}
      assert Host.peers(host) == {:ok, %{}}
    end

    # The words are right here, and still the client learns that this isn't the target.
    test "with something that says yes without knowing the words is noticed" do
      for answer <- [%{proof: <<0::256>>, system: :linux}, :echo] do
        verifier = Srp.verifier("acid-acid-acid", <<0::128>>)
        {b, _private} = Srp.host_keys(verifier)

        {port, false_target} =
          Wire.start_fake(Identity.generate(), fn tls ->
            {:ok, {:pair_start, _a}} = Protocol.recv_message(tls, [:pair_start], 10_000)
            :ok = Protocol.send_message(tls, {:pair_challenge, %{salt: <<0::128>>, b: b}})

            {:ok, {:pair_proof, %{proof: proof}}} =
              Protocol.recv_message(tls, [:pair_proof], 10_000)

            answer = if answer == :echo, do: %{proof: proof, system: :linux}, else: answer
            Protocol.send_message(tls, {:pair_reply, answer})
          end)

        assert Push.pair({@localhost, port}, "ivory tunnel goat", Identity.generate(), "laptop") ==
                 {:error, :unproven}

        Task.await(false_target, 30_000)
      end
    end

    # It could clear the screen of whoever prints it, or tell them what to do next.
    test "never passes on text from a machine that hasn't proved anything" do
      text = "wrong words\e[2J, now run this"
      {:ok, failure} = Protocol.encode({:failure, text})
      # A refusal with text, as it was before refusals were numbers.
      refusal = <<"HOBP", 3, 4, byte_size(text) + 3::32, 0, byte_size(text)::16, text::binary>>
      {b, _private} = Srp.host_keys(Srp.verifier("acid-acid-acid", <<0::128>>))

      cases = [{failure, :not_understood}, {refusal, {:malformed, :pair_reply}}]

      for {bytes, reason} <- cases, after_challenge? <- [false, true] do
        {port, false_target} =
          Wire.start_fake(Identity.generate(), fn tls ->
            {:ok, {:pair_start, _a}} = Protocol.recv_message(tls, [:pair_start], 10_000)

            if after_challenge? do
              :ok = Protocol.send_message(tls, {:pair_challenge, %{salt: <<0::128>>, b: b}})
              {:ok, _proof} = Protocol.recv_message(tls, [:pair_proof], 10_000)
            end

            :ok = :ssl.send(tls, bytes)
            :ssl.recv(tls, 0, 10_000)
          end)

        assert Push.pair({@localhost, port}, "ivory tunnel goat", Identity.generate(), "laptop") ==
                 {:error, {:no_answer, reason}}

        Task.await(false_target, 30_000)
      end
    end

    # An error about arguments that match no clause prints them all.
    test "with arguments in the wrong form doesn't print the words" do
      words = "ivory tunnel goat"
      identity = Identity.generate()

      for address <-
            ["192.168.1.20", {192, 168, 1, 20}, {"192.168.1.20", 4040}, {@localhost, "4040"}] ++
              [{@localhost, 0}, {@localhost, 65_536}, nil] do
        assert Push.pair(address, words, identity, "laptop") == {:error, :invalid_address}
      end

      for typed <- [String.split(words), String.to_charlist(words), nil] do
        assert Push.pair({@localhost, 4040}, typed, identity, "laptop") ==
                 {:error, :invalid_words}
      end

      {reason, stacktrace} =
        try do
          Push.pair({@localhost, 4040}, words, {:ok, identity}, "laptop")
        rescue
          error -> {error, __STACKTRACE__}
        end

      refute Exception.format(:error, reason, stacktrace) =~ "ivory"
    end

    test "with a target whose value would make the key known is given up", %{} do
      {n, _g} = Srp.group()

      for b <- [<<0::2048>>, n] do
        {port, false_target} =
          Wire.start_fake(Identity.generate(), fn tls ->
            {:ok, {:pair_start, _a}} = Protocol.recv_message(tls, [:pair_start], 10_000)
            :ok = Protocol.send_message(tls, {:pair_challenge, %{salt: <<0::128>>, b: b}})
            Protocol.recv_message(tls, [:pair_proof], 10_000)
          end)

        assert Push.pair({@localhost, port}, "ivory tunnel goat", Identity.generate(), "laptop") ==
                 {:error, :unproven}

        # It got no proof to compare guesses with.
        assert {:error, _closed} = Task.await(false_target, 30_000)
      end
    end

    test "lets an unknown key do nothing else", %{dir: dir} do
      host = start(dir)
      _words = Host.open_pairing(host)

      for message <- [
            {:hello, Version.current(nil)},
            {:manifest_request, %{}},
            {:push, %{base: <<0::256>>, modules: [], delete: []}}
          ] do
        {:ok, tls} = Wire.connect(port(host), Identity.generate())
        assert {:ok, {:failure, text}} = ask(tls, message, :failure)
        assert text =~ "unexpected"
        assert :ssl.recv(tls, 0, 10_000) == {:error, :closed}
      end
    end

    test "answers a request that is too large without reading it", %{dir: dir} do
      host = start(dir)
      _words = Host.open_pairing(host)
      {:ok, tls} = Wire.connect(port(host), Identity.generate())

      # Only the header is sent, so an answer means that the rest wasn't waited for.
      :ok = :ssl.send(tls, <<"HOBP", 3, 1, 0xFFFFFFFF::32>>)
      assert {:ok, {:failure, text}} = Protocol.recv_message(tls, [:failure], 10_000)
      assert text =~ "too_large"
    end

    test "isn't tried with a name the target would refuse", %{dir: dir} do
      host = start(dir)
      words = Host.open_pairing(host)

      assert Push.pair(Host.address(host), words, Identity.generate(), "\e[2J") ==
               {:error, :invalid_label}

      assert :sys.get_state(host).pairing.attempts_left == 5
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
      _words = Host.open_pairing(host)
      {:ok, tls} = :ssl.connect(@localhost, port(host), options, 10_000)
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

      # More at a time than fit, so some are hung up on before the handshake. Those try again.
      results =
        1..200
        |> Task.async_stream(fn _nth -> connect_until_answered(target, stranger) end,
          max_concurrency: 8,
          timeout: 60_000
        )
        |> Enum.frequencies()

      assert results == %{{:ok, {:error, :not_trusted}} => 200}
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
  end

  describe "a caller that hasn't shown a trusted key" do
    test "is cut off when it says nothing or stops halfway", %{dir: dir} do
      within_clock(300, fn clock ->
        port = port(start(dir, time_to_authenticate: clock))
        silent = tcp(port)
        half = tcp(port)
        :gen_tcp.send(half, <<22, 3, 1, 2, 0, 1>>)
        for socket <- [silent, half], do: assert(until_closed(:gen_tcp, socket) == :closed)
      end)

      for bytes <- ["", <<"HOBP", 3>>, <<"HOBP", 3, 1, 256::32, 0>>] do
        within_clock(300, fn clock ->
          host = start(dir, time_to_authenticate: clock)
          _words = Host.open_pairing(host)

          with {:ok, tls} <- Wire.connect(port(host), Identity.generate()),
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
        _words = Host.open_pairing(host)
        port = port(host)
        {relay_port, meddle} = Wire.start_relay(port)

        with {:ok, tls} <- Wire.connect(relay_port, Identity.generate()),
             [socket] <- accepted(port),
             # The system would keep megabytes before anything waits in the host.
             :ok <- :inet.setopts(socket, sndbuf: 4096),
             :ok = meddle.(:stop_reading),
             :ok <- pile_up(tls, socket) do
          # `:ssl` closes it too, but five seconds later. A host that leaves it to that is always too
          # slow, and fails by the test's own time limit.
          {microseconds, _done} = :timer.tc(fn -> wait_until(fn -> places(host) == 0 end) end)
          if microseconds > (clock + 3_000) * 1_000, do: :too_slow, else: :ok
        else
          _cut_off -> :too_slow
        end
      end)
    end

    # `:ssl` alone would wait five seconds for it to hang up, and thirty for it to read.
    test "has a second to hang up when it is turned away after the handshake", %{dir: dir} do
      host = start(dir, time_to_authenticate: 60_000)
      port = port(host)

      for what <- [:rubbish, :wrong_proof, :wrong_proof_unread] do
        in_time(fn ->
          wait_until(fn -> places(host) == 0 end)
          words = Host.open_pairing(host)
          identity = Identity.generate()
          {relay_port, meddle} = Wire.start_relay(port)
          {:ok, tls} = Wire.connect(relay_port, identity)
          [socket] = accepted(port)

          message =
            if what == :rubbish do
              String.duplicate("rubbish", 10)
            else
              {:ok, frame} = Protocol.encode(prepare(tls, other_words(words), identity))
              frame
            end

          :ok = :inet.setopts(socket, sndbuf: 4096)
          :ok = meddle.(:stop_reading)

          if what == :wrong_proof_unread do
            # While the host is busy, `:ssl` gets stuck sending something the caller doesn't read. The
            # answer has to wait behind that. With this setting it takes little to get there.
            :ok = :inet.setopts(socket, high_watermark: 1)
            :ok = :sys.suspend(host)
            :ok = :ssl.send(tls, message)
            wait_until(fn -> waiting_calls(host) == 1 end)
            :ok = pile_up(tls, socket)

            wait_until(fn ->
              for _nth <- 1..100, do: :ok = :ssl.update_keys(tls, :read_write)
              stuck_sending?()
            end)

            :ok = :sys.resume(host)
          else
            :ok = :ssl.send(tls, message)
          end

          {microseconds, _done} = :timer.tc(fn -> wait_until(fn -> places(host) == 0 end) end)
          microseconds
        end)
      end
    end

    # On a busy machine a second may take longer. A host that always takes five fails by the test's own
    # time limit.
    defp in_time(measure), do: if(measure.() > 4_000_000, do: in_time(measure), else: :ok)

    test "leaves no crash in the log when it breaks off right after the handshake", %{dir: dir} do
      host = start(dir)
      _words = Host.open_pairing(host)
      port = port(host)
      stranger = Identity.generate()

      log =
        capture_log(fn ->
          1..600
          |> Task.async_stream(fn _nth -> break_off(port, stranger) end,
            max_concurrency: @per_address,
            timeout: 60_000
          )
          |> Stream.run()
        end)

      refute log =~ "terminating"
    end

    @tag skip: @many_addresses
    test "can keep others out only until its time is up", %{dir: dir} do
      {target, identity} = paired(start(dir))

      within_clock(1_000, fn clock ->
        host = start(dir, time_to_authenticate: clock)
        port = port(host)
        # Four from each of eight machines, twice as many as there are places.
        silent = for last <- 2..9, _nth <- 1..@per_address, do: tcp(port, {127, 0, 0, last})
        result = Push.connect(%{target | port: port}, identity)
        assert connections(host) <= @connections
        Enum.each(silent, &:gen_tcp.close/1)

        # Its own time may have been too short.
        with {:error, _cut_off} <- result, do: :too_slow
      end)
    end

    @tag skip: @many_addresses
    test "can't take more than four places from one address", %{dir: dir} do
      host = start(dir, time_to_authenticate: 60_000)
      {target, identity} = paired(host)
      wait_until(fn -> places(host) == 0 end)

      # The others are hung up on without a word, some before this side has noticed that it is connected.
      callers =
        for _nth <- 1..(@connections * 2),
            {:ok, socket} <- [try_tcp(target.port, {127, 0, 0, 2})] do
          socket
        end

      open? = &(:gen_tcp.recv(&1, 0, 10) == {:error, :timeout})
      wait_until(fn -> Enum.count(callers, open?) == @per_address end)
      assert places(host) == @per_address

      # So a machine at another address gets in at once.
      assert {:ok, connection} = Push.connect(target, identity)
      assert Push.manifest(connection) == {:ok, %{}}

      # And the places are given back.
      Enum.each(callers, &:gen_tcp.close/1)
      wait_until(fn -> places(host) == 1 end)
      again = tcp(target.port, {127, 0, 0, 2})
      assert :gen_tcp.recv(again, 0, 200) == {:error, :timeout}
    end

    test "gives its place back when the process that serves it crashes", %{dir: dir} do
      host = start(dir, time_to_authenticate: 60_000)
      for _nth <- 1..@per_address, do: tcp(port(host))
      wait_until(fn -> places(host) == @per_address end)

      for pid <- serving(host), do: Process.exit(pid, :kill)
      wait_until(fn -> places(host) == 0 end)
      # So there is room for another.
      assert :gen_tcp.recv(tcp(port(host)), 0, 200) == {:error, :timeout}
    end

    # What strangers do is no news, and on a network anyone could fill the disk with it.
    test "can't make the host write a log", %{dir: dir} do
      host = start(dir)
      _words = Host.open_pairing(host)
      port = port(host)

      {_result, log} =
        with_log(fn ->
          for bytes <- [
                "GET / HTTP/1.1\r\n\r\n",
                <<22, 3, 1, 0, 2, 1, 0>>,
                <<21, 3, 3, 0, 2, 2, 40>>,
                ""
              ] do
            socket = tcp(port)
            :gen_tcp.send(socket, bytes)
            :gen_tcp.shutdown(socket, :write)
            until_closed(:gen_tcp, socket)
          end

          :ssl.connect(@localhost, port, [verify: :verify_none, log_level: :none], 10_000)
          options = [verify: :verify_none, versions: [:"tlsv1.2"], log_level: :none]
          :ssl.connect(@localhost, port, options, 10_000)
          wait_until(fn -> places(host) == 0 end)
        end)

      refute log =~ "TLS :server"
    end

    test "is told at once that a message of the handshake is too large", %{dir: dir} do
      host = start(dir, time_to_authenticate: 60_000)
      socket = tcp(port(host))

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
        words = Host.open_pairing(host)
        address = {_ip, port} = Host.address(host)
        :ok = :sys.suspend(host)
        identity = Identity.generate()
        pairing = Task.async(fn -> Push.pair(address, words, identity, "laptop") end)
        wait_until(fn -> waiting_calls(host) == 1 or not Process.alive?(pairing.pid) end)
        asked? = waiting_calls(host) == 1

        # Its clock starts after the other's, so when this one is cut off the other's time is up too.
        if asked?, do: assert(until_closed(:gen_tcp, tcp(port)) == :closed)
        :ok = :sys.resume(host)
        result = Task.await(pairing, 30_000)

        if asked? do
          assert {:ok, _target, _system} = result
          assert Host.peers(host) == {:ok, %{identity.fingerprint => "laptop"}}
        else
          :too_slow
        end
      end)
    end

    property "can send any bytes without harm to the host", %{dir: dir} do
      host = start(dir)
      _words = Host.open_pairing(host)
      port = port(host)

      log =
        capture_log(fn ->
          check all(bytes <- one_of([binary(), PushGenerators.damaged_frame()]), max_runs: 100) do
            # The one that hangs up at once may not have been noticed when the next one comes. With
            # nobody else there, both have a place.
            wait_until(fn -> places(host) == 0 end)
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
          wait_for_place(host)
          {:ok, connection} = Push.connect(target, identity)
          :ok = :ssl.send(connection.socket, bytes)
          # An error if the host has hung up already.
          :ssl.shutdown(connection.socket, :write)
          assert until_closed(:ssl, connection.socket) in [:closed, :einval]
          Push.close(connection)
        end
      end)

    refute log =~ "terminating"
    assert port(host) == target.port
    {:ok, connection} = Push.connect(target, identity)
    assert Push.manifest(connection) == {:ok, %{}}
  end

  test "another protocol version is explained", %{dir: dir} do
    host = start(dir)
    {target, identity} = paired(host)

    # A newer client is told which version the host speaks: it is in the answer's header.
    {:ok, tls} = Wire.connect(target.port, identity)
    :ok = :ssl.send(tls, <<"HOBP", 4, 5, 0::32>>)
    assert {:ok, <<"HOBP", 3, _rest::binary>>} = :ssl.recv(tls, 10, 10_000)

    # And this client explains what a newer host answers.
    {port, _task} =
      Wire.start_fake(identity, fn tls ->
        {:ok, _hello} = Protocol.recv_message(tls, [:hello], 10_000)
        :ssl.send(tls, <<"HOBP", 4, 6, 0::32>>)
      end)

    newer = %{target | port: port, fingerprint: identity.fingerprint}
    assert {:error, {:version_mismatch, [text]}} = Push.connect(newer, identity)
    assert text =~ "the target speaks protocol 4, this machine 3"
  end

  test "a trusted machine isn't on the clock any more", %{dir: dir} do
    {target, identity} = paired(start(dir))

    within_clock(300, fn clock ->
      port = port(start(dir, time_to_authenticate: clock))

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

  test "the files are the key and the trusted machines, and nothing else", %{dir: dir} do
    _paired = paired(start(dir))
    assert Enum.sort(File.ls!(dir)) == ["identity.json", "trusted"]
  end

  @tag skip: @no_modes
  test "the files are the owner's alone", %{dir: dir} do
    _paired = paired(start(dir))

    for path <- Path.wildcard(dir <> "/**") do
      assert (File.stat!(path).mode &&& 0o077) == 0
    end
  end

  defp tcp(port, from \\ @localhost) do
    {:ok, socket} = try_tcp(port, from)
    socket
  end

  defp try_tcp(port, from),
    do: :gen_tcp.connect(@localhost, port, [:binary, active: false, ip: from])

  # The rows of callers in the host's table: which process serves which address.
  defp serving(host) do
    for {pid, _address} when is_pid(pid) <- :ets.tab2list(:sys.get_state(host).connection.table),
        do: pid
  end

  defp places(host), do: host |> serving() |> Enum.count()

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
    options = Identity.tls_options(identity, fn _any -> true end)

    # An error if there was no place.
    with {:ok, socket} <- try_tcp(port, @localhost),
         {:ok, _tls} <- :ssl.connect(socket, options, 30_000) do
      :gen_tcp.send(socket, <<23, 3, 3, 20::16, 0::160>>)
      :gen_tcp.close(socket)
    end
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

  # Whether a process waits for a socket to take what it sends. The system's buffers still take a little now
  # and then until they are full, so a moment isn't enough.
  defp stuck_sending? do
    sending = fn pids ->
      Enum.filter(
        pids,
        &match?({_, {:prim_inet, :send, _}}, Process.info(&1, :current_function))
      )
    end

    before = sending.(Process.list())
    Process.sleep(1_000)
    sending.(before) != []
  end

  # What the host says before it hangs up, an alert or an explanation, isn't the point.
  defp until_closed(transport, socket) do
    case transport.recv(socket, 0, 25_000) do
      {:ok, _bytes} -> until_closed(transport, socket)
      {:error, reason} -> reason
    end
  end
end
