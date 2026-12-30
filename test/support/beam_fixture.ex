defmodule HobDev.TestSupport.BeamFixture do
  @moduledoc false

  alias HobDev.Push.{BeamFile, Manifest}

  @doc "A module name no other test uses, because tests compile at the same time in one VM."
  def unique_name(base), do: "Elixir.HobDev.Fixture.#{base}#{System.unique_integer([:positive])}"

  @doc "Compiles one module and takes it out of this VM again. Returns its name and its code."
  def compile(source, file \\ "fixture.ex") do
    # `mix test` turns these off for what is compiled at run time. `mix compile` has them on.
    Code.put_compiler_option(:docs, true)
    Code.put_compiler_option(:debug_info, true)
    [{module, beam}] = Code.compile_string(source, file)
    :code.purge(module)
    :code.delete(module)
    {Atom.to_string(module), beam}
  end

  @doc """
  Compiles an empty module of any name without loading it: `Enum` must not be replaced here.
  """
  def compile_empty(module) do
    {:ok, ^module, beam} = :compile.forms([{:attribute, 1, :module, module}], [:binary])
    {Atom.to_string(module), beam}
  end

  @doc "What `value/2` compiles to, but faster and without loading it, for tests that need hundreds."
  def compile_value(name, value) do
    forms = [
      {:attribute, 1, :module, String.to_atom(name)},
      {:attribute, 1, :export, [value: 0]},
      {:function, 1, :value, 0, [{:clause, 1, [], [], [:erl_parse.abstract(value)]}]}
    ]

    {:ok, _module, beam} = :compile.forms(forms, [:binary])
    {name, beam}
  end

  @doc "Sources as `HobDev.Push.Manifest.from_dirs/1` returns compiled modules."
  def modules(sources) do
    sources |> Enum.map(&compile/1) |> entries()
  end

  def entries(compiled) do
    Map.new(compiled, fn {name, beam} ->
      {:ok, %{chunks: chunks}} = BeamFile.read(beam)
      {:ok, {_module, md5}} = :beam_lib.md5(beam)
      {name, %{hash: Manifest.content_hash(chunks), md5: md5, beam: beam}}
    end)
  end

  @doc "What goes on the wire for a compiled module."
  def sent({name, beam}), do: %{name: name, sha256: :crypto.hash(:sha256, beam), beam: beam}

  def value(name, value), do: "defmodule #{name} do\n  def value, do: #{inspect(value)}\nend"

  def counter(name, tag) do
    """
    defmodule #{name} do
      use GenServer

      @impl GenServer
      def init(count), do: {:ok, count}

      @impl GenServer
      def handle_call(:add, _from, count), do: {:reply, count + 1, count + 1}
      def handle_call(:read, _from, count), do: {:reply, {#{inspect(tag)}, count}, count}
    end
    """
  end

  @doc "A process in `loop/0` never leaves the version of the module it started in."
  def looping(name, value) do
    """
    defmodule #{name} do
      def value, do: #{inspect(value)}

      def loop do
        receive do
          :stop -> :ok
        end

        loop()
      end
    end
    """
  end

  def native(name, value) do
    """
    defmodule #{name} do
      def value, do: #{inspect(value)}
      def load, do: :erlang.load_nif(~c"/nonexistent", 0)
    end
    """
  end

  def on_load(name, result) do
    """
    defmodule #{name} do
      @on_load :start
      def start, do: #{inspect(result)}
      def value, do: :loaded
    end
    """
  end
end
