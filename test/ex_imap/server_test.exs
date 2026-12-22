defmodule ExImap.ServerTest do
  # Behaviour of ExImap.Server that needs raw sockets or several sessions.
  use ExUnit.Case, async: true

  doctest ExImap.Server, only: [match_list?: 4]

  alias ExImap.{ElixirServer, Server}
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
