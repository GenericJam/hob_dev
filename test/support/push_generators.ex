defmodule HobDev.TestSupport.PushGenerators do
  @moduledoc false

  use ExUnitProperties

  alias HobDev.Push.{Manifest, Version}

  def hex_string(bytes) do
    StreamData.binary(length: bytes)
    |> StreamData.map(&Base.encode16(&1, case: :lower))
  end

  def module_name do
    StreamData.string(:alphanumeric, min_length: 1, max_length: 24)
    |> StreamData.map(&("Elixir.Sample." <> &1))
  end

  def app_name do
    StreamData.string([?a..?z, ?0..?9, ?_], min_length: 1, max_length: 16)
  end

  def safe_text(max_len \\ 64) do
    StreamData.string(:printable, max_length: max_len)
  end

  def manifest_entry do
    StreamData.fixed_map(%{
      hash: hex_string(32),
      raw_hash: hex_string(32),
      md5: hex_string(16),
      size: StreamData.integer(0..100_000),
      app: app_name(),
      loads_nif: StreamData.boolean()
    })
  end

  def manifest(max_entries \\ 12) do
    StreamData.map_of(module_name(), manifest_entry(), max_length: max_entries)
    |> StreamData.map(&Manifest.new/1)
  end

  def native_lib do
    StreamData.one_of([
      StreamData.constant(nil),
      StreamData.fixed_map(%{
        version: safe_text(16),
        variant: safe_text(24),
        sources_digest: hex_string(16)
      })
    ])
  end

  def version do
    StreamData.fixed_map(%{
      protocol: StreamData.integer(1..5),
      otp_release: StreamData.integer(25..35) |> StreamData.map(&to_string/1),
      elixir:
        StreamData.tuple({
          StreamData.integer(1..2),
          StreamData.integer(14..22),
          StreamData.integer(0..9)
        })
        |> StreamData.map(fn {maj, min, patch} -> "#{maj}.#{min}.#{patch}" end),
      nif_version:
        StreamData.tuple({StreamData.constant(2), StreamData.integer(15..20)})
        |> StreamData.map(fn {maj, min} -> "#{maj}.#{min}" end),
      arch:
        StreamData.member_of([
          "x86_64-pc-linux-gnu",
          "aarch64-apple-darwin",
          "x86_64-pc-windows-msvc"
        ]),
      native_lib: native_lib()
    })
    |> StreamData.map(&struct!(Version, &1))
  end

  def mismatch do
    StreamData.fixed_map(%{
      field: safe_text(24),
      expected: safe_text(32),
      actual: safe_text(32),
      severity: StreamData.member_of([:warning, :error]),
      message: safe_text(64)
    })
  end

  def module_payload do
    StreamData.fixed_map(%{
      name: module_name(),
      app: app_name(),
      hash: hex_string(32),
      raw_hash: hex_string(32),
      md5: hex_string(16),
      loads_nif: StreamData.boolean(),
      beam: StreamData.binary(max_length: 128)
    })
  end

  def name_reason do
    StreamData.tuple({module_name(), safe_text(40)})
  end

  def status_module do
    StreamData.tuple({
      module_name(),
      StreamData.one_of([StreamData.constant(nil), hex_string(16)])
    })
  end

  def protocol_message do
    StreamData.one_of([
      StreamData.tuple({
        StreamData.constant(:pair_request),
        StreamData.fixed_map(%{
          proof: StreamData.binary(length: 32),
          label: safe_text(24)
        })
      }),
      StreamData.tuple({
        StreamData.constant(:pair_response),
        StreamData.fixed_map(%{
          ok: StreamData.boolean(),
          message: safe_text(40)
        })
      }),
      StreamData.tuple({StreamData.constant(:hello), version()}),
      StreamData.tuple({
        StreamData.constant(:hello_reply),
        StreamData.fixed_map(%{
          status: StreamData.member_of([:ok, :warning, :error]),
          version: version(),
          mismatches: StreamData.list_of(mismatch(), max_length: 4)
        })
      }),
      StreamData.constant({:manifest_request, %{}}),
      StreamData.tuple({
        StreamData.constant(:manifest_response),
        StreamData.fixed_map(%{manifest: manifest(6)})
      }),
      StreamData.tuple({
        StreamData.constant(:push_modules),
        StreamData.fixed_map(%{modules: StreamData.list_of(module_payload(), max_length: 4)})
      }),
      StreamData.tuple({
        StreamData.constant(:delete_modules),
        StreamData.fixed_map(%{names: StreamData.list_of(module_name(), max_length: 5)})
      }),
      StreamData.tuple({
        StreamData.constant(:apply_response),
        StreamData.fixed_map(%{
          loaded: StreamData.list_of(module_name(), max_length: 4),
          skipped: StreamData.list_of(module_name(), max_length: 4),
          deleted: StreamData.list_of(module_name(), max_length: 4),
          not_reloaded: StreamData.list_of(name_reason(), max_length: 3),
          failed: StreamData.list_of(name_reason(), max_length: 3)
        })
      }),
      StreamData.tuple({
        StreamData.constant(:error),
        StreamData.fixed_map(%{
          code: safe_text(20),
          message: safe_text(48)
        })
      }),
      StreamData.constant({:status_request, %{}}),
      StreamData.tuple({
        StreamData.constant(:status_response),
        StreamData.fixed_map(%{
          version: version(),
          trusted_peers: StreamData.integer(0..100),
          modules: StreamData.list_of(status_module(), max_length: 6)
        })
      })
    ])
  end
end
