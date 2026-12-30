defmodule HobDev.Release.Notices.Runtime do
  @moduledoc """
  Erlang/OTP and Elixir in a release, and others' work inside them.

  Neither a release nor an installation of Erlang has these texts, so hob_dev brings them, in
  `priv/notices`. They were gathered from the sources of the versions below.
  """

  alias HobDev.Release.Notices.Text

  @otp "29.1.2"
  @erts "17.1.1"
  @elixir "1.20.1"

  @erlang_applications ~w(asn1 common_test compiler crypto debugger dialyzer diameter edoc eldap) ++
                         ~w(erl_interface et eunit ftp inets jinterface kernel megaco mnesia) ++
                         ~w(observer odbc os_mon parsetools public_key reltool runtime_tools sasl) ++
                         ~w(snmp ssh ssl stdlib syntax_tools tftp tools wx xmerl)

  @elixir_applications ~w(eex elixir ex_unit iex logger mix)

  # Those that aren't plain Apache-2.0.
  @licences %{
    "edoc" => "Apache-2.0 OR LGPL-2.1-or-later",
    "eunit" => "Apache-2.0 OR LGPL-2.1-or-later",
    "syntax_tools" => "Apache-2.0 OR LGPL-2.1-or-later",
    "eldap" => "MIT"
  }

  @zlib {"zlib", "Zlib", ["zlib.txt"]}

  # From the vendor.info files, the software bill of materials and the file headers of OTP's
  # source. What has no file here has no text there either, and is warned about.
  @parts %{
    "erts" => [
      {"AsmJit", "Zlib", ["asmjit.txt"]},
      {"PCRE2 10.47", "BSD-3-Clause WITH PCRE2-exception", ["pcre2.txt"]},
      {"Ryu", "Apache-2.0 OR BSL-1.0", ["ryu.txt"]},
      {"Ryu's to_chars from Microsoft's STL", "Apache-2.0 WITH LLVM-exception AND BSL-1.0",
       ["stl.txt", "ryu.txt"]},
      {"Zstandard 1.5.7", "BSD-3-Clause OR GPL-2.0-only", ["zstd.txt"]}
    ],
    "common_test" => [
      {"jQuery 4.0.0 and jQuery Migrate 4.0.2", "MIT", ["jquery.txt"]},
      # As its own README and the bill of materials' entry for the file say. vendor.info has
      # Zstandard's licence and copyright there.
      {"tablesorter 2.32", "MIT OR GPL-2.0-only", []}
    ],
    "eldap" => [{"the ASN.1 module of LDAP", "BSD-3-Clause", ["ietf.txt"]}],
    "parsetools" => [{"leex", "BSD-2-Clause", ["leex.txt"]}],
    "public_key" => [
      {"ASN.1 modules of the IETF", "BSD-3-Clause", ["ietf.txt"]},
      {"the ASN.1 module of PKCS #3", "a licence of its own", ["pkcs-3.txt"]},
      {"the ASN.1 module of PKCS #5", "a licence of its own", ["pkcs-5.txt"]},
      {"Diffie-Hellman groups", "BSD-2-Clause", ["moduli.txt"]}
    ],
    "megaco" => [{"ASN.1 modules from the H.248 standard", "unknown, says OTP's source", []}],
    "snmp" => [
      {"MIB modules of the IETF", "a licence of their own", ["mibs.txt"]},
      {"the MIB module SNMP-USM-HMAC-SHA2-MIB", "the IETF Trust's BSD licence", ["ietf-mib.txt"]}
    ],
    "stdlib" => [
      {"tables made from the Unicode Character Database 17.0.0", "Unicode-3.0",
       ["unicode-3.0.txt"]},
      {"random number algorithms", "CC0-1.0", ["rand.txt"]}
    ],
    "wx" => [
      {"documentation from wxWidgets", "the wxWindows Free Documentation Licence 3",
       ["wxwidgets-doc.txt"]},
      {"documentation from OpenGL", "SGI-B-2.0", ["opengl.txt"]},
      {"wxWidgets and the libraries it is built with, unless they are the system's",
       "licences of their own", []}
    ],
    "elixir" => [
      {"tables made from the Unicode Character Database",
       "the Unicode licence for data files and software", ["unicode-elixir.txt"]}
    ]
  }

  # Emulators and libraries are read in pieces of this many bytes. The last ones of a piece are
  # looked at again with the next, for a string that lies across the two.
  @piece 1_048_576
  @overlap 256

  @doc "The versions of OTP and Elixir whose notices hob_dev has."
  @spec versions() :: %{otp: String.t(), elixir: String.t()}
  def versions, do: %{otp: @otp, elixir: @elixir}

  @spec erlang?(String.t()) :: boolean()
  def erlang?(application), do: application in @erlang_applications

  @spec elixir?(String.t()) :: boolean()
  def elixir?(application), do: application in @elixir_applications

  @doc "Erlang's `applications` and its runtime system in the release, with warnings."
  @spec erlang(Path.t(), [{String.t(), String.t()}]) :: {[Text.item()], [String.t()]}
  def erlang(release_dir, applications) do
    runtime = for "erts-" <> version <- Enum.sort(File.ls!(release_dir)), do: {"erts", version}

    others =
      for {"erts", version} <- runtime, version != @erts do
        "The release has erts #{version}. hob_dev's notices for Erlang are those of OTP #{@otp} " <>
          "(erts #{@erts}), so what they say of its parts can be wrong."
      end

    {items, warnings} =
      Enum.map_reduce(runtime ++ applications, others, fn application, warnings ->
        {parts, more} = compiled_in(application, release_dir)
        {item, missing} = item(application, "Erlang/OTP", parts)
        {item, warnings ++ more ++ missing}
      end)

    {items, warnings}
  end

  @doc "Elixir's `applications` in the release, with warnings."
  @spec elixir([{String.t(), String.t()}]) :: {[Text.item()], [String.t()]}
  def elixir(applications) do
    others =
      for {"elixir", version} <- applications, version != @elixir do
        "The release has Elixir #{version}. hob_dev's notices for Elixir are those of #{@elixir}."
      end

    {Enum.map(applications, &(&1 |> item("Elixir", []) |> elem(0))), others}
  end

  defp item({name, version}, title, more_parts) do
    parts = Enum.sort(Map.get(@parts, name, []) ++ more_parts)

    missing =
      for {part, _licence, []} <- parts,
          do: "The notices have no licence text for a part of #{name} #{version}: #{part}."

    # eldap has no Apache-2.0 in it.
    file = if name == "eldap", do: "eldap.txt", else: "apache-2.0.txt"
    title = if name == "eldap", do: "eldap", else: title

    {%{
       name: name,
       version: version,
       licence: Map.get(@licences, name, "Apache-2.0"),
       complete?: true,
       texts: [{title, text(file)}],
       parts:
         for {part, licence, files} <- parts do
           %{name: part, licence: licence, texts: Enum.map(files, &{part, text(&1)})}
         end
     }, missing}
  end

  # Whether these two are in the app depends on who built Erlang: the ones for macOS and Windows
  # have OpenSSL inside, others use the system's. The strings are in the libraries' own code, not
  # in Erlang's, which has OpenSSL's version either way.
  defp compiled_in({"erts", version}, release_dir) do
    emulators =
      [release_dir, "erts-" <> version, "bin"]
      |> binaries()
      |> Enum.filter(&(&1 |> Path.basename() |> String.starts_with?("beam")))

    if Enum.any?(emulators, &match_in(&1, ~r/inflate \d[\d.]* Copyright/)),
      do: {[@zlib], []},
      else: {[], []}
  end

  defp compiled_in({"crypto", version}, release_dir) do
    [release_dir, "lib", "crypto-" <> version, "priv/lib"]
    |> binaries()
    |> Enum.find(&match_in(&1, ~r/OPENSSLDIR: /))
    |> openssl("crypto " <> version)
  end

  defp compiled_in(_application, _release_dir), do: {[], []}

  defp openssl(nil, _application), do: {[], []}

  defp openssl(library, application) do
    {version, major} =
      case match_in(library, ~r/OpenSSL ((\d+)\.\d+\.\d+[\w.-]*) +\d+ \w+ \d{4}/) do
        [_all, version, major] -> {version, String.to_integer(major)}
        nil -> {nil, 0}
      end

    cond do
      major == 1 ->
        {[{"OpenSSL #{version}", "OpenSSL and SSLeay licences", ["openssl-1.txt"]}], []}

      major >= 3 ->
        {[{"OpenSSL #{version}", "Apache-2.0", ["openssl-3.txt"]}], []}

      true ->
        {[],
         [
           "#{application} has a cryptography library inside that hob_dev doesn't know. " <>
             "Its licence isn't in the notices."
         ]}
    end
  end

  defp match_in(file, pattern) do
    file
    |> File.stream!(@piece)
    |> Enum.reduce_while({"", nil}, fn piece, {before, nil} ->
      bytes = before <> piece

      case Regex.run(pattern, bytes) do
        nil -> {:cont, {binary_slice(bytes, max(byte_size(bytes) - @overlap, 0)..-1//1), nil}}
        match -> {:halt, {"", match}}
      end
    end)
    |> elem(1)
  end

  # Not their debug symbols, which are large and not shipped.
  defp binaries(folder) do
    folder = Path.join(folder)

    case File.ls(folder) do
      {:ok, names} ->
        for name <- Enum.sort(names),
            Path.extname(name) != ".pdb",
            path = Path.join(folder, name),
            File.regular?(path),
            do: path

      {:error, _reason} ->
        []
    end
  end

  defp text(file) do
    :hob_dev
    |> Application.app_dir(Path.join("priv/notices", file))
    |> File.read!()
    |> String.trim_trailing()
  end
end
