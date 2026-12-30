defmodule Hob.DevServer.ServerTest do
  use ExUnit.Case, async: false

  alias Hob.DevServer.Traces
  alias HobDev.TestSupport.Files

  @moduletag :capture_log

  setup do
    {:ok, _} = Application.ensure_all_started(:inets)

    file =
      Path.join(System.tmp_dir!(), "hob-dev-server-#{System.unique_integer([:positive])}.json")

    on_exit(fn -> File.rm(file) end)
    {:ok, sup, info} = Hob.DevServer.start(port: 0, token: "server-test-token", file: file)
    Process.unlink(sup)
    on_exit(fn -> Supervisor.stop(Hob.DevServer.Supervisor) end)
    %{info: info, connection_file: file}
  end

  test "writes how to reach it to the connection file", %{info: info, connection_file: file} do
    details = file |> File.read!() |> JSON.decode!()

    assert details["mcp_url"] == "http://127.0.0.1:#{info.port}/mcp"
    assert details["token"] == "server-test-token"
    assert details["os_pid"] == System.pid()

    assert Hob.DevServer.instructions(info) =~
             ~s(claude mcp add --transport http hob #{info.mcp_url} --header "Authorization: Bearer server-test-token")
  end

  test "the token never goes into a connection file others could have open" do
    file = Path.join(Files.temp_dir(), "server.json")
    File.write!(file, "from an earlier run")
    File.chmod!(file, 0o644)
    other_user = File.open!(file, [:read])

    {:ok, _sup, _info} = restart(file)

    assert File.read!(file) =~ "another-token"
    assert Files.mode(file) == 0o600
    assert IO.read(other_user, :eof) == "from an earlier run"
  end

  test "a connection file that can't be written is an error" do
    not_a_dir = Path.join(Files.temp_dir(), "file")
    File.write!(not_a_dir, "")
    assert_raise File.Error, fn -> restart(Path.join(not_a_dir, "server.json")) end
  end

  test "a foreign or missing Host is refused everywhere, the dashboard's socket included",
       %{info: info} do
    auth = "authorization: Bearer server-test-token\r\n"

    for path <- ["/", "/mcp", "/live/websocket", "/?token=server-test-token"] do
      for start <- ["#{path} HTTP/1.1\r\nhost: evil.example", "#{path} HTTP/1.0"] do
        assert {403, "Forbidden host" <> _} = get(info.port, "#{start}\r\n#{auth}")
      end
    end

    for host <- ["127.0.0.1:#{info.port}", "localhost:#{info.port}", "[::1]:1", "localhost"] do
      assert {200, _page} = get(info.port, "/ HTTP/1.1\r\nhost: #{host}\r\n#{auth}")
    end
  end

  test "answers MCP over HTTP with the bearer token", %{info: info} do
    body =
      JSON.encode!(%{
        jsonrpc: "2.0",
        id: 1,
        method: "initialize",
        params: %{protocolVersion: "2025-06-18"}
      })

    {:ok, {{_, 200, _}, _headers, reply}} =
      :httpc.request(
        :post,
        {~c"#{info.mcp_url}", [{~c"authorization", ~c"Bearer server-test-token"}],
         ~c"application/json", body},
        [],
        body_format: :binary
      )

    assert JSON.decode!(reply)["result"]["protocolVersion"] == "2025-06-18"

    {:ok, {{_, 401, _}, _headers, _body}} =
      :httpc.request(:post, {~c"#{info.mcp_url}", [], ~c"application/json", body}, [], [])
  end

  test "streams a window's frames as multipart PNG parts", %{info: info} do
    png = <<137, 80, 78, 71, 13, 10, 26, 10, "frame">>

    fake =
      Hob.TestSupport.DevServer.FakeInspector.start(fn "screenshot", %{"window" => 3} ->
        {:ok, %{png: Base.encode64(png), mime: "image/png", width: 1, height: 1}}
      end)

    on_exit(fn -> Hob.TestSupport.DevServer.FakeInspector.stop(fake) end)

    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", info.port, [:binary, active: false])

    :ok =
      :gen_tcp.send(socket, [
        "GET /stream?app=#{fake.app}&window=3&fps=10 HTTP/1.1\r\n",
        "host: 127.0.0.1\r\nauthorization: Bearer server-test-token\r\n\r\n"
      ])

    received =
      receive_until(socket, "", fn data -> match?([_, _ | _], :binary.matches(data, "frame")) end)

    :gen_tcp.close(socket)

    assert received =~ "HTTP/1.1 200"
    assert received =~ "multipart/x-mixed-replace; boundary=hob-frame"

    assert received =~
             "--hob-frame\r\nContent-Type: image/png\r\nContent-Length: 13\r\n\r\n" <> png
  end

  test "the dashboard needs the run's token, then a session", %{info: info} do
    {:ok, {{_, 401, _}, _, _}} = :httpc.request(:get, {~c"#{info.url}/", []}, [], [])

    {:ok, {{_, 302, _}, headers, _}} =
      :httpc.request(:get, {~c"#{info.dashboard_url}", []}, [autoredirect: false], [])

    cookie =
      headers
      |> List.keyfind(~c"set-cookie", 0)
      |> elem(1)
      |> to_string()
      |> String.split(";")
      |> hd()

    {:ok, {{_, 200, _}, _, page}} =
      :httpc.request(:get, {~c"#{info.url}/", [{~c"cookie", ~c"#{cookie}"}]}, [],
        body_format: :binary
      )

    assert page =~ "Hob Dev"
    assert page =~ "Launch"
  end

  test "traces recorded through the tools are listed on the dashboard and served",
       %{info: info} do
    dir = Path.join(System.tmp_dir!(), "hob-dev-trace-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "shots"))
    on_exit(fn -> File.rm_rf(dir) end)
    png = <<137, 80, 78, 71, 13, 10, 26, 10, "shot">>
    File.write!(Path.join(dir, "shots/0001-after.png"), png)

    File.write!(Path.join(dir, "trace.jsonl"), [
      JSON.encode!(%{type: "trace", name: "checkout", app: "Shop"}),
      "\n",
      JSON.encode!(%{
        type: "step",
        index: 1,
        cmd: "click",
        args: %{target: "pay"},
        ok: false,
        error: "timed out waiting for \"pay\" to be enabled",
        screenshots: %{after: "shots/0001-after.png"}
      }),
      "\n"
    ])

    # trace_stop through the MCP tools makes the trace known, wherever it was written.
    fake =
      Hob.TestSupport.DevServer.FakeInspector.start(fn "trace_stop", _args ->
        {:ok, %{dir: dir, steps: 1, failed: 1}}
      end)

    on_exit(fn -> Hob.TestSupport.DevServer.FakeInspector.stop(fake) end)
    assert {:ok, _content} = Hob.DevServer.Tools.call("trace_stop", %{"app" => fake.app})

    id = Traces.id(dir)
    auth = [{~c"authorization", ~c"Bearer server-test-token"}]

    # Still recording (no index.html yet): the viewer is rendered from trace.jsonl.
    {:ok, {{_, 200, _}, headers, page}} =
      :httpc.request(:get, {~c"#{info.url}/traces/#{id}/index.html", auth}, [],
        body_format: :binary
      )

    assert {~c"content-type", ~c"text/html" ++ _} = List.keyfind(headers, ~c"content-type", 0)
    assert page =~ "checkout"
    assert page =~ ~s(<img src="shots/0001-after.png")
    assert page =~ "timed out waiting for &quot;pay&quot;"

    {:ok, {{_, 200, _}, _, ^png}} =
      :httpc.request(:get, {~c"#{info.url}/traces/#{id}/shots/0001-after.png", auth}, [],
        body_format: :binary
      )

    {:ok, {{_, 401, _}, _, _}} =
      :httpc.request(:get, {~c"#{info.url}/traces/#{id}/index.html", []}, [], [])

    assert [%{name: "checkout", steps: 1, failed: 1, recording: true} | _] =
             Traces.list()

    {:ok, {{_, 200, _}, _, dashboard}} =
      :httpc.request(:get, {~c"#{info.url}/", auth}, [], body_format: :binary)

    assert dashboard =~ ~s(href="/traces/#{id}/index.html")
    assert dashboard =~ "checkout"
  end

  test "nothing outside a trace is served", %{info: info} do
    parent = Files.temp_dir()
    dir = Path.join(parent, "trace")
    File.mkdir!(dir)
    File.write!(Path.join(dir, "trace.jsonl"), "")
    File.write!(Path.join(parent, "secret.txt"), "secret")
    Traces.register(dir)

    fetch = fn dir, path ->
      headers = "host: localhost\r\nauthorization: Bearer server-test-token\r\n"
      {status, _body} = get(info.port, "/traces/#{Traces.id(dir)}/#{path} HTTP/1.1\r\n#{headers}")
      {path, status}
    end

    assert fetch.(dir, "trace.jsonl") == {"trace.jsonl", 200}

    outside = ["../secret.txt", "%2e%2e/secret.txt", "..%2fsecret.txt"]
    assert Enum.map(outside, &fetch.(dir, &1)) == Enum.map(outside, &{&1, 404})

    assert fetch.(parent, "secret.txt") == {"secret.txt", 404}
  end

  # The setup's server gives way to one with another token.
  defp restart(file) do
    Supervisor.stop(Hob.DevServer.Supervisor)
    Hob.DevServer.start(port: 0, token: "another-token", file: file)
  after
    # For the setup's on_exit to stop, as it would the first: it runs when a start raised too.
    Process.unlink(Process.whereis(Hob.DevServer.Supervisor))
  end

  # Written out, as an HTTP client would add a Host or tidy up the path.
  defp get(port, request) do
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
    :ok = :gen_tcp.send(socket, "GET #{request}connection: close\r\n\r\n")
    reply = receive_all(socket, "")

    [<<"HTTP/1.", _minor, " ", status::binary-size(3), _::binary>>, body] =
      String.split(reply, "\r\n\r\n", parts: 2)

    {String.to_integer(status), body}
  end

  defp receive_all(socket, acc) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, data} -> receive_all(socket, acc <> data)
      {:error, :closed} -> acc
    end
  end

  defp receive_until(socket, acc, done?) do
    if done?.(acc) do
      acc
    else
      {:ok, data} = :gen_tcp.recv(socket, 0, 5_000)
      receive_until(socket, acc <> data, done?)
    end
  end
end
