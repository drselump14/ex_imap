defmodule ExImap.ServerTest do
  # Behaviour of ExImap.Server that needs raw sockets or several sessions.
  use ExUnit.Case, async: true

  doctest ExImap.Server, only: [match_list?: 4]

  alias ExImap.{ElixirServer, MemServer, Server}
  alias ExImap.Server.{MailboxTracker, Message, SessionTracker}

  defp start(opts \\ []) do
    server = ElixirServer.server(ElixirServer.backend(), opts)
    on_exit(fn -> Server.close(server) end)
    server
  end

  defp connect(server) do
    {:ok, sock} =
      :gen_tcp.connect({127, 0, 0, 1}, Server.port(server), [
        :binary,
        active: false,
        packet: :line
      ])

    assert recv(sock) =~ "* OK [CAPABILITY "
    sock
  end

  defp login(server) do
    sock = connect(server)
    command(sock, "LOGIN user pass")
    sock
  end

  defp recv(sock) do
    {:ok, line} = :gen_tcp.recv(sock, 0, 2_000)
    line
  end

  defp send_line(sock, line), do: :ok = :gen_tcp.send(sock, line <> "\r\n")

  # Returns the lines up to and including the tagged response.
  defp command(sock, line) do
    send_line(sock, "a " <> line)
    until_tagged(sock, [])
  end

  defp until_tagged(sock, acc) do
    case recv(sock) do
      "a " <> _ = line -> Enum.reverse([line | acc])
      line -> until_tagged(sock, [line | acc])
    end
  end

  defp append(sock, mailbox, data),
    do: command(sock, "APPEND #{mailbox} {#{byte_size(data)}+}\r\n#{data}")

  describe "literals" do
    test "each synchronising literal gets a continuation request" do
      sock = connect(start())
      send_line(sock, "a LOGIN {4}")
      assert "+ " <> _ = recv(sock)
      send_line(sock, "user {4}")
      assert "+ " <> _ = recv(sock)
      send_line(sock, "pass")
      assert "a OK " <> _ = recv(sock)
    end

    test "a large synchronising literal is refused before it is sent" do
      sock = connect(start())
      send_line(sock, "a LOGIN {5000}")
      assert "a NO [TOOBIG] " <> _ = recv(sock)
      assert ["a OK " <> _] = command(sock, "LOGIN user pass")
    end

    test "APPEND before login is limited like other commands" do
      sock = connect(start())
      send_line(sock, "a APPEND INBOX {5000}")
      assert "a NO [TOOBIG] " <> _ = recv(sock)
    end

    test "a large non-synchronising literal ends the connection" do
      sock = login(start(caps: ["IMAP4rev1"]))
      send_line(sock, "a APPEND INBOX {5000+}")
      assert "a BAD " <> _ = recv(sock)
      assert {:error, :closed} = :gen_tcp.recv(sock, 0, 2_000)
    end
  end

  test "a syntax error keeps the connection open" do
    sock = login(start())
    assert ["a BAD [CLIENTBUG] Syntax error" <> _] = command(sock, "LIST (")
    assert ["a OK " <> _] = command(sock, "NOOP")
  end

  test "login needs TLS unless insecure_auth is set" do
    server = ElixirServer.server(ElixirServer.backend(), insecure_auth: false)
    on_exit(fn -> Server.close(server) end)
    assert ["a NO [PRIVACYREQUIRED] " <> _] = command(connect(server), "LOGIN user pass")
  end

  test "sessions see each other's changes" do
    server = start()
    [one, two] = [login(server), login(server)]
    for sock <- [one, two], do: command(sock, "SELECT INBOX")

    append(one, "INBOX", "Subject: a\r\n\r\na")
    append(one, "INBOX", "Subject: b\r\n\r\nb")
    assert ["* 1 EXISTS\r\n", "* 2 EXISTS\r\n", "a OK" <> _] = command(two, "NOOP")

    command(one, "STORE 1 +FLAGS.SILENT (\\Deleted)")
    assert ["* 1 EXPUNGE\r\n", "a OK" <> _] = command(one, "EXPUNGE")

    # FETCH with sequence numbers must not report the EXPUNGE, and the numbers
    # stay those the client knows.
    fetched = command(two, "FETCH 1:2 UID")
    assert "* 2 FETCH (UID 2)\r\n" in fetched
    refute Enum.any?(fetched, &(&1 =~ "EXPUNGE"))
    assert ["* 1 EXPUNGE\r\n", "a OK" <> _] = command(two, "NOOP")
    assert ["* 1 FETCH (UID 2)\r\n", "a OK" <> _] = command(two, "FETCH 1 UID")
  end

  test "IDLE reports changes, and can be used again after a bad line" do
    server = start()
    [one, two] = [login(server), login(server)]
    command(two, "SELECT INBOX")

    send_line(two, "a IDLE")
    assert "+ " <> _ = recv(two)
    append(one, "INBOX", "Subject: a\r\n\r\na")
    assert "* 1 EXISTS\r\n" = recv(two)
    send_line(two, "NOT DONE")
    assert "a BAD " <> _ = recv(two)

    send_line(two, "a IDLE")
    assert "+ " <> _ = recv(two)
    append(one, "INBOX", "Subject: b\r\n\r\nb")
    assert "* 2 EXISTS\r\n" = recv(two)
    send_line(two, "DONE")
    assert "a OK IDLE completed\r\n" = recv(two)
  end

  test "EXAMINE does not mark messages as seen" do
    sock = login(start())
    append(sock, "INBOX", "Subject: a\r\n\r\na")
    command(sock, "EXAMINE INBOX")
    command(sock, "FETCH 1 BODY[]")
    assert ["* 1 FETCH (UID 1 FLAGS ())\r\n", _] = command(sock, "FETCH 1 FLAGS")
  end

  test "a mailbox opened with EXAMINE cannot be changed" do
    sock = login(start())
    append(sock, "INBOX", "Subject: a\r\n\r\na")
    command(sock, "EXAMINE INBOX")

    for line <- ["STORE 1 FLAGS (\\Deleted)", "EXPUNGE", "UID EXPUNGE 1", "MOVE 1 Archive"],
        do: assert(["a NO [READ-ONLY] " <> _] = command(sock, line))

    assert ["a OK [COPYUID " <> _] = command(sock, "COPY 1 Archive")
    command(sock, "SELECT INBOX")
    assert ["* 1 FETCH " <> _, "a OK" <> _] = command(sock, "STORE 1 FLAGS (\\Seen)")
  end

  test "dates keep their time zone, and searches ignore it" do
    sock = login(start())
    data = "Date: Mon, 02 Dec 2024 01:00:00 +0900\r\n\r\na"

    command(
      sock,
      ~s(APPEND INBOX "02-Dec-2024 23:30:00 -0500" {#{byte_size(data)}+}\r\n#{data})
    )

    command(sock, "SELECT INBOX")
    assert [fetch, _] = command(sock, "FETCH 1 (INTERNALDATE ENVELOPE)")
    assert fetch =~ ~s(INTERNALDATE "02-Dec-2024 23:30:00 -0500")
    assert fetch =~ ~s(ENVELOPE ("Mon, 02 Dec 2024 01:00:00 +0900")
    assert ["* SEARCH 1\r\n", _] = command(sock, "SEARCH ON 2-Dec-2024 SENTON 2-Dec-2024")
  end

  describe "optional session callbacks" do
    setup do
      mem = ElixirServer.backend()

      server =
        ElixirServer.server(mem,
          caps: ["IMAP4rev1", "UNAUTHENTICATE"],
          new_session: fn _conn -> {:ok, {ExImap.SASLSession, MemServer.new_session(mem)}} end
        )

      on_exit(fn -> Server.close(server) end)
      {:ok, server: server}
    end

    test "SASL mechanism with several steps, then UNAUTHENTICATE", %{server: server} do
      {:ok, sock} =
        :gen_tcp.connect({127, 0, 0, 1}, Server.port(server), [
          :binary,
          active: false,
          packet: :line
        ])

      assert recv(sock) =~ "AUTH=X-ASK"
      send_line(sock, "a AUTHENTICATE X-ASK")
      assert recv(sock) == "+ #{Base.encode64("user")}\r\n"
      send_line(sock, Base.encode64("user"))
      assert recv(sock) == "+ #{Base.encode64("password for user")}\r\n"
      send_line(sock, Base.encode64("pass"))
      assert "a OK [CAPABILITY " <> caps = recv(sock)
      assert caps =~ "APPENDLIMIT=6000"
      assert caps =~ "UNAUTHENTICATE"

      command(sock, "SELECT INBOX")
      assert ["a OK " <> _] = command(sock, "UNAUTHENTICATE")
      assert ["a BAD " <> _] = command(sock, "SELECT INBOX")

      send_line(sock, "a AUTHENTICATE X-ASK #{Base.encode64("user")}")
      assert "+ " <> _ = recv(sock)
      send_line(sock, "*")
      assert "a BAD AUTHENTICATE cancelled\r\n" = recv(sock)

      send_line(sock, "a AUTHENTICATE X-ASK #{Base.encode64("user")}")
      assert "+ " <> _ = recv(sock)
      send_line(sock, Base.encode64("wrong"))
      assert "a NO [AUTHENTICATIONFAILED] " <> _ = recv(sock)
      assert ["a NO " <> _] = command(sock, "AUTHENTICATE PLAIN")
      assert ["a OK " <> _] = command(sock, "LOGIN user pass")
    end

    test "append_limit/0 is enforced before the data is sent", %{server: server} do
      sock = login(server)
      send_line(sock, "a APPEND INBOX {6001}")
      assert "a NO [TOOBIG] Literals are limited to 6000 bytes" <> _ = recv(sock)
      assert ["a OK [APPENDUID " <> _] = append(sock, "INBOX", "x\r\n")
    end
  end

  test "plain-text commands sent along with STARTTLS are not run" do
    sock = connect(start(tls: ElixirServer.tls_options()))
    send_line(sock, "a STARTTLS\r\nb LOGIN user pass\r\nc CREATE injected")
    assert "a OK " <> _ = recv(sock)
    :inet.setopts(sock, packet: :raw)
    refute read_all(sock, "") =~ ~r/^[bc] /m
  end

  defp read_all(sock, acc) do
    case :gen_tcp.recv(sock, 0, 6_000) do
      {:ok, data} -> read_all(sock, acc <> data)
      {:error, :closed} -> acc
    end
  end

  test "STARTTLS with the TLS handshake in the same packet" do
    server = start(tls: ElixirServer.tls_options())
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)

    # A proxy puts the command in front of the client's first TLS record and
    # takes the server's plain-text answer out.
    start_supervised!(
      {Task,
       fn ->
         {:ok, client} = :gen_tcp.accept(listener)

         {:ok, remote} =
           :gen_tcp.connect({127, 0, 0, 1}, Server.port(server), [:binary, active: false])

         {:ok, "* OK " <> _} = :gen_tcp.recv(remote, 0)
         {:ok, hello} = :gen_tcp.recv(client, 0)
         :ok = :gen_tcp.send(remote, ["a STARTTLS\r\n", hello])
         {:ok, "a OK " <> answer} = :gen_tcp.recv(remote, 0)
         [_, tls] = String.split(answer, "\r\n", parts: 2)
         :ok = :gen_tcp.send(client, tls)
         for sock <- [client, remote], do: :inet.setopts(sock, active: true)
         relay(client, remote)
       end}
    )

    {:ok, sock} =
      :ssl.connect({127, 0, 0, 1}, port, [:binary, active: false, verify: :verify_none], 5_000)

    :ok = :ssl.send(sock, "a LOGIN user pass\r\n")
    assert {:ok, "a OK " <> _} = :ssl.recv(sock, 0, 2_000)
    :ok = :ssl.send(sock, "a NOOP\r\n")
    assert {:ok, "a OK " <> _} = :ssl.recv(sock, 0, 2_000)

    # The connection ends when the client goes away without a TLS goodbye.
    [conn] = Map.keys(:sys.get_state(server).conns)
    ref = Process.monitor(conn)
    :ok = stop_supervised(Task)
    assert_receive {:DOWN, ^ref, :process, ^conn, _}, 2_000
  end

  defp relay(client, remote) do
    receive do
      {:tcp, ^client, data} -> :gen_tcp.send(remote, data) && relay(client, remote)
      {:tcp, ^remote, data} -> :gen_tcp.send(client, data) && relay(client, remote)
      {:tcp_closed, _} -> :ok
    end
  end

  # go-imap v2.0.0-beta.9 also sends an EXPUNGE for the number after the
  # message was removed, often "* 0 EXPUNGE".
  test "MOVE reports each expunged message once" do
    sock = login(start())
    for i <- 1..4, do: append(sock, "INBOX", "Subject: #{i}\r\n\r\n#{i}")
    command(sock, "SELECT INBOX")

    assert ["* OK [COPYUID 2 2 1] " <> _, "* 2 EXPUNGE\r\n", "a OK" <> _] =
             command(sock, "MOVE 2 Archive")

    assert ["* OK [COPYUID 2 3:4 2:3] " <> _, "* 3 EXPUNGE\r\n", "* 2 EXPUNGE\r\n", "a OK" <> _] =
             command(sock, "UID MOVE 3:4 Archive")

    assert ["* 1 FETCH (UID 1)\r\n", _] = command(sock, "FETCH 1:* UID")
    assert ["a NO [TRYCREATE] " <> _] = command(sock, "MOVE 1 nope")
  end

  test "many clients can connect at the same time" do
    server = start()

    socks =
      1..100
      |> Task.async_stream(fn _ -> server |> login() end,
        max_concurrency: 100
      )
      |> Enum.map(fn {:ok, sock} -> sock end)

    assert length(socks) == 100
  end

  test "the server stops when it can no longer accept clients" do
    Process.flag(:trap_exit, true)
    mem = ElixirServer.backend()
    {:ok, server} = Server.start_link(new_session: fn _ -> {:ok, MemServer.new_session(mem)} end)
    {acceptor, _ref} = :sys.get_state(server).acceptor
    Process.exit(acceptor, :kill)
    assert_receive {:EXIT, ^server, {:acceptor_down, :killed}}, 1_000
  end

  test "close sends BYE" do
    server = start()
    sock = login(server)
    assert :ok = Server.close(server)
    assert "* BYE " <> _ = recv(sock)
  end

  # Tables from imapserver's list_test.go, partial_test.go and tracker_test.go.

  @long "Neon Genesis Evangelion/Misato"

  for {name, ref, pattern, expected} <- [
        {"INBOX", "", "INBOX", true},
        {"INBOX", "", "Asuka", false},
        {"INBOX", "", "*", true},
        {"INBOX", "", "%", true},
        {@long, "", "*", true},
        {@long, "", "%", false},
        {@long, "", "Neon Genesis Evangelion/*", true},
        {@long, "", "Neon Genesis Evangelion/%", true},
        {@long, "", "Neo* Evangelion/Misato", true},
        {@long, "", "Neo% Evangelion/Misato", true},
        {@long, "", "*Eva*/Misato", true},
        {@long, "", "%Eva%/Misato", true},
        {@long, "", "*X*/Misato", false},
        {@long, "", "%X%/Misato", false},
        {@long, "", "Neon Genesis Evangelion/Mi%o", true},
        {@long, "", "Neon Genesis Evangelion/Mi%too", false},
        {"Misato/Misato", "", "Mis*to/Misato", true},
        {"Misato/Misato", "", "Mis*to", true},
        {"Misato/Misato/Misato", "", "Mis*to/Mis%to", true},
        {"Misato/Misato", "", "Mis**to/Misato", true},
        {"Misato/Misato", "", "Misat%/Misato", true},
        {"Misato/Misato", "", "Misat%Misato", false},
        {"Misato/Misato", "Misato", "Misato", true},
        {"Misato/Misato", "Misato/", "Misato", true},
        {"Misato/Misato", "Shinji", "/Misato/*", true},
        {"Misato/Misato", "Misato", "/Misato", false},
        {"Misato/Misato", "Misato", "Shinji", false},
        {"Misato/Misato", "Shinji", "Misato", false}
      ] do
    test "match_list? #{name} ref=#{ref} pattern=#{pattern}" do
      assert Server.match_list?(unquote(name), "/", unquote(ref), unquote(pattern)) ==
               unquote(expected)
    end
  end

  test "apply_partial clamps the range" do
    assert Message.apply_partial("hello world", {5, 0x7FFFFFFFFFFFFFFF}) == " world"
    assert Message.apply_partial("hello world", {5, -1}) == " world"
    assert Message.apply_partial("hello world", {2, 3}) == "llo"
    assert Message.apply_partial("hello world", {6, 100}) == "world"
  end

  # {name, pending updates, client number, server number}; 0 means unknown.
  for {{name, pending, client, server}, i} <-
        Enum.with_index([
          {"noop", [], 20, 20},
          {"noop_last", [], 42, 42},
          {"noop_client_oob", [], 43, 0},
          {"noop_server_oob", [], 0, 43},
          {"expunge_eq", [expunge: 20], 20, 0},
          {"expunge_lt", [expunge: 20], 10, 10},
          {"expunge_gt", [expunge: 10], 20, 19},
          {"append_eq", [num_messages: 43], 0, 43},
          {"append_lt", [num_messages: 43], 42, 42},
          {"expunge_append", [expunge: 42, num_messages: 42], 42, 0},
          {"expunge_append", [expunge: 42, num_messages: 42], 0, 42},
          {"append_expunge", [num_messages: 43, expunge: 42], 42, 0},
          {"append_expunge", [num_messages: 43, expunge: 42], 0, 42},
          {"multi_expunge_middle", [expunge: 3, expunge: 1], 2, 1},
          {"multi_expunge_after", [expunge: 3, expunge: 1], 4, 2}
        ]) do
    test "session tracker #{i} #{name}" do
      mailbox = start_supervised!(%{id: :tracker, start: {MailboxTracker, :start_link, [42]}})
      {:ok, session} = MailboxTracker.new_session(mailbox)

      for update <- unquote(pending) do
        case update do
          {:expunge, seq} -> MailboxTracker.queue_expunge(mailbox, seq)
          {:num_messages, n} -> MailboxTracker.queue_num_messages(mailbox, n)
        end
      end

      {client, server} = {unquote(client), unquote(server)}
      if client != 0, do: assert(SessionTracker.decode_seq_num(session, client) == server)
      if server != 0, do: assert(SessionTracker.encode_seq_num(session, server) == client)
    end
  end
end
