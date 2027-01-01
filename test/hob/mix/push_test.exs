defmodule Mix.Tasks.Hob.PushTest do
  # `mix hob.host`, `mix hob.pair` and `mix hob.push` as people run them: each in a VM of its own, in real
  # projects in different folders, with a home for each machine.
  use ExUnit.Case, async: true

  import HobDev.TestSupport.ScratchApp

  alias HobDev.TestSupport.Target

  @moduletag timeout: 300_000

  if match?({:win32, _name}, :os.type()), do: @moduletag(skip: "needs a Unix shell")

  setup_all do
    dir = Path.join(System.tmp_dir!(), "hob-dev-tasks-#{System.pid()}")
    on_exit(fn -> File.rm_rf!(dir) end)
    %{template: make(Path.join(dir, "template")), dir: dir}
  end

  setup %{template: template, dir: dir} do
    dir = Path.join(dir, "#{System.unique_integer([:positive])}")

    %{
      here: checkout(template, Path.join(dir, "here")),
      there: checkout(template, Path.join(dir, "there"))
    }
  end

  defp host_and_pair(here, there, more \\ []) do
    host = host(there, ["--address", "127.0.0.1:#{free_port()}", "--pair"])
    {output, 0} = mix(here, pair_line(host) ++ more)
    {host, output}
  end

  defp count_to_three(host) do
    eval(
      host,
      "for _nth <- 1..3, do: {:ok, _} = Hob.Runtime.send_view(Notes.Runtime, 1, :add)\n:ok"
    )

    wait_until_shown(host, "Notes: 3")
  end

  test "an edit here is in the app that runs there, which keeps its state", context do
    %{here: here, there: there} = context
    {host, output} = host_and_pair(here, there)
    system = if :os.type() == {:unix, :darwin}, do: "macos", else: "linux"
    assert output =~ "This target is called #{system}."
    wait_for(host, ~r/Paired with .+\. It can push to this machine now/)
    count_to_three(host)

    # Built from the same files in another folder.
    assert {output, 0} = mix(here, ["hob.push"])
    assert output =~ "#{system}  nothing to send: it runs what is here"
    refute output =~ "in the memory"

    # The app, its dependency given as a path, and a module that is new.
    edit(here, "lib/notes/window.ex", "assigns.count + 1", "assigns.count + 100")
    edit(here, "../notes_ui/lib/notes_ui.ex", "Notes: ", "Counted: ")
    write(here.root, "lib/notes/new.ex", "defmodule Notes.New, do: def(value, do: :new)")

    assert {output, 0} = mix(here, ["hob.push", system])
    assert output =~ "#{system}  loaded Notes.New, Notes.Window, NotesUi\n"
    assert output =~ "in the memory of the running app only"

    # Nobody has clicked since: the window was drawn again.
    wait_for(host, ~r/sent a change, in memory only:\n  Notes.New\n  Notes.Window\n  NotesUi/)
    wait_until_shown(host, "Counted: 3")
    eval(host, "Hob.Runtime.send_view(Notes.Runtime, 1, :add)\n:ok")
    wait_until_shown(host, "Counted: 103")
    assert eval(host, "Notes.New.value()") == :new

    assert {output, 0} = mix(here, ["hob.push"])
    assert output =~ "nothing to send"
  end

  test "what is gone here goes there, and a restart brings back the build there", context do
    %{here: here, there: there} = context
    {host, _output} = host_and_pair(here, there, ["--name", "pc"])
    write(here.root, "lib/notes/new.ex", "defmodule Notes.New, do: def(value, do: :new)")
    edit(here, "../notes_ui/lib/notes_ui.ex", "Notes: ", "Counted: ")
    assert {_output, 0} = mix(here, ["hob.push"])

    # What the push brought goes, what is in the build there stays.
    File.rm!(Path.join(here.root, "lib/notes/new.ex"))
    edit(here, "../notes_ui/lib/notes_ui.ex", ~r/defmodule NotesUi.Native.*\z/s, "")
    assert {output, 0} = mix(here, ["hob.push"])
    assert output =~ "pc  deleted Notes.New\n"
    assert output =~ "Only in the build there, and left as it is: NotesUi.Native"
    refute eval(host, "Code.ensure_loaded?(Notes.New)")

    # Started again, it is the app as it is built there, and the machines are still paired.
    stop(host)
    host = host(there, ["--address", address_of_target(here)])
    assert said(host) =~ "Paired with this machine: "
    refute said(host) =~ "hob.pair"
    wait_until_shown(host, "Notes: 0")
    assert {output, 0} = mix(here, ["hob.push"])
    assert output =~ "pc  loaded NotesUi\n"
    wait_until_shown(host, "Counted: 0")
  end

  defp address_of_target(here) do
    {list, 0} = mix(here, ["hob.pair"])
    [_name, address] = String.split(String.trim(list), "  ")
    address
  end

  if not (Code.ensure_loaded?(Hob.Windows) and function_exported?(Hob.Windows, :reopen, 1)),
    do: @tag(skip: "this hob has no Hob.Windows.reopen/1, which comes after 0.1.0-rc.2")

  test "the app goes on without a window, and the next push opens it again", context do
    %{here: here, there: there} = context

    for app <- [here, there] do
      write(app.root, "lib/notes/list.ex", """
      defmodule Notes.Windows, do: use(Hob.Windows, otp_app: :notes, name: "Notes")

      defmodule Notes.List do
        use Hob.Window, title: "List"

        @impl true
        def render(assigns), do: ~HOB"<text>{NotesUi.title(0)}</text>"
      end
      """)

      first = "open: [{:list, Notes.List}, {:other, Notes.List}]"
      windows = "{Notes.Windows, native: Hob.Test.Native, #{first}}"
      edit(app, "lib/notes.ex", ", Notes.Asked]", ", #{windows}, Notes.Asked]")
      # A runtime without a window isn't an app without one.
      edit(
        app,
        "lib/notes.ex",
        ~s|[window("main", "Notes", do: root(Notes.Window, count: 0))]|,
        "[]"
      )
    end

    {host, _output} = host_and_pair(here, there)
    open = "for window <- Notes.Windows.list(), do: inspect(window.tree)"
    assert [_list, _other] = eval(host, open)

    # One that is closed beside another stays closed. The new text is there, so the push was drawn.
    assert eval(host, "Notes.Windows.close(:other)") == :ok
    edit(here, "../notes_ui/lib/notes_ui.ex", "Notes: ", "Listed: ")
    assert {_output, 0} = mix(here, ["hob.push"])
    wait_until(fn -> Enum.any?(eval(host, open), &(&1 =~ "Listed: 0")) end)
    Process.sleep(500)
    assert eval(host, "for window <- Notes.Windows.list(), do: window.name") == [:list]

    for {close, said} <- [
          {"Notes.Windows.close(:list)", "Counted: "},
          {"Notes.Windows.quit()", "Total: "}
        ] do
      assert eval(host, close) == :ok
      wait_until(fn -> eval(host, open) == [] end)
      edit(here, "../notes_ui/lib/notes_ui.ex", ~r/"\w+: /, ~s("#{said}))
      assert {_output, 0} = mix(here, ["hob.push"])
      wait_until(fn -> match?([_list, _other], eval(host, open)) end)
      assert eval(host, "Notes.Windows.close(:other)") == :ok
      assert hd(eval(host, open)) =~ said <> "0"
    end
  end

  defp wait_until(fun, tries \\ 200) do
    cond do
      fun.() ->
        :ok

      tries == 0 ->
        flunk("it never came to that")

      true ->
        Process.sleep(50)
        wait_until(fun, tries - 1)
    end
  end

  # Mix's consolidated protocols have a fixed list, and with a fallback to Any nothing would say so.
  test "a new implementation of a protocol is used, also of one of Elixir's own", context do
    %{here: here, there: there} = context
    {host, _output} = host_and_pair(here, there)
    assert File.dir?(Path.join(there.root, "_build/dev/lib/notes/consolidated"))

    write(here.root, "lib/notes/thing.ex", """
    defmodule Notes.Thing, do: defstruct([])
    defimpl NotesUi.Show, for: Notes.Thing, do: def(show(_thing), do: "a thing")
    defimpl String.Chars, for: Notes.Thing, do: def(to_string(_thing), do: "thing")
    """)

    assert {_output, 0} = mix(here, ["hob.push"])

    assert eval(
             host,
             "thing = struct(Notes.Thing)\n{NotesUi.Show.show(thing), to_string(thing), NotesUi.Show.show(1)}"
           ) ==
             {"a thing", "thing", "something"}

    # What `mix run` uses there is as it was.
    assert File.ls!(Path.join(there.root, "_build/dev/lib/notes/consolidated")) != []
  end

  test "a target that is off doesn't stop the others, and the exit status says so", context do
    %{here: here, there: there, template: template} = context
    {on, _output} = host_and_pair(here, there, ["--name", "on"])
    other = checkout(template, Path.join(Path.dirname(there.root), "other"))
    {off, _output} = host_and_pair(here, other, ["--name", "off"])
    stop(off)

    edit(here, "../notes_ui/lib/notes_ui.ex", "Notes: ", "Counted: ")
    assert {output, 1} = mix(here, ["hob.push"])
    assert output =~ "on  loaded NotesUi"
    assert output =~ "off  off: nothing answers there. Start `mix hob.host` on it"
    wait_until_shown(on, "Counted: 0")

    assert {_output, 0} = mix(here, ["hob.push", "on"])
    assert {output, 1} = mix(here, ["hob.push", "on", "nobody"])
    assert output =~ "No target is called nobody. There are: off, on."
  end

  test "native code isn't replaced: it is named, with what to do, and the rest arrives",
       context do
    %{here: here, there: there} = context
    {host, _output} = host_and_pair(here, there, ["--name", "pc"])
    edit(here, "../notes_ui/lib/notes_ui.ex", "version, do: 1", "version, do: 200")
    edit(here, "../notes_ui/lib/notes_ui.ex", "Notes: ", "Counted: ")

    # The second time nothing else is left to send, and it still isn't all there.
    for said <- ["What it has: loaded NotesUi\n", "Not all of it."] do
      assert {output, 1} = mix(here, ["hob.push"])
      assert output =~ "NotesUi.Native: it calls native code"
      assert output =~ "build it there and start it again"
      assert output =~ said
    end

    wait_until_shown(host, "Counted: 0")
    assert eval(host, "NotesUi.Native.version()") == 1
  end

  test "code that can't draw the window is told there, and the app goes on", context do
    %{here: here, there: there} = context
    {host, _output} = host_and_pair(here, there)
    count_to_three(host)

    edit(
      here,
      "../notes_ui/lib/notes_ui.ex",
      ~s("Notes: \#{count}"),
      ~s|raise("oh no \#{count}")|
    )

    assert {_output, 0} = mix(here, ["hob.push"])
    wait_for(host, "A window can't be drawn with it:")
    wait_for(host, "oh no 3")

    edit(
      here,
      "../notes_ui/lib/notes_ui.ex",
      ~s|raise("oh no \#{count}")|,
      ~s("Total: \#{count}")
    )

    assert {_output, 0} = mix(here, ["hob.push"])
    wait_until_shown(host, "Total: 3")
  end

  test "a target whose project is older gets the modules, and what is missing is named",
       context do
    %{here: here, there: there} = context

    {host, _output} = host_and_pair(here, there, ["--name", "pc"])

    write(here.root, "../extra/mix.exs", """
    defmodule Extra.MixProject do
      use Mix.Project
      def project, do: [app: :extra, version: "0.1.0"]
    end
    """)

    write(here.root, "../extra/lib/extra.ex", "defmodule Extra, do: def(value, do: 1)")

    edit(
      here,
      "mix.exs",
      ~s({:notes_ui, path: "../notes_ui"}),
      ~s({:notes_ui, path: "../notes_ui"}, {:extra, path: "../extra"})
    )

    edit(here, "../notes_ui/lib/notes_ui.ex", "Notes: ", "Counted: ")

    # In colour, as in a terminal: what isn't complete isn't green.
    colours = [{"ELIXIR_ERL_OPTIONS", "-elixir ansi_enabled true"}]
    assert {output, 1} = mix(here, ["hob.push"], colours)
    assert output =~ "\e[33mpc\e[0m  not complete: loaded NotesUi"
    refute output =~ "\e[32mpc"
    assert output =~ "The target has no dependency extra, and its mix.exs is another one."
    wait_until_shown(host, "Counted: 0")
    refute eval(host, "Code.ensure_loaded?(Extra)")
  end

  # Why mix.exs leaves it out there can't be known here: for the system, or for a variable as in this test. The
  # app asks for one such dependency, and its dependency given as a path for the other.
  test "a dependency that the same mix.exs leaves out there is named, and the push complete",
       context do
    %{here: here, there: there} = context

    for name <- ["one", "two"] do
      write(here.root, "../#{name}/mix.exs", """
      defmodule #{String.capitalize(name)}.MixProject do
        use Mix.Project
        def project, do: [app: :#{name}, version: "0.1.0"]
      end
      """)

      write(
        here.root,
        "../#{name}/lib/#{name}.ex",
        "defmodule #{String.capitalize(name)}, do: nil"
      )
    end

    wanted = &~s|if(System.get_env("FOR_HERE"), do: [{:#{&1}, path: "../#{&1}"}], else: [])|

    for app <- [here, there] do
      edit(app, "mix.exs", "deps: deps(),", "deps: deps() ++ #{wanted.("one")},")
      version = ~s(version: "0.1.0")
      edit(app, "../notes_ui/mix.exs", version, "#{version}, deps: #{wanted.("two")}")
    end

    # Mix writes the `.app` files without them now, and doesn't write them again for the variable's sake.
    assert {_output, 0} = mix(here, ["compile"])
    {_host, _output} = host_and_pair(here, there, ["--name", "pc"])
    variable = [{"FOR_HERE", "1"}]
    assert {output, 0} = mix(here, ["hob.push"], variable)
    assert output =~ "pc  nothing to send: it runs what is here"

    for name <- ["one", "two"],
        do:
          assert(
            output =~ "The target has no dependency #{name}, though mix.exs is the same there."
          )

    # After an edit it can't be told from one that is new.
    edit(here, "mix.exs", ~s(version: "0.1.0"), ~s(version: "0.10.0"))
    assert {output, 1} = mix(here, ["hob.push"], variable)
    assert output =~ "pc  not complete: "
    assert output =~ "The target has no dependency one, and its mix.exs is another one."
  end

  test "a folder of targets that others can write to is refused", context do
    %{here: here, there: there} = context
    {_host, _output} = host_and_pair(here, there, ["--name", "pc"])
    [file] = Path.wildcard(Path.join(here.home, "**/target-pc.json"), match_dot: true)
    File.chmod!(Path.dirname(file), 0o777)

    # Whatever others have put in it.
    for text <- [File.read!(file), "damaged"] do
      File.write!(file, text)
      assert {output, 1} = mix(here, ["hob.push"])
      assert output =~ "Others can read or write #{Path.dirname(file)}"
      refute output =~ "pc  "
    end
  end

  test "a hob_native this hob_dev doesn't know is said, and not taken for none", %{here: here} do
    write(here.root, "../hob_native/mix.exs", """
    defmodule Hob.Native.MixProject do
      use Mix.Project
      def project, do: [app: :hob_native, version: "9.0.0"]
    end
    """)

    write(here.root, "../hob_native/lib/native.ex", "defmodule Hob.Native.Later, do: nil")
    edit(here, "mix.exs", "{:notes_ui,", ~s({:hob_native, path: "../hob_native"}, {:notes_ui,))
    host = host(here, ["--address", "127.0.0.1:#{free_port()}"])
    assert said(host) =~ "can't tell which native library this hob_native has"
  end

  test "a project that doesn't compile, and one that is another app, send nothing", context do
    %{here: here, there: there} = context
    {host, _output} = host_and_pair(here, there, ["--name", "pc"])
    edit(here, "../notes_ui/lib/notes_ui.ex", "Notes: ", "Counted: ")
    edit(here, "lib/notes/window.ex", "@impl true\n  def render", "@impl true\n  def rend(er")
    assert {output, 1} = mix(here, ["hob.push"])
    refute output =~ "pc  "
    wait_until_shown(host, "Notes: 0")

    edit(here, "lib/notes/window.ex", "def rend(er", "def render")
    edit(here, "mix.exs", "app: :notes,", "app: :other_notes,")
    assert {output, 1} = mix(here, ["hob.push"])
    assert output =~ "The target runs notes, and this project is other_notes."
    wait_until_shown(host, "Notes: 0")
  end

  test "another native library there is refused, and says to build it again", context do
    %{here: here, there: there} = context

    for {app, sources} <- [{here, "aaaa"}, {there, "bbbb"}] do
      write(app.root, "../hob_native/mix.exs", """
      defmodule Hob.Native.MixProject do
        use Mix.Project
        def project, do: [app: :hob_native, version: "0.3.0"]
      end
      """)

      write(app.root, "../hob_native/lib/native.ex", """
      defmodule Hob.Native.NIF.Request, do: def(request, do: {"vanilla", true})
      defmodule Hob.Native.Precompiled, do: def(sources_digest(_root), do: "#{sources}")
      """)

      edit(app, "mix.exs", "{:notes_ui,", ~s({:hob_native, path: "../hob_native"}, {:notes_ui,))
    end

    {_host, _output} = host_and_pair(here, there, ["--name", "pc"])
    assert {output, 1} = mix(here, ["hob.push"])
    assert output =~ "Nothing was sent to pc. The native library's sources differs"
    assert output =~ "build it again on the target"
  end

  test "both sides list and forget", context do
    %{here: here, there: there} = context
    assert {output, 0} = mix(here, ["hob.pair"])
    assert output =~ "No targets yet"
    assert {output, 1} = mix(here, ["hob.push"])
    assert output =~ "isn't paired with a target yet"

    {host, output} = host_and_pair(here, there, ["--name", "pc"])
    assert output =~ "This target is called pc."
    wait_for(host, "Paired with ")
    [name] = Regex.run(~r/Paired with (.+)\. It can/, said(host), capture: :all_but_first)
    assert {output, 0} = mix(here, ["hob.pair"])
    assert output =~ ~r/\Apc  127\.0\.0\.1:\d+\n\z/

    # At once, also for the app that is running.
    assert {output, 1} = mix(there, ["hob.host", "--forget", "nobody"])
    assert output =~ ~r/No machine called nobody.*\n\n    #{Regex.escape(name)}  [0-9a-f]{12}/
    assert {output, 0} = mix(there, ["hob.host", "--forget", name])
    assert output =~ "can't push to this machine any more"
    assert {output, 1} = mix(here, ["hob.push"])
    assert output =~ "pc hung up: it doesn't trust this machine"

    assert {output, 0} = mix(here, ["hob.pair", "--forget", "pc"])
    assert output =~ "pc is forgotten here"
    assert {output, 0} = mix(here, ["hob.pair"])
    assert output =~ "No targets yet"
    assert {output, 1} = mix(here, ["hob.pair", "--forget", "pc"])
    assert output =~ "No target is called pc"
  end

  test "words that are wrong, and a pairing that is over, are said on both sides", context do
    %{here: here, there: there} = context
    host = host(there, ["--address", "127.0.0.1:#{free_port()}", "--pair"])
    ["hob.pair", address, words] = pair_line(host)

    assert {output, 1} = mix(here, ["hob.pair", address, "ivory", "tunel", "goat"])
    assert output =~ "Not one of the words a target shows: tunel."
    assert {output, 1} = mix(here, ["hob.pair", address, "ivory", "tunnel"])
    assert output =~ "three words, and here are 2"

    wrong = if words =~ "zebra", do: "acid-acid-acid", else: "zebra-zebra-zebra"

    for nth <- 1..5 do
      assert {output, 1} = mix(here, ["hob.pair", address, wrong])
      assert output =~ if(nth < 5, do: "wrong words. Look at them", else: "for the fifth time")
    end

    wait_for(host, "There were five wrong tries: the words above don't work any more.")
    assert {output, 1} = mix(here, ["hob.pair", address, words])
    assert output =~ "its pairing is over"
    # It opens no other by itself.
    assert [_one] = Regex.scan(~r/mix hob\.pair/, said(host))
  end

  test "without a pairing it says that nobody can push, and it says what it can't do", context do
    %{here: here, there: there} = context
    port = free_port()
    host = host(there, ["--address", "127.0.0.1:#{port}"])
    assert said(host) =~ "No machine may send any yet. Start this with --pair to let one in."
    assert said(host) =~ "for programs on this machine only"
    # Or the app would end with its last window, and take the host along.
    assert eval(host, "Application.get_env(:hob, :stay_running)") == true

    for {args, text} <- [
          {["--address", "127.0.0.1:#{port}"], "Another program uses this port"},
          {["--address", "8.8.8.8"], "This doesn't listen on 8.8.8.8"},
          {["--address", "0.0.0.0"], "This doesn't listen on 0.0.0.0"},
          {["--address", "10.255.254.253"], "10.255.254.253 isn't an address of this machine"},
          {["--address", "studio"], "studio isn't an address"},
          {["--network", "--address", "127.0.0.1"], "usage: mix hob.host"},
          {["--forget", "a", "--pair"], "usage: mix hob.host"},
          {["more"], "usage: mix hob.host"}
        ] do
      assert {output, 1} = mix(here, ["hob.host" | args])
      assert output =~ text
      # The app wasn't started, or it was ended.
      refute output =~ "The app is running"
    end

    for args <- [["hob.pair", "127.0.0.1"], ["hob.push", "--all"], ["hob.pair", "--name", "a"]] do
      assert {output, 1} = mix(here, args)
      assert output =~ "usage: mix #{hd(args)}"
    end

    assert {output, 1} = mix(here, ["hob.pair", "127.0.0.1", "a", "b", "c", "--name", "My PC"])
    assert output =~ "A target can't be called My PC"
  end

  # In a network of its own, where 192.168.77.1 is this machine's only private address. All of it runs in one
  # script, as nothing outside can reach it.
  @script """
  ip link set lo up && ip address add 192.168.77.1/24 dev lo || exit 9
  here=$1 there=$2 home=$HOME; shift 2
  cd "$there" && HOME=$there/../home "$@" hob.host --network --pair > host.txt 2>&1 < /dev/null &
  app=$!
  trap 'kill -KILL $app' EXIT
  for i in $(seq 1200); do grep -q "Press Ctrl-C" "$there/host.txt" && break; sleep 0.05; done
  cat "$there/host.txt"
  line=$(sed -n 's/^ *mix \\(hob\\.pair .*\\)$/\\1/p' "$there/host.txt")
  cd "$here"; HOME=$here/../home
  "$@" $line && "$@" hob.push; echo "status $?"
  """
  @tag skip: Target.no_own_network()
  test "--network listens on the private address, and the line it shows works", context do
    %{here: here, there: there} = context
    File.mkdir_p!(there.home)
    edit(here, "../notes_ui/lib/notes_ui.ex", "Notes: ", "Counted: ")

    {output, 0} =
      System.cmd(
        "unshare",
        ["--map-root-user", "--net", "sh", "-c", @script, "sh", here.root, there.root] ++
          command([]),
        env: env(here),
        stderr_to_stdout: true
      )

    assert output =~ "changes are taken on 192.168.77.1, for machines on this network."
    assert output =~ "On the other machine, in a project with hob_dev, type this:"
    assert output =~ ~r/mix hob\.pair 192\.168\.77\.1 [a-z]+-[a-z]+-[a-z]+\n/
    assert output =~ "linux  loaded NotesUi"
    assert output =~ "status 0"
  end
end
