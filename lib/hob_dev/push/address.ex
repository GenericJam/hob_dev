defmodule HobDev.Push.Address do
  @moduledoc """
  Which addresses this program deals with: this machine's own, and those of networks that aren't the
  internet.

  - IPv4: 10.0.0.0/8, 172.16.0.0/12 and 192.168.0.0/16 (RFC 1918), 169.254.0.0/16 (link-local), and
    100.64.0.0/10, which VPNs such as Tailscale use.
  - IPv6: fc00::/7 (RFC 4193). Link-local addresses (fe80::/10) are left out: they are only complete with
    the number of a network interface, which is another one on each machine.

  An address says where a packet claims to come from and nothing about who sent it. A private one keeps the
  internet out, unless a router or another program here passes its traffic on under an address of its own.
  """

  @type kind :: :loopback | :private | :other

  @doc "What sort of address this is. Anything that isn't an address is `:other`."
  @spec kind(term()) :: kind()
  def kind({127, b, c, d}) when b in 0..255 and c in 0..255 and d in 0..255, do: :loopback
  def kind({0, 0, 0, 0, 0, 0, 0, 1}), do: :loopback

  def kind(address),
    do: if(:inet.is_ip_address(address) and private?(address), do: :private, else: :other)

  defp private?({10, _, _, _}), do: true
  defp private?({172, b, _, _}), do: b in 16..31
  defp private?({192, 168, _, _}), do: true
  defp private?({169, 254, _, _}), do: true
  defp private?({100, b, _, _}), do: b in 64..127
  defp private?({a, _, _, _, _, _, _, _}), do: a in 0xFC00..0xFDFF
  defp private?(_address), do: false

  @doc """
  The address to listen on. `wanted` is one, or `:network` for the only private address this machine has.

  A private address has to be this machine's. If `:network` fits several, as it does with a VPN or with
  containers, they are named and the caller has to choose.
  """
  @spec to_listen_on(term(), [:inet.ip_address()]) ::
          {:ok, :inet.ip_address()}
          | {:error,
             {:not_private, term()}
             | {:not_this_machine, :inet.ip_address()}
             | {:choose_address, [:inet.ip_address()]}
             | :no_private_address}
  def to_listen_on(:network, own) do
    case own |> Enum.filter(&(kind(&1) == :private)) |> Enum.uniq() do
      [address] -> {:ok, address}
      [] -> {:error, :no_private_address}
      several -> {:error, {:choose_address, Enum.sort(several)}}
    end
  end

  def to_listen_on(wanted, own) do
    case kind(wanted) do
      :loopback -> {:ok, wanted}
      :private -> if wanted in own, do: {:ok, wanted}, else: {:error, {:not_this_machine, wanted}}
      :other -> {:error, {:not_private, wanted}}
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
end
