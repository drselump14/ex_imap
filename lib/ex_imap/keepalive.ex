defmodule ExImap.Keepalive do
  @moduledoc """
  Socket options for TCP keepalive.

  A connection that sits in IDLE sends nothing, so a peer that vanished (network
  change, NAT timeout) goes unnoticed. With keepalive the kernel probes the peer
  and closes the socket when it does not answer.
  """

  @tcp 6
  @defaults [idle: 30, interval: 10, count: 3]

  @typedoc """
  `true` for the defaults, `false` for no keepalive, or seconds before the first
  probe (`:idle`), seconds between probes (`:interval`) and the number of
  unanswered probes (`:count`) that end the connection.
  """
  @type option :: boolean | [idle: pos_integer, interval: pos_integer, count: pos_integer]

  @doc """
  Options for `:gen_tcp.connect/4` and `:ssl.connect/4`.

  The times can be set on macOS and Linux. Other systems get plain keepalive with
  the system's own times.
  """
  @spec socket_opts(option, {atom, atom}) :: list
  def socket_opts(option, os \\ :os.type())
  def socket_opts(false = _option, _os), do: []
  def socket_opts(true = _option, os), do: socket_opts([], os)

  def socket_opts(times, os) when is_list(times) do
    times = Keyword.validate!(times, @defaults)
    [{:keepalive, true} | os |> option_numbers() |> Enum.map(&raw(&1, times))]
  end

  defp raw({name, number}, times), do: {:raw, @tcp, number, <<times[name]::native-32>>}

  # From netinet/tcp.h. OTP has no portable names for these.
  defp option_numbers({:unix, :darwin}), do: [idle: 0x10, interval: 0x101, count: 0x102]
  defp option_numbers({:unix, :linux}), do: [idle: 4, interval: 5, count: 6]
  defp option_numbers(_os), do: []
end
