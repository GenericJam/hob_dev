defmodule HobDev.Push do
  @moduledoc """
  The development machine's side: pairs with a target that runs `HobDev.Host`, and sends it the
  modules that changed.

      {:ok, identity} = HobDev.Push.Identity.load_or_create(path)
      {:ok, target} = HobDev.Push.pair({{192, 168, 1, 20}, 4040}, "ivory tunnel goat", identity, "laptop")

      {:ok, modules} = HobDev.Push.Manifest.from_dirs(["_build/dev/lib/my_app/ebin"])
      {:ok, connection} = HobDev.Push.connect(target, identity)
      {:ok, %{loaded: _, deleted: _}} = HobDev.Push.push(connection, modules)

  The connection stays open after `:ok` and after an answer that says no: `{:refused, _}`,
  `{:incomplete, _, _}` and `:target_changed`. After every other error it is closed, because an answer
  that comes late would be taken for the answer to the next question. Then connect again. A target has 16
  places, so close a connection that isn't needed any more.
  """

  alias HobDev.Push.{Address, Build, Diff, Identity, Manifest, PairingWords, Protocol, Srp}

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

  @typedoc """
  `notes` are differences between the two machines that don't matter to a push. `missing` is what the app
  needs there and a push can't bring. `apps` are those whose modules the target has from its own build.
  """
  @type connection :: %{
          socket: :ssl.sslsocket(),
          notes: [String.t()],
          missing: [String.t()],
          apps: [String.t()]
        }

  @typedoc "`left` are modules that are only there, in the target's own build. They stay."
  @type summary :: %{loaded: [String.t()], deleted: [String.t()], left: [String.t()]}

  @typedoc """
  Why nothing was sent, or what became of it:

  - `{:unknown_words, words}`, `{:not_three_words, count}`, `:invalid_words`, `:invalid_label`,
    `:invalid_address`, `{:not_private, address}`: the arguments. Nothing was sent, and no try was used.
  - `{:connect, reason}`: there was no connection. If it is `:closed` or `:econnreset`, the target may have no
    place left: it gives four to one address. One is free again a moment after a connection is closed.
  - `:wrong_key`: what answered isn't the target. Nothing was sent to it.
  - `:not_trusted`: the target hung up without an answer. It doesn't trust this machine's key, or its
    pairing has closed.
  - `{:not_paired, reason}`: what answered says no, for one of the reasons in
    `t:HobDev.Push.Protocol.refusal/0`. It hasn't proved that it is the target.
  - `:unproven`: what answered didn't show that it knows the words, so it isn't trusted. See `pair/4`.
  - `{:version_mismatch, texts}`: what differs, and what to do.
  - `{:too_large, size, max}`: the push is more than one message can hold. Nothing was sent.
  - `:target_changed`: another push came between the look at the target and this one. It changed nothing.
    Push again, if this machine's modules are the ones to have.
  - `{:refused, problems}`: the target found something wrong with these modules and changed nothing.
  - `{:incomplete, summary, problems}`: the target loaded what `summary` says, but not these.
  - `{:no_answer, reason}`: the connection failed after the question was sent. For a push that means
    it isn't known whether it was loaded. Connect again and compare: a push sends what is missing. After a
    pairing the target may trust this machine already, though this one doesn't know it. Open another
    pairing, or take that back with `HobDev.Host.forget/2`.
  """
  @type error ::
          {:unknown_words, [String.t()]}
          | {:not_three_words, non_neg_integer()}
          | :invalid_words
          | :invalid_label
          | :invalid_address
          | {:not_private, term()}
          | :unproven
          | :wrong_key
          | :not_trusted
          | {:not_paired, Protocol.refusal()}
          | {:version_mismatch, [String.t()]}
          | {:too_large, pos_integer(), pos_integer()}
          | :target_changed
          | {:refused, [Protocol.named_text()]}
          | {:incomplete, summary(), [Protocol.named_text()]}
          | {:no_answer, term()}
          | {:connect, term()}

  @doc """
  Pairs with the target at `address`, which shows `words`. `label` is the name it will list this machine
  under.

  This machine doesn't know the target's key yet, so it talks to whatever answers there, and trusts it only
  once it has shown that it knows the words too. Until then it tells it nothing but `label`, and nothing a
  guess at the words could be checked against, except for the one guess that a false target has to make
  beforehand.

  Each call gives a false target that one guess, and nothing counts the calls: the real target doesn't see
  them. A false target can also answer `:wrong_words` to the right ones. So call this only when a person
  has typed the words, never again by itself. If words that were typed correctly are refused twice, stop:
  another machine may be answering in the target's place. Try on another network.

  Keep the target that is returned: it is what `connect/3` needs, and the words work once. The system it runs
  on is returned too, for a name.
  """
  @spec pair({:inet.ip_address(), :inet.port_number()}, String.t(), Identity.t(), String.t()) ::
          {:ok, target(), Protocol.system()} | {:error, error()}
  def pair(address_and_port, words, identity, label) do
    # Arguments that match no clause are printed with the error, and the words would be among them.
    with {:ok, {address, port}} <- check_address(address_and_port),
         {:ok, words} <- PairingWords.parse(words),
         :ok <- check_label(label),
         {:ok, socket} <- open(address, port, identity, fn _any -> true end) do
      result = prove(socket, words, identity, label)
      :ssl.close(socket)

      with {:ok, fingerprint, system} <- result,
           do: {:ok, %{address: address, port: port, fingerprint: fingerprint}, system}
    end
  end

  defp prove(socket, words, identity, label) do
    {a, _private} = keys = Srp.client_keys()

    with {:ok, certificate} <- peer_certificate(socket),
         host = Identity.fingerprint(certificate),
         {:ok, %{salt: salt, b: b}} <-
           first_request(socket, {:pair_start, %{a: a}}, [:pair_challenge, :pair_reply]),
         {:ok, key} <- Srp.client_key(words, salt, keys, b),
         exchange = %{host: host, client: identity.fingerprint, a: a, b: b},
         proof = Srp.client_proof(key, exchange, label),
         message = {:pair_proof, %{proof: proof, label: label}},
         {:ok, %{proof: answer, system: system}} <-
           request(socket, message, [:pair_reply], @reply_timeout),
         true <- :crypto.hash_equals(answer, Srp.host_proof(key, exchange, proof)) do
      {:ok, host, system}
    else
      {:ok, %{refusal: refusal}} -> {:error, {:not_paired, refusal}}
      # Text from a machine that hasn't proved anything. It could be made to mislead whoever reads it.
      {:error, {:no_answer, text}} when is_binary(text) -> {:error, {:no_answer, :not_understood}}
      {:error, _reason} = error -> error
      _wrong_proof_or_value -> {:error, :unproven}
    end
  end

  defp peer_certificate(socket) do
    with {:error, _gone} <- :ssl.peercert(socket), do: {:error, :not_trusted}
  end

  defp check_address({address, port} = both) when port in 1..65_535,
    do: if(:inet.is_ip_address(address), do: {:ok, both}, else: {:error, :invalid_address})

  defp check_address(_other), do: {:error, :invalid_address}

  defp check_label(label), do: if(Protocol.label?(label), do: :ok, else: {:error, :invalid_label})

  @doc """
  Connects to a paired target and compares versions.

  `build` is the app that is going to be pushed. The target has to run the same.
  """
  @spec connect(target(), Identity.t(), Build.t()) :: {:ok, connection()} | {:error, error()}
  def connect(target, %Identity{} = identity, build \\ %Build{}) do
    %{address: address, port: port, fingerprint: fingerprint} = target

    with {:ok, socket} <- open(address, port, identity, &(&1 == fingerprint)),
         {:ok, reply} <- first_request(socket, {:hello, Build.version(build)}, [:hello_reply]) do
      if reply.accepted? do
        {:ok,
         %{
           socket: socket,
           notes: reply.texts,
           missing: reply.missing,
           apps: reply.apps
         }}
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

  @doc "The app's modules as the target has them: of its own build, with what pushes changed since."
  @spec manifest(connection()) :: {:ok, Manifest.t()} | {:error, error()}
  def manifest(connection) do
    with {:ok, %{modules: modules}} <- ask_manifest(connection), do: {:ok, modules}
  end

  defp ask_manifest(%{socket: socket}),
    do: request(socket, {:manifest_request, %{}}, [:manifest], @reply_timeout)

  @doc """
  Makes the app's modules on the target the ones in `modules`: sends those that are new or changed, and
  deletes those that an earlier push brought and that are gone from here.

  `:ok` means that the target now runs all of these. What else it has of its own build is in `left`. It
  reports the MD5 of each module as its VM has it after loading, and that is compared with the one here.
  """
  @spec push(connection(), Manifest.modules()) :: {:ok, summary()} | {:error, error()}
  def push(connection, modules) do
    with {:ok, %{modules: remote, built: built}} <- ask_manifest(connection) do
      case Diff.compute(remote, Manifest.hashes(modules), built) do
        %Diff{send: [], delete: [], left: left} -> {:ok, %{loaded: [], deleted: [], left: left}}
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

    summary = %{loaded: loaded, deleted: reply.deleted, left: diff.left}
    if problems == [], do: {:ok, summary}, else: {:error, {:incomplete, summary, problems}}
  end

  defp open(address, port, identity, trusted?) do
    # A Mix task may be all that runs, and hob_dev is a dependency with `runtime: false`.
    {:ok, _started} = Application.ensure_all_started(:ssl)

    options =
      Identity.tls_options(identity, trusted?) ++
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

    # Nothing of ours is on the internet, so an address there is a mistake.
    with true <- Address.kind(address) != :other,
         {:ok, socket} <- :ssl.connect(address, port, options, @connect_timeout) do
      {:ok, socket}
    else
      false -> {:error, {:not_private, address}}
      {:error, {:tls_alert, {:unknown_ca, _text}}} -> {:error, :wrong_key}
      {:error, reason} -> {:error, {:connect, reason}}
    end
  end

  # In TLS 1.3 a client is connected before the server has looked at its certificate. So a refusal
  # shows up here, when the first answer doesn't come.
  defp first_request(socket, message, answers) do
    case request(socket, message, answers, @reply_timeout) do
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
