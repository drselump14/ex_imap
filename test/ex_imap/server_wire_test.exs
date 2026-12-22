defmodule ExImap.ServerWireTest do
  # Sends the same raw commands to go-imap's server and to ExImap.Server and
  # compares the responses line by line. MOVE is left out, because go-imap
  # reports wrong EXPUNGE numbers for it (see ExImap.ServerTest).
  use ExUnit.Case, async: false

  @moduletag :integration

  @multipart """
             From: =?utf-8?q?J=C3=B6rg?= <joerg@example.com>, "Doe, Jane" <jane@example.com>
             To: undisclosed <b@example.com>
             Cc: c@example.com
             Subject: =?utf-8?q?Gr=C3=BC=C3=9Fe?= aus Berlin
             Date: Mon, 02 Dec 2024 10:00:00 +0900
             Message-ID: <m1@example.com>
             In-Reply-To: <a@example.com> <b@example.com>
             Content-Type: multipart/mixed; boundary="xyz"

             preamble
             --xyz
             Content-Type: text/plain; charset=utf-8
             Content-Transfer-Encoding: quoted-printable

             Hello=20World
             second line
             --xyz
             Content-Type: message/rfc822

             Subject: inner
             From: inner@example.com

             inner body
             --xyz
             Content-Type: application/octet-stream; name="a.bin"
             Content-Disposition: attachment; filename="a.bin"
             Content-Transfer-Encoding: base64

             AAECAw==
             --xyz

             no headers
             --xyz--
             """
             |> String.replace("\n", "\r\n")

  @plain "From: alice@example.com\r\nSubject: plain\r\nDate: Tue, 03 Dec 2024 10:00:00 +0000\r\n\r\nhello there\r\n"

  setup_all do
    go = ExImap.TestServer.start!()
    elixir = ExImap.ElixirServer.start!()

    on_exit(fn ->
      ExImap.TestServer.stop(go)
      ExImap.ElixirServer.stop(elixir)
    end)

    {:ok, servers: [go, elixir]}
  end

  defp append(mailbox, data, extra \\ ""),
    do: "APPEND #{mailbox} #{extra}{#{byte_size(data)}+}\r\n#{data}"

  # Runs the commands on both servers, in a mailbox named "box".
  defp compare(servers, listener \\ :plain, commands) do
    [go, elixir] =
      for server <- servers do
        {host, port} = Map.fetch!(server, listener)
        {:ok, sock} = :gen_tcp.connect(String.to_charlist(host), port, [:binary, active: false])
        {:ok, _greeting} = :gen_tcp.recv(sock, 0, 5_000)
        results = Enum.map(commands, &{&1, run(sock, &1)})
        :gen_tcp.close(sock)
        results
      end

    differences =
      for {{command, expected}, {command, actual}} <- Enum.zip(go, elixir),
          expected != actual,
          do: [command: command, go: expected -- actual, elixir: actual -- expected]

    assert differences == []
  end

  defp run(sock, command) do
    :ok = :gen_tcp.send(sock, ["t1 ", command, "\r\n"])
    sock |> read("") |> normalize()
  end

  defp read(sock, acc) do
    if acc =~ ~r/^(t1 (OK|NO|BAD)|\* BAD|\+ ).*\r\n\z/m do
      acc
    else
      case :gen_tcp.recv(sock, 0, 3_000) do
        {:ok, data} -> read(sock, acc <> data)
        {:error, reason} -> acc <> "<#{reason}>"
      end
    end
  end

  # go-imap writes flags in random order, and its syntax errors name the
  # grammar rule. Capability names are case-insensitive. The day of a date can
  # be padded with a space or a zero.
  defp normalize(text) do
    text = Regex.replace(~r/Syntax error: .*/, text, "Syntax error")
    text = String.replace(text, ~s(INTERNALDATE " ), ~s(INTERNALDATE "0))
    text = Regex.replace(~r/CAPABILITY [^\]\r]*/, text, &String.upcase/1)
    text = Regex.replace(~r/ENABLED [^\r]*/, text, &String.upcase/1)

    text =
      Regex.replace(~r/FLAGS \(([^)]*)\)/, text, fn _, flags ->
        "FLAGS (" <> (flags |> String.split() |> Enum.sort() |> Enum.join(" ")) <> ")"
      end)

    String.split(text, "\r\n")
  end

  @setup ["LOGIN user pass", "CREATE box"]
  @teardown ["CLOSE", "DELETE box", "LOGOUT"]
  defp in_box(commands), do: @setup ++ commands ++ @teardown

  test "before login", %{servers: s} do
    compare(s, [
      "CAPABILITY",
      "NOOP",
      "SELECT INBOX",
      "LOGIN user",
      "LOGIN user wrong",
      "FETCH 1 FLAGS"
    ])

    compare(s, ["LOGIN {4+}\r\nuser {4+}\r\npass", "CAPABILITY", "LOGIN user pass", "NAMESPACE"])
    compare(s, ["AUTHENTICATE PLAIN AHVzZXIAcGFzcw==", "NOOP extra", "XYZZY", "NOOP"])
    compare(s, ["AUTHENTICATE FOO", "AUTHENTICATE PLAIN AHVzZXIAd3Jvbmc="])
    compare(s, :rev1, ["CAPABILITY", "LOGIN user pass", "CAPABILITY", "ENABLE UTF8=ACCEPT FOO"])
  end

  test "mailboxes", %{servers: s} do
    compare(
      s,
      in_box([
        "CREATE box",
        "CREATE box/sub/",
        "CREATE ~box",
        "DELETE ~box",
        "CREATE \"R&AOk-sum&AOk- a\"",
        ~s|LIST "" *|,
        ~s|LIST "" %|,
        ~s|LIST "" ""|,
        ~s|LIST box *|,
        ~s|LIST "" (IN* box) RETURN (STATUS (MESSAGES UIDNEXT UNSEEN DELETED SIZE RECENT))|,
        ~s|LIST "" () RETURN (STATUS (MESSAGES))|,
        ~s|LIST (RECURSIVEMATCH) "" *|,
        ~s|LIST (BOGUS) "" *|,
        "SUBSCRIBE box",
        "SUBSCRIBE nope",
        ~s|LIST (SUBSCRIBED) "" *|,
        ~s|LSUB "" *|,
        "UNSUBSCRIBE box",
        "RENAME box/sub box/other",
        "RENAME box/other INBOX",
        "RENAME nope x",
        "STATUS box/other (MESSAGES UIDNEXT UIDVALIDITY UNSEEN)",
        "STATUS box (APPENDLIMIT BOGUS)",
        "STATUS box (APPENDLIMIT)",
        "STATUS nope (MESSAGES)",
        "DELETE box/other",
        "DELETE \"R&AOk-sum&AOk- a\"",
        "DELETE nope",
        "ENABLE IMAP4rev2",
        "CREATE \"Réunion\"",
        ~s|LIST "" R*|,
        "DELETE \"Réunion\"",
        "SELECT nope",
        "SELECT box"
      ])
    )
  end

  test "fetch", %{servers: s} do
    compare(
      s,
      in_box([
        append("box", @multipart, ~s|(\\Flagged custom) "02-Dec-2024 10:00:00 +0000" |),
        append("box", @plain, ~s("03-Dec-2024 10:00:00 -0330" )),
        append("nope", @plain),
        "EXAMINE box",
        "SELECT box",
        "FETCH 1:* (UID FLAGS INTERNALDATE RFC822.SIZE)",
        "FETCH 1:* ALL",
        "FETCH 1:* FULL",
        "FETCH 1 BODYSTRUCTURE",
        "FETCH 1 (BODY BODYSTRUCTURE)",
        "FETCH 1 BODY.PEEK[]",
        "FETCH 1 BODY.PEEK[HEADER]",
        "FETCH 1 BODY.PEEK[TEXT]",
        "FETCH 1 BODY.PEEK[HEADER.FIELDS (subject \"Date\")]",
        "FETCH 1 BODY.PEEK[HEADER.FIELDS.NOT (Subject Date)]",
        "FETCH 1 (BODY.PEEK[1] BODY.PEEK[1.MIME] BODY.PEEK[2] BODY.PEEK[2.HEADER] BODY.PEEK[2.TEXT] BODY.PEEK[2.1])",
        "FETCH 1 (BODY.PEEK[3] BODY.PEEK[4] BODY.PEEK[]<0.20> BODY.PEEK[]<100000.5>)",
        "FETCH 1 (BODY.PEEK[4] BODY.PEEK[4.MIME] BINARY.PEEK[4])",
        "FETCH 1 (BINARY.PEEK[1] BINARY.PEEK[3] BINARY.SIZE[1] BINARY.SIZE[3])",
        "FETCH 2 (BODY.PEEK[1] BODY.PEEK[1.MIME] BODY.PEEK[TEXT])",
        "FETCH 2 (RFC822.HEADER RFC822.PEEK)",
        "FETCH 2 RFC822.TEXT",
        "FETCH 2 FLAGS",
        "UID FETCH * FLAGS",
        "FETCH 9 FLAGS",
        "FETCH 1 (ALL)",
        "FETCH 1 BOGUS",
        "FETCH 1 BODY[BOGUS]",
        "FETCH 0 FLAGS",
        "FETCH 1"
      ])
    )
  end

  test "store, copy, expunge, search", %{servers: s} do
    messages =
      for i <- 1..6,
          do:
            append(
              "box",
              String.replace(@plain, "plain", "m#{i}"),
              ~s("0#{i}-Dec-2024 10:00:00 +0000" )
            )

    compare(
      s,
      in_box(
        [append("box", @multipart, ~s("20-Nov-2024 10:00:00 +0000" )) | messages] ++
          [
            "SELECT box",
            "STORE 1:2 +FLAGS (\\Seen \\Answered)",
            "STORE 1 -FLAGS \\Answered \\Seen",
            "STORE 3 FLAGS.SILENT (kw)",
            "STORE 3 BOGUS (kw)",
            "SEARCH ALL",
            "SEARCH UNSEEN FROM alice SUBJECT m3",
            "SEARCH OR SUBJECT m1 (SUBJECT m2 SEEN)",
            "SEARCH NOT SEEN 1:4",
            "SEARCH KEYWORD kw",
            "SEARCH SINCE 3-Dec-2024 BEFORE 5-Dec-2024",
            "SEARCH ON 4-Dec-2024",
            "SEARCH SENTON 2-Dec-2024",
            "SEARCH BODY \"hello world\"",
            "SEARCH TEXT inner",
            "SEARCH HEADER Message-ID \"\"",
            "SEARCH SUBJECT \"Grüße\"",
            "SEARCH LARGER 500",
            "SEARCH CHARSET UTF-8 ALL",
            "SEARCH CHARSET KOI8-R ALL",
            "SEARCH BOGUS",
            "SEARCH",
            "UID SEARCH RETURN (MIN MAX COUNT ALL) 2:*",
            "SEARCH RETURN () SUBJECT nothing",
            "SEARCH RETURN (SAVE) SUBJECT m",
            "FETCH $ UID",
            "SEARCH $",
            "COPY 1:2 Archive",
            "UID COPY 3 nope",
            "COPY 1 box",
            "STORE 2,4 +FLAGS.SILENT (\\Deleted)",
            "UID EXPUNGE 2",
            "FETCH 1:* UID",
            "EXPUNGE",
            "FETCH 1:* UID",
            "UNSELECT",
            "FETCH 1 UID",
            "SELECT box",
            "SELECT Archive",
            "SELECT box"
          ]
      )
    )
  end

  test "random messages", %{servers: s} do
    :rand.seed(:exsss, {1, 2, 3})
    messages = for _ <- 1..80, do: append("box", ExImap.RandomMessage.generate())

    items = [
      "(ENVELOPE BODYSTRUCTURE BODY RFC822.SIZE)",
      "(BODY.PEEK[] BODY.PEEK[HEADER] BODY.PEEK[TEXT])",
      "(BODY.PEEK[1] BODY.PEEK[1.MIME] BODY.PEEK[1.HEADER] BODY.PEEK[1.TEXT] BODY.PEEK[1.2])",
      "(BODY.PEEK[2] BODY.PEEK[2.MIME] BODY.PEEK[2.1] BODY.PEEK[3] BINARY.PEEK[1] BINARY.SIZE[2])",
      "(BODY.PEEK[HEADER.FIELDS (To Subject)] BODY.PEEK[HEADER.FIELDS.NOT (To Subject)])"
    ]

    searches = ["SUBJECT hello", "FROM bob", "TEXT three", "BODY hello", "SENTON 3-Dec-2024"]

    compare(
      s,
      in_box(
        messages ++
          ["SELECT box"] ++
          for(item <- items, n <- 1..80, do: "FETCH #{n} #{item}") ++
          for(key <- searches, do: "SEARCH #{key}")
      )
    )
  end
end
