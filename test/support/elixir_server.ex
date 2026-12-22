defmodule ExImap.ElixirServer do
  @moduledoc false
  # The Elixir counterpart of ExImap.TestServer: the same three listeners,
  # users and mailboxes as test/support/memserver, served by ExImap.Server.

  alias ExImap.{MemServer, Server}

  @rev2 ["IMAP4rev1", "IMAP4rev2"]
  @rev1 ["IMAP4rev1", "LITERAL+", "UIDPLUS", "NAMESPACE"]

  def start! do
    test = self()

    # The servers are linked to a process of their own, because stop/1 is
    # called from on_exit, after the test process is gone.
    pid =
      spawn(fn ->
        shared = backend()
        tls = tls_options()

        servers = [
          plain: server(shared, caps: @rev2, tls: tls),
          tls: server(shared, caps: @rev2, tls: tls, transport: :ssl),
          rev1: server(backend(), caps: @rev1)
        ]

        send(
          test,
          {self(), Map.new(servers, fn {k, s} -> {k, {"127.0.0.1", Server.port(s)}} end)}
        )

        receive do
          {:stop, from} ->
            Enum.each(servers, fn {_, s} -> Server.close(s) end)
            send(from, {self(), :stopped})
        end
      end)

    receive do
      {^pid, addresses} -> Map.put(addresses, :pid, pid)
    after
      5_000 -> raise "ExImap.Server did not start"
    end
  end

  def stop(%{pid: pid}) do
    send(pid, {:stop, self()})

    receive do
      {^pid, :stopped} -> :ok
    after
      5_000 -> raise "ExImap.Server did not stop"
    end
  end

  def backend do
    {:ok, mem} = MemServer.start_link()
    {:ok, user} = MemServer.User.start_link("user", "pass")
    for name <- ["INBOX", "Archive", "Sent"], do: :ok = MemServer.User.create(user, name)
    :ok = MemServer.add_user(mem, user)
    mem
  end

  def server(mem, opts) do
    {:ok, server} =
      [insecure_auth: true, new_session: fn _conn -> {:ok, MemServer.new_session(mem)} end]
      |> Keyword.merge(opts)
      |> Server.start_link()

    server
  end

  defp tls_options do
    cert = [digest: :sha256, key: {:namedCurve, :secp256r1}]
    chain = %{root: cert, intermediates: [], peer: cert}

    %{server_config: config} =
      :public_key.pkix_test_data(%{server_chain: chain, client_chain: chain})

    config
  end
end
