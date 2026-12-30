defmodule HobDev.PushTest do
  # The host runs in a second BEAM, which these tests start, and the client in this one.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias HobDev.{Host, Push}
  alias HobDev.Host.Loader
  alias HobDev.Push.{Identity, Manifest, Protocol, Version}
  alias HobDev.TestSupport.{BeamFixture, Files, Target, Wire}

  @moduletag :capture_log

  setup_all do
    %{vm: Target.start_vm()}
  end

  setup %{vm: vm} do
    host = Target.start_host(vm)
    {target, identity} = Target.pair(vm, host)

    %{
      host: host,
      target: target,
      identity: identity,
      connection: Target.connect({target, identity})
    }
  end

  # What this file rests on: two operating system processes, and no Erlang distribution, which would
  # listen on every network.
  test "the other BEAM is another process and neither is a node", %{vm: vm} do
    refute Target.call(vm, System, :pid, []) == System.pid()
    refute Target.call(vm, Node, :alive?, [])
    refute Node.alive?()
  end

  describe "a push" do
    test "gives a running process new code and leaves its state", %{vm: vm} = context do
      name = BeamFixture.unique_name("Counter")
      first = BeamFixture.modules([BeamFixture.counter(name, :first)])
      second = BeamFixture.modules([BeamFixture.counter(name, :second)])

      assert Push.push(context.connection, first) == {:ok, %{loaded: [name], deleted: []}}

      {:ok, counter} = Target.call(vm, GenServer, :start, [String.to_atom(name), 0])
      for count <- 1..3, do: assert(Target.call(vm, GenServer, :call, [counter, :add]) == count)
      assert Target.call(vm, GenServer, :call, [counter, :read]) == {:first, 3}

      assert Push.push(context.connection, second) == {:ok, %{loaded: [name], deleted: []}}
      assert Target.call(vm, GenServer, :call, [counter, :read]) == {:second, 3}
    end

    test "sends what changed, deletes what is gone, and then has nothing to do", context do
      %{vm: vm, connection: connection} = context
      [same, changed, gone, new] = for _nth <- 1..4, do: BeamFixture.unique_name("Set")

      before =
        BeamFixture.modules(for name <- [same, changed, gone], do: BeamFixture.value(name, 1))

      later =
        BeamFixture.modules([
          BeamFixture.value(same, 1),
          BeamFixture.value(changed, 2),
          BeamFixture.value(new, 2)
        ])

      assert {:ok, %{loaded: loaded, deleted: []}} = Push.push(connection, before)
      assert Enum.sort(loaded) == Enum.sort([same, changed, gone])

      assert {:ok, %{loaded: loaded, deleted: [^gone]}} = Push.push(connection, later)
      assert Enum.sort(loaded) == Enum.sort([changed, new])

      assert {Target.value(vm, same), Target.value(vm, changed), Target.value(vm, new)} ==
               {1, 2, 2}

      refute Target.loaded?(vm, gone)
      assert Push.manifest(connection) == {:ok, Manifest.hashes(later)}
      assert Push.push(connection, later) == {:ok, %{loaded: [], deleted: []}}
    end

    # The files, the wire and the VM together, over many steps.
    property "of any set of modules leaves exactly those running", %{vm: vm} = context do
      names = for _nth <- 1..3, do: BeamFixture.unique_name("Any")

      compiled =
        for name <- names, value <- 1..3, into: %{} do
          {{name, value}, BeamFixture.modules([BeamFixture.value(name, value)])}
        end

      check all(
              sets <-
                list_of(list_of({member_of(names), integer(1..3)}, max_length: 3), length: 4),
              max_runs: 20
            ) do
        for set <- Enum.map(sets, &Map.new/1) do
          modules = for {name, value} <- set, into: %{}, do: {name, compiled[{name, value}][name]}

          assert {:ok, _summary} = Push.push(context.connection, modules)
          assert Push.manifest(context.connection) == {:ok, Manifest.hashes(modules)}

          for name <- names do
            if value = set[name],
              do: assert(Target.value(vm, name) == value),
              else: refute(Target.loaded?(vm, name))
          end
        end
      end
    end

    test "from a build directory runs on the target", %{vm: vm} = context do
      ebin = Path.join([Files.temp_dir(), "lib", "my_app", "ebin"])
      File.mkdir_p!(ebin)
      {name, beam} = BeamFixture.compile(BeamFixture.value(BeamFixture.unique_name("Built"), 7))
      File.write!(Path.join(ebin, name <> ".beam"), beam)
      File.write!(Path.join(ebin, "my_app.app"), "{application, my_app, []}.")

      {:ok, modules} = Manifest.from_build(Path.expand("../../..", ebin), :my_app)
      assert {:ok, %{loaded: [^name]}} = Push.push(context.connection, modules)
      assert Target.value(vm, name) == 7
    end
  end

  describe "a connection" do
    test "with a key the target doesn't know is refused", %{vm: vm} = context do
      modules = BeamFixture.modules([BeamFixture.value(BeamFixture.unique_name("Wrong"), 1)])
      stranger = Identity.generate()

      assert Push.connect(context.target, stranger) == {:error, :not_trusted}

      # Pushing without asking whether it is connected gets no further.
      {:ok, tls} = Wire.connect(context.target.port, stranger)
      sent = Enum.map(modules, fn {name, entry} -> BeamFixture.sent({name, entry.beam}) end)
      Protocol.send_message(tls, {:push, %{modules: sent, delete: []}})
      assert {:error, {:tls_alert, {:unknown_ca, _text}}} = :ssl.recv(tls, 0, 30_000)

      refute Target.loaded?(vm, hd(Map.keys(modules)))
      assert Push.manifest(context.connection) == {:ok, %{}}
    end

    test "changed or cut off on the way loads nothing", %{vm: vm} = context do
      name = BeamFixture.unique_name("Meddled")

      {:ok, _summary} =
        Push.push(context.connection, BeamFixture.modules([BeamFixture.value(name, 1)]))

      modules = BeamFixture.modules([BeamFixture.value(name, 2)])

      for how <- [:flip, {:cut, 700}, {:cut, 3}] do
        {port, meddle} = Wire.start_relay(context.target.port)
        connection = Target.connect({%{context.target | port: port}, context.identity})
        # The relay passes on everything so far, the question before the push included.
        assert {:ok, _manifest} = Push.manifest(connection)
        push = push_after(connection, modules, fn -> meddle.(how) end)

        assert {:error, {:no_answer, _reason}} = push
        assert Target.value(vm, name) == 1
        assert {:ok, %{^name => hash}} = Push.manifest(context.connection)
        refute hash == modules[name].hash
      end

      assert {:ok, %{loaded: [^name]}} = Push.push(context.connection, modules)
      assert Target.value(vm, name) == 2
    end

    test "to a target with another native library explains the difference", context do
      native = %{version: "0.1.0", variant: "inspect", sources: "aaaa"}
      host = Target.start_host(context.vm, native: native)
      {target, identity} = Target.pair(context.vm, host)

      assert {:ok, _connection} = Push.connect(target, identity, native)

      assert {:error, {:version_mismatch, [text]}} =
               Push.connect(target, identity, %{native | sources: "bbbb"})

      assert text =~ "the target has aaaa, this machine bbbb"
      assert text =~ "build it again on the target"
    end

    test "with another OTP release is told so, and its push isn't read", %{vm: vm} = context do
      {name, beam} = BeamFixture.compile(BeamFixture.value(BeamFixture.unique_name("Otp"), 1))
      {:ok, tls} = Wire.connect(context.target.port, context.identity)

      :ok = Protocol.send_message(tls, {:hello, %{Version.current(nil) | otp: "17"}})

      Protocol.send_message(
        tls,
        {:push, %{modules: [BeamFixture.sent({name, beam})], delete: []}}
      )

      assert {:ok, {:hello_reply, %{accepted?: false, texts: [text]}}} =
               Protocol.recv_message(tls, [:hello_reply], 30_000)

      assert text =~ "this machine 17"
      assert {:error, _closed} = :ssl.recv(tls, 0, 30_000)
      refute Target.loaded?(vm, name)
    end

    test "has to say its versions first", context do
      {:ok, tls} = Wire.connect(context.target.port, context.identity)
      :ok = Protocol.send_message(tls, {:manifest_request, %{}})
      assert {:ok, {:failure, text}} = Protocol.recv_message(tls, [:failure], 30_000)
      assert text =~ "unexpected"
    end
  end

  # A push is all or nothing. In each case the first module is fine, and must not be loaded.
  describe "nothing of a push is loaded" do
    setup %{vm: vm} do
      {name, _beam} =
        good = BeamFixture.compile(BeamFixture.value(BeamFixture.unique_name("Good"), 1))

      on_exit(fn -> refute Target.loaded?(vm, name) end)
      %{good: BeamFixture.sent(good)}
    end

    defp refused(context, more, delete \\ []) do
      push = {:push, %{modules: [context.good | more], delete: delete}}
      :ok = Protocol.send_message(context.connection.socket, push)
      answers = [:push_refused, :push_reply]
      {:ok, reply} = Protocol.recv_message(context.connection.socket, answers, 60_000)
      assert {:push_refused, problems} = reply
      assert Push.manifest(context.connection) == {:ok, %{}}
      problems
    end

    test "when a module isn't what was announced", context do
      {name, beam} = BeamFixture.compile(BeamFixture.value(BeamFixture.unique_name("Bad"), 1))
      damaged = %{BeamFixture.sent({name, beam}) | sha256: :crypto.hash(:sha256, "other")}

      assert [{^name, text}] = refused(context, [damaged])
      assert text =~ "SHA-256"
    end

    test "when a module has another name inside", context do
      {name, beam} = BeamFixture.compile(BeamFixture.value(BeamFixture.unique_name("Inside"), 1))
      other = BeamFixture.unique_name("Outside")

      assert [{^other, text}] = refused(context, [BeamFixture.sent({other, beam})])
      assert text =~ name
    end

    test "when something isn't a module, or only looks like one", context do
      {name, beam} = BeamFixture.compile(BeamFixture.value(BeamFixture.unique_name("Broken"), 1))
      assert [{^name, text}] = refused(context, [BeamFixture.sent({name, "text"})])
      assert text =~ "isn't a compiled module"

      # Whole on the outside, so that only the VM's loader notices.
      {:ok, _module, chunks} = :beam_lib.all_chunks(beam)
      {:ok, beam} = :beam_lib.build_module(List.keystore(chunks, ~c"Code", 0, {~c"Code", "x"}))
      assert [{^name, text}] = refused(context, [BeamFixture.sent({name, beam})])
      assert text =~ "badfile"
    end

    test "when a module is there twice, or both sent and deleted", context do
      name = context.good.name
      assert [{^name, text}] = refused(context, [context.good])
      assert text =~ "more than once"
      assert [{^name, _text}] = refused(context, [], [name])
    end

    test "when it would replace a module of Erlang, Elixir or the host", context do
      # `httpc` isn't loaded, and no application has been started that would.
      modules = [:lists, :erlang, :ssl, :httpc, Enum, GenServer, Host, Loader, Push]
      sent = for module <- modules, do: BeamFixture.sent(BeamFixture.compile_empty(module))
      expected = Enum.map(modules, &Atom.to_string/1)

      assert Enum.map(refused(context, sent), &elem(&1, 0)) == expected
    end

    test "when it would delete a module no push put there", context do
      unknown = BeamFixture.unique_name("Unknown")
      names = ["Elixir.Enum", "Elixir.HobDev.Host", "lists", unknown]

      assert Enum.map(refused(context, [], names), &elem(&1, 0)) == names
      assert Target.loaded?(context.vm, "Elixir.HobDev.Host")
    end
  end

  test "a process in old code isn't killed: the push is refused until it ends",
       %{vm: vm} = context do
    [looping, other] = for _nth <- 1..2, do: BeamFixture.unique_name("Loop")

    [first, second, third] =
      for value <- 1..3 do
        BeamFixture.modules([
          BeamFixture.looping(looping, value),
          BeamFixture.value(other, value)
        ])
      end

    {:ok, _summary} = Push.push(context.connection, first)
    process = Target.call(vm, :erlang, :spawn, [String.to_atom(looping), :loop, []])

    # The VM keeps the old version next to the new one, so this is still possible.
    assert {:ok, _summary} = Push.push(context.connection, second)

    assert {:error, {:refused, [{^looping, text}]}} = Push.push(context.connection, third)
    assert text =~ "still runs the version before"
    assert Target.call(vm, Process, :alive?, [process])
    assert {Target.value(vm, looping), Target.value(vm, other)} == {2, 2}
    assert Push.manifest(context.connection) == {:ok, Manifest.hashes(second)}

    # Nor can it be deleted from under the process.
    assert {:error, {:refused, [{^looping, _text}]}} = Push.push(context.connection, %{})

    Target.call(vm, Process, :exit, [process, :kill])
    assert {:ok, _summary} = Push.push(context.connection, third)
    assert {Target.value(vm, looping), Target.value(vm, other)} == {3, 3}
  end

  describe "a module with native code or an @on_load function" do
    test "keeps its old version when it calls native code, and the rest is loaded", context do
      %{vm: vm, connection: connection} = context
      [native, other] = for _nth <- 1..2, do: BeamFixture.unique_name("Native")

      [first, second] =
        for value <- 1..2 do
          BeamFixture.modules([
            BeamFixture.native(native, value),
            BeamFixture.value(other, value)
          ])
        end

      # The target doesn't have it yet, so nothing is replaced.
      assert {:ok, %{loaded: [_native, _other]}} = Push.push(connection, first)

      assert {:error, {:incomplete, %{loaded: [^other]}, [{^native, text}]}} =
               Push.push(connection, second)

      assert text =~ "restart the target"
      assert {Target.value(vm, native), Target.value(vm, other)} == {1, 2}

      # It isn't taken for done: the next push tries again.
      assert {:error, {:incomplete, %{loaded: []}, [{^native, _text}]}} =
               Push.push(connection, second)
    end

    test "is loaded if the function succeeds, and reported if it doesn't", context do
      %{vm: vm, connection: connection} = context
      [works, fails, other] = for _nth <- 1..3, do: BeamFixture.unique_name("OnLoad")

      modules =
        BeamFixture.modules([
          BeamFixture.on_load(works, :ok),
          BeamFixture.on_load(fails, {:error, :no_library}),
          BeamFixture.value(other, 1)
        ])

      assert {:error, {:incomplete, %{loaded: loaded}, [{^fails, text}]}} =
               Push.push(connection, modules)

      assert Enum.sort(loaded) == Enum.sort([works, other])
      assert text =~ "@on_load"
      assert {Target.value(vm, works), Target.value(vm, other)} == {:loaded, 1}
      refute Target.loaded?(vm, fails)
      assert Push.manifest(connection) == {:ok, Manifest.hashes(Map.delete(modules, fails))}
    end
  end

  # The VM stops when its table of atoms is full, and everything running in it is lost.
  test "a push with more atoms than the VM has room for is refused" do
    vm = Target.start_vm(["+t", "40000"])
    connection = Target.connect(Target.pair(vm, Target.start_host(vm)))
    name = BeamFixture.unique_name("Atoms")

    # As text here, so that this VM doesn't get them either.
    modules = BeamFixture.modules([BeamFixture.value(name, 1)])
    many = with_more_atoms(modules[name], 30_000)

    assert {:error, {:refused, [{^name, text}]}} = Push.push(connection, %{name => many})
    assert text =~ ~r/may add 300\d\d atoms/
    assert Target.call(vm, :erlang, :system_info, [:atom_count]) < 40_000

    assert {:ok, %{loaded: [^name]}} = Push.push(connection, modules)
  end

  test "what a target says it loaded is compared, not believed", context do
    name = BeamFixture.unique_name("Believed")
    modules = BeamFixture.modules([BeamFixture.value(name, 1)])

    for {reply, problem} <- [
          {%{loaded: [{name, <<0::128>>}], deleted: [], not_loaded: []}, "runs other code"},
          {%{loaded: [], deleted: [], not_loaded: []}, "didn't say"}
        ] do
      connection = fake_target(context.identity, {:push_reply, reply})

      assert {:error, {:incomplete, %{loaded: []}, [{^name, text}]}} =
               Push.push(connection, modules)

      assert text =~ problem
    end
  end

  test "a target that hangs up before it answers a push leaves the result open", context do
    modules = BeamFixture.modules([BeamFixture.value(BeamFixture.unique_name("Open"), 1)])
    connection = fake_target(context.identity, nil)

    assert {:error, {:no_answer, _reason}} = Push.push(connection, modules)
    # A late answer can't be taken for the next one's.
    assert {:error, {:no_answer, :closed}} = Push.manifest(connection)
  end

  # Answers as a target does up to the push, and then says `reply`, or nothing.
  defp fake_target(identity, reply) do
    {port, _task} =
      Wire.start_fake(identity, fn tls ->
        {:ok, _hello} = Protocol.recv_message(tls, [:hello], 30_000)
        :ok = Protocol.send_message(tls, {:hello_reply, %{accepted?: true, texts: []}})
        {:ok, _request} = Protocol.recv_message(tls, [:manifest_request], 30_000)
        :ok = Protocol.send_message(tls, {:manifest, %{}})
        {:ok, _push} = Protocol.recv_message(tls, [:push], 30_000)
        if reply, do: Protocol.send_message(tls, reply)
        :ssl.close(tls)
      end)

    target = %{address: {127, 0, 0, 1}, port: port, fingerprint: identity.fingerprint}
    Target.connect({target, identity})
  end

  # `push/2` asks what the target has before it sends anything, and only the push is to be hit.
  defp push_after(connection, modules, meddle) do
    sent = for {name, entry} <- modules, do: BeamFixture.sent({name, entry.beam})
    meddle.()

    with :ok <- Protocol.send_message(connection.socket, {:push, %{modules: sent, delete: []}}),
         {:ok, reply} <-
           Protocol.recv_message(
             connection.socket,
             [:push_reply, :push_refused, :failure],
             60_000
           ) do
      {:ok, reply}
    else
      {:error, reason} -> {:error, {:no_answer, reason}}
    end
  end

  defp with_more_atoms(%{beam: beam} = entry, count) do
    {:ok, _module, chunks} = :beam_lib.all_chunks(beam)
    {_id, <<number::signed-32, table::binary>>} = List.keyfind(chunks, ~c"AtU8", 0)

    more =
      for nth <- 1..count, into: <<>> do
        atom = "a" <> String.pad_leading("#{nth}", 7, "0")
        # Eight bytes long, as OTP 28 and later write it.
        <<8::4, 0::4, atom::binary>>
      end

    atoms = {~c"AtU8", <<number - count::signed-32, table::binary, more::binary>>}
    {:ok, beam} = :beam_lib.build_module(List.keystore(chunks, ~c"AtU8", 0, atoms))
    %{entry | beam: beam, hash: :crypto.hash(:sha256, beam)}
  end
end
