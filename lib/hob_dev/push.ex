defmodule HobDev.Push do
  @moduledoc """
  The development machine's side: pairs with a target that runs `HobDev.Host`, and sends it the
  modules that changed.

      {:ok, identity} = HobDev.Push.Identity.load_or_create(path)
      {:ok, target} = HobDev.Push.pair(code, identity, "kevin's laptop")

      {:ok, modules} = HobDev.Push.Manifest.from_build("_build/dev", :my_app)
      {:ok, connection} = HobDev.Push.connect(target, identity)
      {:ok, %{loaded: _, deleted: _}} = HobDev.Push.push(connection, modules)

  The connection stays open after `:ok` and after an answer that says no: `{:refused, _}`,
  `{:incomplete, _, _}` and `:target_changed`. After every other error it is closed, because an answer
  that comes late would be taken for the answer to the next question. Then connect again. A target has 16
  places, so close a connection that isn't needed any more.
  """

  alias HobDev.Push.{Diff, Identity, Manifest, PairingCode, Protocol, Version}

  @connect_timeout 15_000
  @reply_timeout 15_000
  @send_timeout 60_000

  # Loading thousands of modules takes seconds, and another push may be ahead.
  @push_timeout 120_000

  @typedoc "A target this machine is paired with: where it is, and the key it must show."
  @type target :: %{
          address: :inet.ip_address(),
          port: :inet.port_number(),
          fingerprint: String.t()
        }

  @typedoc "`notes` are differences between the two machines that don't prevent a push."
  @type connection :: %{socket: :ssl.sslsocket(), notes: [String.t()]}

  @type summary :: %{loaded: [String.t()], deleted: [String.t()]}

  @typedoc """
  Why nothing was sent, or what became of it:

  - `:invalid_pairing_code`, `:invalid_label`: the arguments.
  - `:wrong_key`: what answered isn't the target. Nothing was sent to it.
  - `:not_trusted`: the target hung up without an answer. It doesn't trust this machine's key, or its
    pairing has closed.
  - `{:not_paired, text}`: the target's reason.
  - `{:version_mismatch, texts}`: what differs, and what to do.
  - `{:too_large, size, max}`: the push is more than one message can hold. Nothing was sent.
  - `:target_changed`: another push came between the look at the target and this one. It changed nothing.
    Push again, if this machine's modules are the ones to have.
  - `{:refused, problems}`: the target found something wrong with these modules and changed nothing.
  - `{:incomplete, summary, problems}`: the target loaded what `summary` says, but not these.
  - `{:no_answer, reason}`: the connection failed after the question was sent. For a push that means
    it isn't known whether it was loaded. Connect again and compare: a push sends what is missing. For a
    pairing, open another.
  """
  @type error ::
          :invalid_pairing_code
          | :invalid_label
          | :wrong_key
          | :not_trusted
          | {:not_paired, String.t()}
          | {:version_mismatch, [String.t()]}
          | {:too_large, pos_integer(), pos_integer()}
          | :target_changed
          | {:refused, [Protocol.named_text()]}
          | {:incomplete, summary(), [Protocol.named_text()]}
          | {:no_answer, term()}
          | {:connect, term()}

  @doc """
  Pairs with the target that shows `code`. `label` is the name it will list this machine under.

  Keep the target that is returned: it is what `connect/3` needs, and the code works once.
  """
  @spec pair(String.t(), Identity.t(), String.t()) :: {:ok, target()} | {:error, error()}
  def pair(code, %Identity{} = identity, label) do
    with {:ok, %{secret: secret} = code} <- PairingCode.decode(code),
         :ok <- check_label(label),
         target = Map.delete(code, :secret),
         {:ok, socket} <- open(target, identity) do
      proof = PairingCode.proof(secret, target.fingerprint, identity.fingerprint)
      request = {:pair_request, %{proof: proof, label: label}}
      reply = first_request(socket, request, :pair_reply)
      :ssl.close(socket)

      case reply do
        {:ok, %{paired?: true}} -> {:ok, target}
        {:ok, %{text: text}} -> {:error, {:not_paired, text}}
        {:error, _reason} = error -> error
      end
    end
  end

  defp check_label(label), do: if(Protocol.label?(label), do: :ok, else: {:error, :invalid_label})

  @doc """
  Connects to a paired target and compares versions.

  `native` names the native library the app was compiled against, if it has one.
  """
  @spec connect(target(), Identity.t(), Version.native() | nil) ::
          {:ok, connection()} | {:error, error()}
  def connect(target, %Identity{} = identity, native \\ nil) do
    with {:ok, socket} <- open(target, identity),
         {:ok, reply} <- first_request(socket, {:hello, Version.current(native)}, :hello_reply) do
      if reply.accepted? do
        {:ok, %{socket: socket, notes: reply.texts}}
      else
        :ssl.close(socket)
        {:error, {:version_mismatch, reply.texts}}
      end
    end
  end

  @doc "Closes the connection."
  @spec close(connection()) :: :ok
  def close(%{socket: socket}) do
    # It may be closed already, which is as good.
    _closed = :ssl.close(socket)
    :ok
  end

  @doc "What earlier pushes left on the target."
  @spec manifest(connection()) :: {:ok, Manifest.t()} | {:error, error()}
  def manifest(%{socket: socket}),
    do: request(socket, {:manifest_request, %{}}, [:manifest], @reply_timeout)

  @doc """
  Makes the pushed modules on the target the ones in `modules`: sends those that are new or
  changed, and deletes those that are gone from here.

  `:ok` means that the target now runs exactly these. It reports the MD5 of each module as its VM has
  it after loading, and that is compared with the one here.
  """
  @spec push(connection(), Manifest.modules()) :: {:ok, summary()} | {:error, error()}
  def push(connection, modules) do
    with {:ok, remote} <- manifest(connection) do
      case Diff.compute(remote, Manifest.hashes(modules)) do
        %Diff{send: [], delete: []} -> {:ok, %{loaded: [], deleted: []}}
        %Diff{} = diff -> send_push(connection.socket, diff, Manifest.digest(remote), modules)
      end
    end
  end

  defp send_push(socket, diff, base, modules) do
    sent =
      for name <- diff.send do
        beam = modules[name].beam
        %{name: name, sha256: :crypto.hash(:sha256, beam), beam: beam}
      end

    push = {:push, %{base: base, modules: sent, delete: diff.delete}}
    answers = [:push_reply, :push_refused, :push_outdated]

    case request(socket, push, answers, @push_timeout) do
      {:ok, %{loaded: _} = reply} -> check_reply(reply, diff, modules)
      {:ok, %{}} -> {:error, :target_changed}
      {:ok, problems} -> {:error, {:refused, problems}}
      {:error, _reason} = error -> error
    end
  end

  defp check_reply(reply, diff, modules) do
    {right, wrong} =
      Enum.split_with(reply.loaded, fn {name, md5} -> modules[name][:md5] == md5 end)

    loaded = Enum.map(right, fn {name, _md5} -> name end)
    explained = reply.not_loaded ++ Enum.map(wrong, &{elem(&1, 0), "the target runs other code"})
    silent = diff.send -- (loaded ++ Enum.map(explained, &elem(&1, 0)))

    problems =
      explained ++
        Enum.map(silent, &{&1, "the target didn't say what became of it"}) ++
        Enum.map(diff.delete -- reply.deleted, &{&1, "the target still has it"})

    summary = %{loaded: loaded, deleted: reply.deleted}
    if problems == [], do: {:ok, summary}, else: {:error, {:incomplete, summary, problems}}
  end

  defp open(%{address: address, port: port, fingerprint: fingerprint}, identity) do
    # A Mix task may be all that runs, and hob_dev is a dependency with `runtime: false`.
    {:ok, _started} = Application.ensure_all_started(:ssl)

    options =
      Identity.tls_options(identity, &(&1 == fingerprint)) ++
        [
          :binary,
          active: false,
          # The question right after the handshake would otherwise wait 40 ms for an acknowledgement.
          nodelay: true,
          # There is no name to check: the key is the name.
          server_name_indication: :disable,
          send_timeout: @send_timeout,
          send_timeout_close: true
        ]

    case :ssl.connect(address, port, options, @connect_timeout) do
      {:ok, socket} -> {:ok, socket}
      {:error, {:tls_alert, {:unknown_ca, _text}}} -> {:error, :wrong_key}
      {:error, reason} -> {:error, {:connect, reason}}
    end
  end

  # In TLS 1.3 a client is connected before the server has looked at its certificate. So a refusal
  # shows up here, when the first answer doesn't come.
  defp first_request(socket, message, answer) do
    case request(socket, message, [answer], @reply_timeout) do
      # `:einval` if the refusal was here before the question was sent.
      {:error, {:no_answer, reason}} when reason in [:closed, :einval] -> {:error, :not_trusted}
      {:error, {:no_answer, {:tls_alert, _alert}}} -> {:error, :not_trusted}
      result -> result
    end
  end

  # The body of the answer, which is one of the `answers` kinds.
  defp request(socket, message, answers, timeout) do
    with {:ok, frame} <- Protocol.encode(message),
         {:ok, body} <- exchange(socket, frame, answers, timeout) do
      {:ok, body}
    else
      {:error, _reason} = error ->
        :ssl.close(socket)
        error
    end
  end

  defp exchange(socket, frame, answers, timeout) do
    with :ok <- :ssl.send(socket, frame),
         {:ok, {kind, body}} <- Protocol.recv_message(socket, [:failure | answers], timeout) do
      if kind == :failure, do: {:error, {:no_answer, body}}, else: {:ok, body}
    else
      {:error, reason} -> {:error, explain(reason)}
    end
  end

  defp explain({:protocol_version, theirs, ours}) do
    text =
      "The two hob_dev versions don't understand each other: the target speaks protocol " <>
        "#{theirs}, this machine #{ours}. Install the same version on both"

    {:version_mismatch, [text]}
  end

  defp explain(reason), do: {:no_answer, reason}
end
