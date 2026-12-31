defmodule HobDev.Push.Address do
  @moduledoc """
  Which addresses this program deals with: this machine's own, and those of networks that aren't the
  internet.

  - IPv4: 10.0.0.0/8, 172.16.0.0/12 and 192.168.0.0/16 (RFC 1918), and 169.254.0.0/16 (link-local).
  - IPv6: fc00::/7 (RFC 4193). Link-local addresses (fe80::/10) are left out: they are only complete with
    the number of a network interface, which is another one on each machine.
  - Shared: 100.64.0.0/10. VPNs such as Tailscale use it, and so do internet providers, who put many of their
    customers behind one public address (RFC 6598). There the other machines are strangers. A program can't
    tell which it is, so a person has to name such an address, and only a host that listens on one serves
    callers from there.

  An address says where a packet claims to come from and nothing about who sent it. A private one keeps the
  internet out, unless a router or another program here passes its traffic on under an address of its own.
  """

  @type kind :: :loopback | :private | :shared | :other

  @doc "What sort of address this is. Anything that isn't an address is `:other`."
  @spec kind(term()) :: kind()
  def kind({127, b, c, d}) when b in 0..255 and c in 0..255 and d in 0..255, do: :loopback
  def kind({0, 0, 0, 0, 0, 0, 0, 1}), do: :loopback

  def kind(address) do
    cond do
      not :inet.is_ip_address(address) -> :other
      private?(address) -> :private
      shared?(address) -> :shared
      true -> :other
    end
  end

  defp private?({10, _, _, _}), do: true
  defp private?({172, b, _, _}), do: b in 16..31
  defp private?({192, 168, _, _}), do: true
  defp private?({169, 254, _, _}), do: true
  defp private?({a, _, _, _, _, _, _, _}), do: a in 0xFC00..0xFDFF
  defp private?(_address), do: false

  defp shared?({100, b, _, _}), do: b in 64..127
  defp shared?(_address), do: false

  @doc """
  The address to listen on. `wanted` is one, or `:network` for the only private address this machine has.

  An address that isn't loopback has to be this machine's. If `:network` fits several, as it does with
  containers, or only a shared one, they are named and the caller has to choose.
  """
  @spec to_listen_on(term(), [:inet.ip_address()]) ::
          {:ok, :inet.ip_address()}
          | {:error,
             {:not_private, term()}
             | {:not_this_machine, :inet.ip_address()}
             | {:choose_address, [:inet.ip_address()]}
             | :no_private_address}
  def to_listen_on(:network, own) do
    %{private: private, shared: shared} =
      Map.merge(%{private: [], shared: []}, own |> Enum.uniq() |> Enum.group_by(&kind/1))

    case {private, shared} do
      {[address], _shared} -> {:ok, address}
      {[], []} -> {:error, :no_private_address}
      _choice -> {:error, {:choose_address, Enum.sort(private ++ shared)}}
    end
  end

  def to_listen_on(wanted, own) do
    case kind(wanted) do
      :loopback -> {:ok, wanted}
      :other -> {:error, {:not_private, wanted}}
      _network -> if wanted in own, do: {:ok, wanted}, else: {:error, {:not_this_machine, wanted}}
    end
  end

  @doc """
  Reads an address as a person types it, with a port or without: `192.168.1.20`, `192.168.1.20:4051`,
  `fd00::1`, `[fd00::1]:4051`. Names of machines aren't looked up.
  """
  @spec parse(String.t(), :inet.port_number()) ::
          {:ok, {:inet.ip_address(), :inet.port_number()}} | :error
  def parse(text, default_port) do
    {address, port} =
      case Regex.run(~r/\A(?:\[([^\]]*)\]|([^:]*))(?::([0-9]{1,5}))?\z/, text) do
        [_all, "", v4 | port] -> {v4, port}
        [_all, v6 | rest] -> {v6, Enum.drop(rest, 1)}
        nil -> {text, []}
      end

    port = if port == [], do: default_port, else: port |> hd() |> String.to_integer()

    with true <- port in 1..65_535 and address =~ ~r/\A[0-9a-fA-F:.]+\z/,
         {:ok, ip} <- address |> String.to_charlist() |> :inet.parse_strict_address() do
      {:ok, {ip, port}}
    else
      _wrong -> :error
    end
  end

  @doc "An address as `parse/2` reads it, without the port if it is the default one."
  @spec to_text({:inet.ip_address(), :inet.port_number()}, :inet.port_number()) :: String.t()
  def to_text({ip, port}, default_port) do
    text = ip |> :inet.ntoa() |> List.to_string()

    cond do
      port == default_port -> text
      tuple_size(ip) == 8 -> "[#{text}]:#{port}"
      true -> "#{text}:#{port}"
    end
  end

  @doc "This machine's addresses, of the network interfaces that are up."
  @spec own() :: [:inet.ip_address()]
  def own do
    {:ok, interfaces} = :inet.getifaddrs()

    for {_name, properties} <- interfaces,
        :up in Keyword.get(properties, :flags, []),
        {:addr, address} <- properties,
        do: address
  end

  @doc "Whether a caller from `address` may talk to a host that listens on `own`."
  @spec caller?(:inet.ip_address(), :inet.ip_address()) :: boolean()
  def caller?(address, own), do: kind(address) != :other and kind(address) == kind(own)

  @doc """
  What counts as one machine: an IPv4 address, or the /64 an IPv6 address is in. A machine can take as many
  addresses of its /64 as it likes.
  """
  @spec machine(:inet.ip_address()) :: tuple()
  def machine({a, b, c, d, _, _, _, _}), do: {a, b, c, d}
  def machine(address), do: address
end
