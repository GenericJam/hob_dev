defmodule HobDev.TestSupport.PushGenerators do
  @moduledoc false

  use ExUnitProperties

  alias HobDev.Push.{Protocol, Version}

  def fingerprint, do: map(binary(length: 32), &Base.encode16(&1, case: :lower))

  # Few names, so that two manifests have some in common.
  def module_name,
    do: map(string(?A..?F, min_length: 1, max_length: 2), &("Elixir.Sample." <> &1))

  # Few hashes, so that some of those are equal.
  def manifest do
    hash = map(integer(0..2), &<<&1::256>>)
    map(list_of({module_name(), hash}, max_length: 12), &Map.new/1)
  end

  def text, do: string(:printable, max_length: 60)
  def label, do: string([?a..?z, ?0..?9, ?\s, ?ü], min_length: 1, max_length: 30)

  def version do
    native = fixed_map(%{version: text(), variant: text(), sources: text()})

    gen all(
          otp <- text(),
          elixir <- text(),
          native <- one_of([constant(nil), native]),
          app <- one_of([constant(nil), text()])
        ) do
      %Version{otp: otp, elixir: elixir, native: native, app: app}
    end
  end

  # Few names and hashes, so that two machines have some in common.
  def deps do
    names = member_of(~w(ecto jason plug req))
    map(list_of({names, map(integer(0..2), &<<&1::256>>)}, max_length: 6), &Map.new/1)
  end

  def message do
    named_texts = list_of({module_name(), text()}, max_length: 4)
    names = list_of(module_name(), max_length: 4)

    module =
      fixed_map(%{
        name: module_name(),
        sha256: binary(length: 32),
        beam: binary(max_length: 80)
      })

    one_of([
      message(:pair_start, fixed_map(%{a: binary(length: 256)})),
      message(:pair_challenge, fixed_map(%{salt: binary(length: 16), b: binary(length: 256)})),
      message(:pair_proof, fixed_map(%{proof: binary(length: 32), label: label()})),
      message(
        :pair_reply,
        fixed_map(%{proof: binary(length: 32), system: member_of(Protocol.systems())})
      ),
      message(:pair_reply, fixed_map(%{refusal: member_of(Protocol.refusals())})),
      message(
        :hello,
        map({version(), deps(), deps()}, fn {version, deps, left_out} ->
          %{version | deps: deps, left_out: left_out}
        end)
      ),
      message(
        :hello_reply,
        fixed_map(%{
          accepted?: boolean(),
          apps: names,
          texts: list_of(text(), max_length: 4),
          missing: list_of(text(), max_length: 4)
        })
      ),
      message(:manifest_request, constant(%{})),
      message(
        :manifest,
        map({manifest(), manifest()}, fn {modules, other} ->
          %{modules: modules, built: Enum.filter(Map.keys(modules), &is_map_key(other, &1))}
        end)
      ),
      message(
        :push,
        fixed_map(%{
          base: binary(length: 32),
          modules: list_of(module, max_length: 3),
          delete: names
        })
      ),
      message(
        :push_reply,
        fixed_map(%{
          loaded: list_of({module_name(), binary(length: 16)}, max_length: 4),
          deleted: names,
          not_loaded: named_texts
        })
      ),
      message(:push_refused, named_texts),
      message(:push_outdated, constant(%{})),
      message(:failure, text())
    ])
  end

  defp message(kind, body), do: tuple({constant(kind), body})

  @doc """
  The bytes of a message with something wrong in them, or none. Random bytes alone would be turned
  away at the first one, and never reach the code that reads a message.
  """
  def damaged_frame do
    gen all(
          message <- message(),
          {:ok, frame} = Protocol.encode(message),
          frame = IO.iodata_to_binary(frame),
          at <- integer(0..(byte_size(frame) - 1)),
          bytes <- binary(max_length: 8),
          how <- member_of([:replace, :insert, :cut])
        ) do
      <<before::binary-size(^at), rest::binary>> = frame

      case how do
        :cut -> before
        :insert -> before <> bytes <> rest
        :replace -> before <> bytes <> binary_slice(rest, byte_size(bytes)..-1//1)
      end
    end
  end
end
