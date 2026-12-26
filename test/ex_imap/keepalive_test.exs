defmodule ExImap.KeepaliveTest do
  use ExUnit.Case, async: true

  alias ExImap.{Client, FakeServer, Keepalive}

  @greet "* OK [CAPABILITY IMAP4rev1] hi\r\n"

  test "times use the option numbers of each system" do
    assert [{:keepalive, true}, {:raw, 6, 0x10, idle}, {:raw, 6, 0x101, _}, {:raw, 6, 0x102, _}] =
             Keepalive.socket_opts([idle: 45], {:unix, :darwin})

    assert idle == <<45::native-32>>

    assert [{:keepalive, true}, {:raw, 6, 4, _}, {:raw, 6, 5, _}, {:raw, 6, 6, count}] =
             Keepalive.socket_opts(true, {:unix, :linux})

    assert count == <<3::native-32>>
    assert [keepalive: true] = Keepalive.socket_opts(true, {:win32, :nt})
    assert [] = Keepalive.socket_opts(false, {:unix, :linux})
  end

  test "an unknown time is refused" do
    assert_raise ArgumentError, fn -> Keepalive.socket_opts([idel: 45], {:unix, :linux}) end
  end

  test "the client sets keepalive on its socket unless told not to" do
    assert keepalive?([])
    refute keepalive?(keepalive: false)
  end

  defp keepalive?(opts) do
    {port, _} = FakeServer.start([{:send, @greet}])
    {:ok, c} = Client.start_link([host: "127.0.0.1", port: port] ++ opts)
    {:ok, [keepalive: on?]} = :inet.getopts(:sys.get_state(c).socket, [:keepalive])
    on?
  end
end
