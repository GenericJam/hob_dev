defmodule HobDev.PushTest do
  # The host runs in a second BEAM, which these tests start, and the client in this one.
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias HobDev.{Host, Push}
  alias HobDev.Host.Loader
  alias HobDev.Push.{Build, Identity, Manifest, Protocol, Version}
  alias HobDev.TestSupport.{BeamFixture, Files, Probe, Target, Wire}

  @moduletag :capture_log

  setup_all do
    %{vm: Target.start_vm()}
  end

  setup %{vm: vm} do
    host = Target.start_host(vm)
    {target, identity} = Target.pair(vm, host)

    connection = Target.connect({target, identity})
    # Modules stay in the VM when a host stops, so those of the test before are still here.
    assert {:ok, _summary} = Push.push(connection, %{})

    %{host: host, target: target, identity: identity, connection: connection}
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

      assert Push.push(context.connection, first) ==
               {:ok, %{loaded: [name], deleted: [], left: []}}

      {:ok, counter} = Target.call(vm, GenServer, :start, [String.to_atom(name), 0])
      for count <- 1..3, do: assert(Target.call(vm, GenServer, :call, [counter, :add]) == count)
      assert Target.call(vm, GenServer, :call, [counter, :read]) == {:first, 3}

      assert Push.push(context.connection, second) ==
               {:ok, %{loaded: [name], deleted: [], left: []}}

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
      assert Push.push(connection, later) == {:ok, %{loaded: [], deleted: [], left: []}}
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
  end

  describe "modules of the app's own build" do
    setup do
      dir = Path.join(Files.temp_dir(), "ebin")
      File.mkdir_p!(dir)
      %{dir: dir}
    end

    defp build_app(vm, dir, sources) do
      for source <- sources,
          {name, beam} = BeamFixture.compile(source),
          do: File.write!(Path.join(dir, name <> ".beam"), beam)

      true = Target.call(vm, :code, :add_patha, [String.to_charlist(dir)])
    end

    defp connect_to_app(vm, dir) do
      build = %Build{app: "my_app", dirs: %{"my_app" => dir}}
      {target, identity} = Target.pair(vm, Target.start_host(vm, build: build))
      {:ok, connection} = Push.connect(target, identity, build)
      connection
    end

    defp values(names, value),
      do: BeamFixture.modules(Enum.map(names, &BeamFixture.value(&1, value)))

    test "aren't sent if they are the same, and are replaced if not", %{vm: vm, dir: dir} do
      [same, changed] = for _nth <- 1..2, do: BeamFixture.unique_name("Own")
      build_app(vm, dir, for(name <- [same, changed], do: BeamFixture.value(name, 1)))
      connection = connect_to_app(vm, dir)
      assert connection.apps == ["my_app"]
      nothing = {:ok, %{loaded: [], deleted: [], left: []}}
      assert Push.push(connection, values([same, changed], 1)) == nothing

      for value <- [2, 1] do
        modules = Map.merge(values([same], 1), values([changed], value))

        assert Push.push(connection, modules) ==
                 {:ok, %{loaded: [changed], deleted: [], left: []}}

        assert {Target.value(vm, same), Target.value(vm, changed)} == {1, value}
        assert Push.push(connection, modules) == nothing
      end
    end

    # The VM would load it from its file at the first call.
    test "are those the host started with, whatever is compiled later", %{vm: vm, dir: dir} do
      name = BeamFixture.unique_name("Later")
      build_app(vm, dir, [BeamFixture.value(name, 1)])
      connection = connect_to_app(vm, dir)
      build_app(vm, dir, [BeamFixture.value(name, 2)])

      assert Push.push(connection, values([name], 1)) ==
               {:ok, %{loaded: [], deleted: [], left: []}}

      assert Target.value(vm, name) == 1
    end

    test "are sent if the VM ran something else than the file when the host started", context do
      %{vm: vm, dir: dir} = context
      name = BeamFixture.unique_name("Stale")
      build_app(vm, dir, [BeamFixture.value(name, 1)])
      assert Target.call(vm, String.to_atom(name), :value, []) == 1
      build_app(vm, dir, [BeamFixture.value(name, 2)])
      connection = connect_to_app(vm, dir)

      assert {:ok, %{loaded: [^name]}} = Push.push(connection, values([name], 2))
      assert Target.value(vm, name) == 2
    end

    # The VM doesn't have such a module, so it doesn't run what is here.
    test "are sent if their @on_load function failed there, and why is said", context do
      %{vm: vm, dir: dir} = context
      name = BeamFixture.unique_name("Unloaded")
      source = BeamFixture.on_load(name, {:error, :no_library})
      build_app(vm, dir, [source])
      connection = connect_to_app(vm, dir)
      refute Target.loaded?(vm, name)

      assert {:error, {:incomplete, %{loaded: []}, [{^name, text}]}} =
               Push.push(connection, BeamFixture.modules([source]))

      assert text =~ "@on_load function failed"

      # Once it can be loaded, it is.
      right = BeamFixture.modules([BeamFixture.on_load(name, :ok)])
      assert {:ok, %{loaded: [^name]}} = Push.push(connection, right)
      assert Target.value(vm, name) == :loaded
    end

    test "are left if they are gone here, also when a push has replaced them", context do
      %{vm: vm, dir: dir} = context
      name = BeamFixture.unique_name("Left")
      build_app(vm, dir, [BeamFixture.value(name, 1)])
      connection = connect_to_app(vm, dir)
      left = {:ok, %{loaded: [], deleted: [], left: [name]}}
      assert Push.push(connection, %{}) == left
      assert {:ok, %{loaded: [^name]}} = Push.push(connection, values([name], 2))
      assert Push.push(connection, %{}) == left
      assert Target.value(vm, name) == 2

      # A client that asks for it all the same.
      {:ok, manifest} = Push.manifest(connection)
      :ok = Protocol.send_message(connection.socket, push_of([], [name], manifest))

      assert {:ok, {:push_refused, [{^name, text}]}} =
               Protocol.recv_message(connection.socket, [:push_refused, :push_reply], 30_000)

      assert text =~ "in the target's own build"
    end

    test "don't open the way to any other module", %{vm: vm, dir: dir} do
      connection = connect_to_app(vm, dir)

      # The last is one of a dependency that isn't given as a path.
      for module <- [:lists, :ssl, :httpc, Enum, Host, Loader, Push, Phoenix] do
        true = Target.call(vm, :code, :add_pathz, [~c"#{:code.lib_dir(:phoenix)}/ebin"])
        entries = BeamFixture.entries([BeamFixture.compile_empty(module)])
        assert {:error, {:refused, [{_name, text}]}} = Push.push(connection, entries)
        assert text =~ "it isn't the app's"
      end
    end
  end

  test "who asked to know is told what a push did, and by whom", %{vm: vm} do
    collector = Target.call(vm, Probe, :start_collector, [])
    host = Target.start_host(vm, notify: collector)
    connection = Target.connect(Target.pair(vm, host))
    name = BeamFixture.unique_name("Told")
    modules = BeamFixture.modules([BeamFixture.value(name, 1)])
    {:ok, _summary} = Push.push(connection, modules)
    md5 = modules[name].md5
    outcome = %{loaded: [{name, md5}], deleted: [], not_loaded: []}

    assert Target.call(vm, Probe, :collected, [collector, 2]) ==
             [{Host, {:paired, "test"}}, {Host, {:pushed, "test", outcome}}]
  end

  describe "a connection" do
    test "with a key the target doesn't know is refused", %{vm: vm} = context do
      modules = BeamFixture.modules([BeamFixture.value(BeamFixture.unique_name("Wrong"), 1)])
      stranger = Identity.generate()

      assert Push.connect(context.target, stranger) == {:error, :not_trusted}

      # Pushing without asking whether it is connected gets no further.
      {:ok, tls} = Wire.connect(context.target.port, stranger)
      sent = Enum.map(modules, fn {name, entry} -> BeamFixture.sent({name, entry.beam}) end)
      Protocol.send_message(tls, push_of(sent))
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
      host = Target.start_host(context.vm, build: %Build{native: native})
      {target, identity} = Target.pair(context.vm, host)

      assert {:ok, _connection} = Push.connect(target, identity, %Build{native: native})

      assert {:error, {:version_mismatch, [text]}} =
               Push.connect(target, identity, %Build{native: %{native | sources: "bbbb"}})

      assert text =~ "the target has aaaa, this machine bbbb"
      assert text =~ "build it again on the target"
    end

    test "with another OTP release is told so, and its push isn't read", %{vm: vm} = context do
      {name, beam} = BeamFixture.compile(BeamFixture.value(BeamFixture.unique_name("Otp"), 1))
      {:ok, tls} = Wire.connect(context.target.port, context.identity)

      :ok = Protocol.send_message(tls, {:hello, %{Version.current(nil) | otp: "17"}})

      Protocol.send_message(
        tls,
        push_of([BeamFixture.sent({name, beam})])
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
      push = push_of([context.good | more], delete)
      :ok = Protocol.send_message(context.connection.socket, push)
      answers = [:push_refused, :push_reply]
      {:ok, reply} = Protocol.recv_message(context.connection.socket, answers, 60_000)
      assert {:push_refused, problems} = reply
      assert Push.manifest(context.connection) == {:ok, %{}}
      problems
    end

    test "when a module isn't what was announced", context do
      {name, beam} = BeamFixture.compile(BeamFixture.value(BeamFixture.unique_name("Bad"), 1))

      # The module is sound and its hash is wrong, not the other way round: without the check, a damaged
      # one would be loaded here, and could take the machine's memory.
      damaged = %{BeamFixture.sent({name, beam}) | sha256: :crypto.hash(:sha256, "other")}

      assert [{^name, text}] = refused(context, [damaged])
      assert text =~ "SHA-256"
      refute Target.loaded?(context.vm, name)
    end

    test "when a module has another name inside", context do
      {name, beam} = BeamFixture.compile(BeamFixture.value(BeamFixture.unique_name("Inside"), 1))
      other = BeamFixture.unique_name("Outside")

      assert [{^other, text}] = refused(context, [BeamFixture.sent({other, beam})])
      assert text =~ name
    end

    test "when something isn't a module", context do
      name = BeamFixture.unique_name("Text")
      assert [{^name, text}] = refused(context, [BeamFixture.sent({name, "text"})])
      assert text =~ "isn't a compiled module"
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

      assert text =~ "start it again"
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

  # The VM stops when its table of atoms is full, and everything running in it is lost. The module is sound,
  # and the atoms are in a list in it, which the VM makes while loading.
  test "a push with more atoms than the VM has room for is refused" do
    vm = Target.start_vm(["+t", "40000"])
    connection = Target.connect(Target.pair(vm, Target.start_host(vm)))
    name = BeamFixture.unique_name("Atoms")
    many = for nth <- 1..25_000, do: :"#{name}#{nth}"

    assert {:error, {:refused, [{^name, text}]}} =
             Push.push(connection, BeamFixture.entries([BeamFixture.compile_value(name, many)]))

    assert text =~ ~r/may add 250\d\d atoms/

    few = BeamFixture.entries([BeamFixture.compile_value(name, Enum.take(many, 10))])
    assert {:ok, %{loaded: [^name]}} = Push.push(connection, few)
  end

  test "a push made for what isn't there any more changes nothing", context do
    names = [one, other] = for _nth <- 1..2, do: BeamFixture.unique_name("Between")

    version = fn value ->
      BeamFixture.modules(for name <- names, do: BeamFixture.value(name, value))
    end

    [first, second] = for value <- 1..2, do: version.(value)

    {:ok, _summary} = Push.push(context.connection, first)
    {:ok, seen} = Push.manifest(context.connection)
    # From another terminal.
    another = Target.connect({context.target, context.identity})
    {:ok, _summary} = Push.push(another, second)

    {name, beam} = BeamFixture.compile(BeamFixture.value(one, 3))
    push = push_of([BeamFixture.sent({name, beam})], [], seen)
    :ok = Protocol.send_message(context.connection.socket, push)

    assert {:ok, {:push_outdated, %{}}} =
             Protocol.recv_message(
               context.connection.socket,
               [:push_outdated, :push_reply],
               30_000
             )

    assert {Target.value(context.vm, one), Target.value(context.vm, other)} == {2, 2}
    assert Push.manifest(context.connection) == {:ok, Manifest.hashes(second)}

    # What the client makes of that answer.
    fake = fake_target(context.identity, {:push_outdated, %{}})
    assert Push.push(fake, first) == {:error, :target_changed}
  end

  test "a running process never sees modules of two versions", %{vm: vm} = context do
    names = for _nth <- 1..60, do: BeamFixture.unique_name("Together")
    version = &BeamFixture.entries(for name <- names, do: BeamFixture.compile_value(name, &1))
    [first | later] = for value <- 1..8, do: version.(value)

    {:ok, _summary} = Push.push(context.connection, first)
    ends = [Enum.min(names), Enum.max(names)] |> Enum.map(&String.to_atom/1)
    watch = Target.call(vm, Probe, :start_watch, ends)
    for modules <- later, do: assert({:ok, _summary} = Push.push(context.connection, modules))

    assert {rounds, []} = Target.call(vm, Probe, :stop_watch, [watch])
    assert rounds > 1000
  end

  # The modules are still there, so a push has to be able to change and delete them.
  test "a host that is started again knows what was pushed", %{vm: vm} = context do
    name = BeamFixture.unique_name("Still")
    modules = BeamFixture.modules([BeamFixture.value(name, 1)])
    {:ok, _summary} = Push.push(context.connection, modules)
    Target.stop_host(vm, context.host)

    connection = Target.connect(Target.pair(vm, Target.start_host(vm)))
    assert Push.manifest(connection) == {:ok, Manifest.hashes(modules)}
    assert Push.push(connection, %{}) == {:ok, %{loaded: [], deleted: [name], left: []}}
    refute Target.loaded?(vm, name)
  end

  # Bytes that aren't TLS are turned away at once, but the socket is there until the caller hangs up, and
  # these don't. They come from ten addresses, as one gets four places only.
  @tag skip: if(:os.type() == {:unix, :linux}, do: false, else: "needs 127.0.0.2 and more")
  test "callers that are turned away and stay can't take more than 16 sockets",
       %{vm: vm} = context do
    port = context.target.port
    Push.close(context.connection)
    hold = [:binary, active: false, exit_on_close: false]

    callers =
      for nth <- 1..40 do
        Task.async(fn ->
          from = [ip: {127, 0, 0, 2 + rem(nth, 10)}]
          {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, from ++ hold, 60_000)
          :gen_tcp.send(socket, "GET / HTTP/1.1\r\n\r\n")

          receive do
            :hang_up -> :gen_tcp.close(socket)
          end
        end)
      end

    # The listener and 16 more. That there are so many proves that the callers are there.
    wait_until(fn -> Target.call(vm, Probe, :count_sockets, []) >= 17 end)
    trusted = Task.async(fn -> Push.connect(context.target, context.identity) end)
    assert most_sockets(vm, trusted, 0) == 17

    # Places are given on all the same.
    assert {:ok, _connection} = Task.await(trusted)
    for caller <- callers, do: send(caller.pid, :hang_up)
    Task.await_many(callers, 60_000)
  end

  # OTP alone would keep it for five seconds, and a stranger would hold a place that much longer.
  test "a caller that is turned away and stays has a second to hang up", %{vm: vm} = context do
    Push.close(context.connection)
    sockets = fn -> Target.call(vm, Probe, :count_sockets, []) end

    # On a busy machine it may take longer. OTP alone never takes less than five.
    assert Enum.any?(1..5, fn _nth ->
             wait_until(fn -> sockets.() == 1 end)
             hold = [:binary, active: false, exit_on_close: false]
             {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, context.target.port, hold)
             :ok = :gen_tcp.send(socket, "GET / HTTP/1.1\r\n\r\n")
             assert {:ok, <<21, _alert::binary>>} = :gen_tcp.recv(socket, 0, 30_000)

             {microseconds, _done} =
               :timer.tc(fn -> wait_until(fn -> sockets.() == 1 end) end)

             :gen_tcp.close(socket)
             microseconds < 4_000_000
           end)
  end

  # Until the task is done.
  defp most_sockets(vm, task, most) do
    most = max(most, Target.call(vm, Probe, :count_sockets, []))
    if Process.alive?(task.pid), do: most_sockets(vm, task, most), else: most
  end

  # Erlang prints a crash in its own way when Elixir's Logger isn't running, as here.
  test "neither the key nor a pairing's secret is in the log when the host crashes" do
    vm = Target.start_vm()
    dir = Files.temp_dir()
    log = Path.join(dir, "log")
    Target.call(vm, Probe, :log_to, [log])
    host = Target.start_host(vm, dir: dir)
    words = Target.call(vm, Host, :open_pairing, [host])
    %{pairing: pairing, connection: connection} = Target.call(vm, :sys, :get_state, [host])

    :peer.cast(vm, GenServer, :call, [host, :no_such_question])
    wait_until(fn -> not Target.call(vm, Process, :alive?, [host]) end)
    :ok = Target.call(vm, :logger_std_h, :filesync, [:file])
    text = log |> File.read!() |> String.replace(~r/\s/, "")

    # The state is in it.
    assert text =~ "no_such_question"
    assert text =~ connection.identity.fingerprint
    assert text =~ "closes_at=>#{pairing.closes_at}"
    refute text =~ words

    %{"key" => key} = JSON.decode!(File.read!(Path.join(dir, "identity.json")))

    # The words could be found from the verifier, by trying them all.
    for secret <- [Base.decode16!(key, case: :lower), pairing.verifier.()] do
      refute text =~ secret |> :binary.bin_to_list() |> Enum.take(40) |> Enum.join(",")
    end
  end

  defp wait_until(condition) do
    if not condition.() do
      Process.sleep(5)
      wait_until(condition)
    end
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

  test "a module the target didn't delete is reported", context do
    reply = %{loaded: [], deleted: [], not_loaded: []}

    connection =
      fake_target(context.identity, {:push_reply, reply}, %{"Elixir.Gone" => <<0::256>>})

    assert {:error, {:incomplete, %{deleted: []}, [{"Elixir.Gone", text}]}} =
             Push.push(connection, %{})

    assert text =~ "still has it"
  end

  test "a target that hangs up before it answers a push leaves the result open", context do
    modules = BeamFixture.modules([BeamFixture.value(BeamFixture.unique_name("Open"), 1)])
    connection = fake_target(context.identity, nil)

    assert {:error, {:no_answer, _reason}} = Push.push(connection, modules)
    # A late answer can't be taken for the next one's.
    assert {:error, {:no_answer, :closed}} = Push.manifest(connection)
  end

  # Answers as a target does up to the push, and then says `reply`, or nothing.
  defp fake_target(identity, reply, manifest \\ %{}) do
    {port, _task} =
      Wire.start_fake(identity, fn tls ->
        {:ok, _hello} = Protocol.recv_message(tls, [:hello], 30_000)

        :ok =
          Protocol.send_message(
            tls,
            {:hello_reply, %{accepted?: true, apps: [], texts: [], missing: []}}
          )

        {:ok, _request} = Protocol.recv_message(tls, [:manifest_request], 30_000)
        :ok = Protocol.send_message(tls, {:manifest, %{modules: manifest, built: []}})
        {:ok, _push} = Protocol.recv_message(tls, [:push], 30_000)
        if reply, do: Protocol.send_message(tls, reply)
        :ssl.close(tls)
      end)

    target = %{address: {127, 0, 0, 1}, port: port, fingerprint: identity.fingerprint}
    Target.connect({target, identity})
  end

  # A push as it travels, for a target that has the modules in `manifest`.
  defp push_of(sent, delete \\ [], manifest \\ %{}),
    do: {:push, %{base: Manifest.digest(manifest), modules: sent, delete: delete}}

  # `push/2` asks what the target has before it sends anything, and only the push is to be hit.
  defp push_after(connection, modules, meddle) do
    sent = for {name, entry} <- modules, do: BeamFixture.sent({name, entry.beam})
    {:ok, manifest} = Push.manifest(connection)
    meddle.()

    with :ok <- Protocol.send_message(connection.socket, push_of(sent, [], manifest)),
         {:ok, reply} <-
           Protocol.recv_message(
             connection.socket,
             [:push_reply, :push_refused, :push_outdated, :failure],
             60_000
           ) do
      {:ok, reply}
    else
      {:error, reason} -> {:error, {:no_answer, reason}}
    end
  end
end
