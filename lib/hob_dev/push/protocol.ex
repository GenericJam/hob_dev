defmodule HobDev.Push.Protocol do
  @moduledoc """
  The messages between `HobDev.Push` and `HobDev.Host`, and how they travel.

  Every message is one frame:

      <<"HOBP", version::8, kind::8, size::32, payload::binary-size(size)>>

  A reader names the kinds it is willing to take. Each kind has a largest size, and both are checked
  on the ten bytes of the header, before a byte of the payload is read. So a peer that may only
  ask to be paired can't make the other side hold more than two small messages.

  Payloads are read field by field. Nothing in them becomes an Erlang term by itself, and names of
  modules stay strings here.

  The header keeps its shape when `version` changes, so that each side can tell the other apart.
  """

  alias HobDev.Push.{Manifest, Srp, Version}

  @magic "HOBP"
  @version 3
  @header_size 10

  # Real builds of large apps had up to 3,700 modules and 48 MiB of them.
  @max_modules 10_000
  @max_payload 64 * 1024 * 1024

  # An atom has at most 255 characters of at most four bytes.
  @max_name 1020
  @max_text 512
  @max_label 64
  @public_size Srp.public_size()

  # Enough for 10,000 modules with the longest names and texts.
  @max_listing 16 * 1024 * 1024

  # kind: {code, largest payload}
  @kinds %{
    pair_start: {1, 256},
    pair_challenge: {2, 272},
    pair_proof: {3, 98},
    pair_reply: {4, 34},
    hello: {5, 256 * 1024},
    hello_reply: {6, 512 * 1024},
    manifest_request: {7, 0},
    manifest: {8, @max_listing},
    push: {9, @max_payload},
    push_reply: {10, @max_listing},
    push_refused: {11, @max_listing},
    push_outdated: {12, 0},
    failure: {13, 1024}
  }

  # Numbers and no text: the client reads this from a machine that hasn't proved anything yet.
  @refusals %{
    no_pairing: 1,
    time_over: 2,
    other_words: 3,
    wrong_words: 4,
    last_try: 5,
    not_saved: 6
  }
  @refusal_by_code Map.new(@refusals, fn {refusal, code} -> {code, refusal} end)

  @systems %{other: 0, linux: 1, macos: 2, windows: 3}
  @system_by_code Map.new(@systems, fn {system, code} -> {code, system} end)

  @by_code Map.new(@kinds, fn {kind, {code, limit}} -> {code, {kind, limit}} end)

  # A payload of the largest size gets this long to arrive.
  @payload_timeout 60_000

  @type kind ::
          :pair_start
          | :pair_challenge
          | :pair_proof
          | :pair_reply
          | :hello
          | :hello_reply
          | :manifest_request
          | :manifest
          | :push
          | :push_reply
          | :push_refused
          | :push_outdated
          | :failure

  @typedoc """
  Why a target doesn't pair:

  - `:no_pairing`: none is open;
  - `:time_over`: the five minutes are over;
  - `:other_words`: the target shows other words now;
  - `:wrong_words`: the words are wrong;
  - `:last_try`: they are wrong, and that was the fifth time, so the pairing is over;
  - `:not_saved`: they are right, but the target couldn't write down the new key. Its log says why.
  """
  @type refusal ::
          :no_pairing | :time_over | :other_words | :wrong_words | :last_try | :not_saved

  @type system :: :linux | :macos | :windows | :other

  @type named_text :: {name :: String.t(), text :: String.t()}

  @type message ::
          {:pair_start, %{a: binary()}}
          | {:pair_challenge, %{salt: <<_::128>>, b: binary()}}
          | {:pair_proof, %{proof: <<_::256>>, label: String.t()}}
          | {:pair_reply, %{proof: <<_::256>>, system: system()} | %{refusal: refusal()}}
          | {:hello, Version.t()}
          | {:hello_reply, hello_reply()}
          | {:manifest_request, %{}}
          | {:manifest, %{modules: Manifest.t(), built: [String.t()]}}
          | {:push, push()}
          | {:push_reply,
             %{
               loaded: [{String.t(), md5 :: <<_::128>>}],
               deleted: [String.t()],
               not_loaded: [named_text()]
             }}
          | {:push_refused, [named_text()]}
          | {:push_outdated, %{}}
          | {:failure, String.t()}

  @typedoc """
  `texts` are the notes, or the problems if not `accepted?`. `missing` is what a push can't bring.
  `apps` are those whose modules the target has from its own build and lets a push replace.
  """
  @type hello_reply :: %{
          accepted?: boolean(),
          apps: [String.t()],
          texts: [String.t()],
          missing: [String.t()]
        }

  @typedoc """
  `base` is the `HobDev.Push.Manifest.digest/1` of the modules the target had when it was asked. The push
  is only right for a target that still has these.
  """
  @type push :: %{base: <<_::256>>, modules: [sent_module()], delete: [String.t()]}

  @typedoc "`sha256` is of the bytes in `beam`."
  @type sent_module :: %{name: String.t(), sha256: <<_::256>>, beam: binary()}

  @type error ::
          :closed
          | :timeout
          | :not_hob
          | :unknown_kind
          | {:unexpected, kind()}
          | {:protocol_version, theirs :: byte(), ours :: byte()}
          | {:too_large, size :: non_neg_integer(), max :: non_neg_integer()}
          | {:malformed, kind()}
          | {:tls_alert, term()}
          | :inet.posix()

  @doc "Every kind of message."
  @spec kinds() :: [kind()]
  def kinds, do: Map.keys(@kinds)

  @doc "Every reason not to pair."
  @spec refusals() :: [refusal()]
  def refusals, do: Map.keys(@refusals)

  @doc "Every system a target may say it runs on."
  @spec systems() :: [system()]
  def systems, do: Map.keys(@systems)

  @doc "The size of a frame's header in bytes."
  @spec header_size() :: pos_integer()
  def header_size, do: @header_size

  @doc "Whether `label` can name a machine: 1 to 64 bytes, without control characters."
  @spec label?(term()) :: boolean()
  def label?(label) do
    is_binary(label) and byte_size(label) in 1..@max_label and String.valid?(label) and
      label =~ ~r/\A[^\p{C}]+\z/u
  end

  @doc "Sends one message. An error from `encode/1` means that nothing was sent."
  @spec send_message(:ssl.sslsocket(), message()) :: :ok | {:error, error()}
  def send_message(socket, message) do
    with {:ok, frame} <- encode(message), do: :ssl.send(socket, frame)
  end

  @doc """
  Waits up to `wait` milliseconds for a message of one of the `allowed` kinds.

  After an error other than `:timeout` there is no telling where the next frame begins, so the
  connection has to be closed.
  """
  @spec recv_message(:ssl.sslsocket(), [kind()], timeout()) ::
          {:ok, message()} | {:error, error()}
  def recv_message(socket, allowed, wait) do
    with {:ok, header} <- :ssl.recv(socket, @header_size, wait),
         {:ok, kind, size} <- decode_header(header, allowed),
         {:ok, payload} <- recv_payload(socket, size),
         do: decode(kind, payload)
  end

  # `:ssl.recv/3` takes a length of 0 to mean "whatever has arrived".
  defp recv_payload(_socket, 0), do: {:ok, <<>>}
  defp recv_payload(socket, size), do: :ssl.recv(socket, size, @payload_timeout)

  @doc "Reads a header: which message follows, and how long it is."
  @spec decode_header(<<_::80>>, [kind()]) ::
          {:ok, kind(), non_neg_integer()} | {:error, error()}
  def decode_header(<<@magic, @version, code, size::32>>, allowed) do
    case @by_code do
      %{^code => {kind, limit}} ->
        cond do
          kind not in allowed -> {:error, {:unexpected, kind}}
          size > limit -> {:error, {:too_large, size, limit}}
          true -> {:ok, kind, size}
        end

      _unknown ->
        {:error, :unknown_kind}
    end
  end

  def decode_header(<<@magic, version, _code, _size::32>>, _allowed),
    do: {:error, {:protocol_version, version, @version}}

  def decode_header(<<_header::binary-size(@header_size)>>, _allowed), do: {:error, :not_hob}

  @doc "Makes the frame for a message."
  @spec encode(message()) ::
          {:ok, iodata()} | {:error, {:too_large, pos_integer(), pos_integer()}}
  def encode({kind, body}) do
    {code, limit} = Map.fetch!(@kinds, kind)
    payload = payload(kind, body)
    size = IO.iodata_length(payload)

    if size <= limit,
      do: {:ok, [<<@magic, @version, code, size::32>> | payload]},
      else: {:error, {:too_large, size, limit}}
  end

  @doc "Reads the payload of a message of the given kind."
  @spec decode(kind(), binary()) :: {:ok, message()} | {:error, {:malformed, kind()}}
  def decode(kind, payload) do
    case body(kind, payload) do
      {:ok, body, <<>>} -> {:ok, {kind, body}}
      _wrong -> {:error, {:malformed, kind}}
    end
  end

  # Writing. What is written here comes from this program, so a value that doesn't fit is a mistake
  # in it and raises. Texts are the exception: they may quote a long path, and are cut.

  defp payload(:pair_start, %{a: <<a::binary-size(@public_size)>>}), do: a

  defp payload(:pair_challenge, %{
         salt: <<salt::binary-size(16)>>,
         b: <<b::binary-size(@public_size)>>
       }),
       do: [salt, b]

  defp payload(:pair_proof, %{proof: <<proof::binary-size(32)>>, label: label}),
    do: [proof, string(label, @max_label)]

  defp payload(:pair_reply, %{proof: <<proof::binary-size(32)>>, system: system}),
    do: [flag(true), proof, Map.fetch!(@systems, system)]

  defp payload(:pair_reply, %{refusal: refusal}),
    do: [flag(false), Map.fetch!(@refusals, refusal)]

  defp payload(:hello, %Version{project: <<project::binary-size(32)>>} = version) do
    [
      text(version.otp),
      text(version.elixir),
      optional(version.native, &[text(&1.version), text(&1.variant), text(&1.sources)]),
      optional(version.app, &name/1),
      project,
      hashes(version.deps),
      hashes(version.left_out)
    ]
  end

  defp payload(:hello_reply, reply) do
    [
      flag(reply.accepted?),
      list(reply.apps, &name/1),
      list(reply.texts, &text/1),
      list(reply.missing, &text/1)
    ]
  end

  defp payload(kind, %{}) when kind in [:manifest_request, :push_outdated], do: []

  defp payload(:manifest, %{modules: modules, built: built}) do
    built = MapSet.new(built)

    list(modules, fn {name, <<hash::binary-size(32)>>} ->
      [name(name), flag(name in built), hash]
    end)
  end

  defp payload(:push, %{base: <<base::binary-size(32)>>, modules: modules, delete: delete}) do
    [
      base,
      list(delete, &name/1),
      list(modules, fn %{name: name, sha256: <<sha256::binary-size(32)>>, beam: beam} ->
        [name(name), sha256, <<byte_size(beam)::32>>, beam]
      end)
    ]
  end

  defp payload(:push_reply, %{loaded: loaded, deleted: deleted, not_loaded: not_loaded}) do
    [
      list(loaded, fn {name, <<md5::binary-size(16)>>} -> [name(name), md5] end),
      list(deleted, &name/1),
      list(not_loaded, &named_text/1)
    ]
  end

  defp payload(:push_refused, problems), do: list(problems, &named_text/1)
  defp payload(:failure, text), do: text(text)

  defp hashes(map),
    do: list(map, fn {name, <<hash::binary-size(32)>>} -> [name(name), hash] end)

  defp optional(nil, _encode), do: flag(false)
  defp optional(value, encode), do: [flag(true) | encode.(value)]

  defp named_text({name, text}), do: [name(name), text(text)]
  defp name(name), do: string(name, @max_name)
  defp text(text), do: text |> String.byte_slice(0, @max_text) |> string(@max_text)

  defp string(string, limit) when byte_size(string) <= limit,
    do: [<<byte_size(string)::16>>, string]

  defp list(items, encode), do: [<<Enum.count(items)::32>> | Enum.map(items, encode)]

  defp flag(true), do: 1
  defp flag(false), do: 0

  # Reading. Each function returns what it read and the rest, or `:error`.

  defp body(:pair_start, <<a::binary-size(@public_size), rest::binary>>), do: {:ok, %{a: a}, rest}

  defp body(
         :pair_challenge,
         <<salt::binary-size(16), b::binary-size(@public_size), rest::binary>>
       ),
       do: {:ok, %{salt: salt, b: b}, rest}

  defp body(:pair_proof, <<proof::binary-size(32), rest::binary>>) do
    with {:ok, label, rest} <- read_string(rest, @max_label),
         true <- label?(label),
         do: {:ok, %{proof: proof, label: label}, rest}
  end

  defp body(:pair_reply, <<1, proof::binary-size(32), code, rest::binary>>)
       when is_map_key(@system_by_code, code),
       do: {:ok, %{proof: proof, system: @system_by_code[code]}, rest}

  defp body(:pair_reply, <<0, code, rest::binary>>) when is_map_key(@refusal_by_code, code),
    do: {:ok, %{refusal: @refusal_by_code[code]}, rest}

  defp body(:hello, payload) do
    with {:ok, otp, rest} <- read_text(payload),
         {:ok, elixir, rest} <- read_text(rest),
         {:ok, native, rest} <- read_optional(rest, &read_native/1),
         {:ok, app, rest} <- read_optional(rest, &read_name/1),
         <<project::binary-size(32), rest::binary>> <- rest,
         {:ok, deps, rest} <- read_map(rest, &read_name_and(&1, 32)),
         {:ok, left_out, rest} <- read_map(rest, &read_name_and(&1, 32)) do
      {:ok,
       %Version{
         otp: otp,
         elixir: elixir,
         native: native,
         app: app,
         project: project,
         deps: deps,
         left_out: left_out
       }, rest}
    else
      _wrong -> :error
    end
  end

  defp body(:hello_reply, payload) do
    with {:ok, accepted?, rest} <- read_flag(payload),
         {:ok, apps, rest} <- read_list(rest, &read_name/1),
         {:ok, texts, rest} <- read_list(rest, &read_text/1),
         {:ok, missing, rest} <- read_list(rest, &read_text/1) do
      reply = %{accepted?: accepted?, apps: apps, texts: texts, missing: missing}
      {:ok, reply, rest}
    end
  end

  defp body(kind, rest) when kind in [:manifest_request, :push_outdated], do: {:ok, %{}, rest}

  defp body(:manifest, payload) do
    with {:ok, entries, rest} <- read_map(payload, &read_module_hash/1) do
      built = for {name, {true, _hash}} <- entries, do: name
      modules = Map.new(entries, fn {name, {_built?, hash}} -> {name, hash} end)
      {:ok, %{modules: modules, built: built}, rest}
    end
  end

  defp body(:push, <<base::binary-size(32), rest::binary>>) do
    with {:ok, delete, rest} <- read_list(rest, &read_name/1),
         {:ok, modules, rest} <- read_list(rest, &read_module/1),
         do: {:ok, %{base: base, modules: modules, delete: delete}, rest}
  end

  defp body(:push_reply, payload) do
    with {:ok, loaded, rest} <- read_list(payload, &read_name_and(&1, 16)),
         {:ok, deleted, rest} <- read_list(rest, &read_name/1),
         {:ok, not_loaded, rest} <- read_list(rest, &read_named_text/1),
         do: {:ok, %{loaded: loaded, deleted: deleted, not_loaded: not_loaded}, rest}
  end

  defp body(:push_refused, payload), do: read_list(payload, &read_named_text/1)
  defp body(:failure, payload), do: read_text(payload)
  defp body(_kind, _too_short), do: :error

  defp read_optional(<<0, rest::binary>>, _read), do: {:ok, nil, rest}
  defp read_optional(<<1, rest::binary>>, read), do: read.(rest)
  defp read_optional(_other, _read), do: :error

  defp read_native(payload) do
    with {:ok, version, rest} <- read_text(payload),
         {:ok, variant, rest} <- read_text(rest),
         {:ok, sources, rest} <- read_text(rest),
         do: {:ok, %{version: version, variant: variant, sources: sources}, rest}
  end

  defp read_module_hash(payload) do
    with {:ok, name, rest} <- read_name(payload),
         {:ok, built?, <<hash::binary-size(32), rest::binary>>} <- read_flag(rest) do
      {:ok, {name, {built?, hash}}, rest}
    else
      _wrong -> :error
    end
  end

  defp read_module(payload) do
    with {:ok, name, <<sha256::binary-size(32), size::32, rest::binary>>} <- read_name(payload),
         <<beam::binary-size(^size), rest::binary>> <- rest do
      {:ok, %{name: name, sha256: sha256, beam: beam}, rest}
    else
      _too_short -> :error
    end
  end

  defp read_name_and(payload, size) do
    case read_name(payload) do
      {:ok, name, <<bytes::binary-size(^size), rest::binary>>} -> {:ok, {name, bytes}, rest}
      _too_short -> :error
    end
  end

  defp read_named_text(payload) do
    with {:ok, name, rest} <- read_name(payload),
         {:ok, text, rest} <- read_text(rest),
         do: {:ok, {name, text}, rest}
  end

  defp read_name(payload), do: read_string(payload, @max_name)
  defp read_text(payload), do: read_string(payload, @max_text)

  # Copied, because a part of a binary longer than 64 bytes keeps all of it in memory: a module's name
  # in the host's manifest would hold on to the 64 MiB push it came in.
  defp read_string(<<size::16, string::binary-size(size), rest::binary>>, limit)
       when size <= limit do
    if String.valid?(string), do: {:ok, :binary.copy(string), rest}, else: :error
  end

  defp read_string(_too_short_or_long, _max), do: :error

  defp read_flag(<<0, rest::binary>>), do: {:ok, false, rest}
  defp read_flag(<<1, rest::binary>>), do: {:ok, true, rest}
  defp read_flag(_other), do: :error

  # A name that is there twice would leave open which of the two counts.
  defp read_map(payload, read) do
    with {:ok, entries, rest} <- read_list(payload, read),
         map = Map.new(entries),
         true <- map_size(map) == length(entries),
         do: {:ok, map, rest}
  end

  defp read_list(<<count::32, rest::binary>>, read) when count <= @max_modules,
    do: read_items(count, rest, read, [])

  defp read_list(_too_short_or_long, _read), do: :error

  defp read_items(0, rest, _read, items), do: {:ok, Enum.reverse(items), rest}

  defp read_items(count, payload, read, items) do
    with {:ok, item, rest} <- read.(payload),
         do: read_items(count - 1, rest, read, [item | items])
  end
end
