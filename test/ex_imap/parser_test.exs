defmodule ExImap.ParserTest do
  use ExUnit.Case, async: true

  alias ExImap.{Message, NumSet, Parser}
  alias ExImap.BodyStructure.{MultiPart, SinglePart}

  doctest ExImap.NumSet
  doctest ExImap.Fetch

  defp parse!(line) do
    {:ok, frame, ""} = Parser.frame(line)
    {:ok, resp} = Parser.parse(frame)
    resp
  end

  describe "frame/2" do
    test "simple line" do
      assert Parser.frame("* OK hi\r\n* 3 EXISTS\r\n") == {:ok, "* OK hi\r\n", "* 3 EXISTS\r\n"}
    end

    test "incomplete line" do
      assert {:more, _} = Parser.frame("* OK hi")
      assert {:more, _} = Parser.frame("* OK hi\r")
      assert {:more, 0} = Parser.frame("")
    end

    test "literal spanning CRLFs" do
      data = "* 1 FETCH (BODY[] {7}\r\na\r\nb\r\nc)\r\nT1 OK done\r\n"
      assert {:ok, frame, "T1 OK done\r\n"} = Parser.frame(data)
      assert frame == "* 1 FETCH (BODY[] {7}\r\na\r\nb\r\nc)\r\n"
    end

    test "literal+ and literal8 headers" do
      assert {:ok, _, ""} = Parser.frame("* 1 FETCH (BODY[] {3+}\r\n\r\n\r)\r\n")
      assert {:ok, _, ""} = Parser.frame("* 1 FETCH (BINARY[] ~{3}\r\n\r\n\r)\r\n")
    end

    test "incremental feeding byte by byte with resume positions" do
      data =
        "* 1 FETCH (UID 9 BODY[] {12}\r\nhello\r\nworld)\r\n" <>
          "* 2 FETCH (BODY[HEADER] {2}\r\n\r\n FLAGS (\\Seen))\r\n"

      {frames, buf, _pos} =
        data
        |> :binary.bin_to_list()
        |> Enum.reduce({[], "", 0}, fn byte, {frames, buf, pos} ->
          drain(frames, buf <> <<byte>>, pos)
        end)

      assert buf == ""
      assert length(frames) == 2
      assert Enum.join(Enum.reverse(frames)) == data

      [f1, f2] = Enum.reverse(frames)
      assert {:ok, {:untagged, {:fetch, %Message{seq: 1, uid: 9} = m}}} = Parser.parse(f1)
      assert m.body[""] == "hello\r\nworld"
      assert {:ok, {:untagged, {:fetch, m2}}} = Parser.parse(f2)
      assert m2.body["HEADER"] == "\r\n"
      assert m2.flags == ["\\Seen"]
    end

    test "large literal arrives in chunks" do
      body = :binary.copy("x", 100_000)
      data = "* 1 FETCH (BODY[] {100000}\r\n" <> body <> ")\r\n"
      chunks = for <<c::binary-size(4096) <- data>>, do: c
      rest_len = rem(byte_size(data), 4096)
      chunks = chunks ++ [binary_part(data, byte_size(data) - rest_len, rest_len)]

      {frames, "", _} =
        Enum.reduce(chunks, {[], "", 0}, fn c, {fr, buf, pos} -> drain(fr, buf <> c, pos) end)

      assert [f] = frames
      assert {:ok, {:untagged, {:fetch, m}}} = Parser.parse(f)
      assert m.body[""] == body
    end
  end

  defp drain(frames, buf, pos) do
    case Parser.frame(buf, pos) do
      {:ok, f, rest} -> drain([f | frames], rest, 0)
      {:more, pos} -> {frames, buf, pos}
    end
  end

  describe "tokens/1" do
    test "atoms, quoted, NIL, lists, literals" do
      assert Parser.tokens(~S|FOO "bar \"q\" \\" NIL (a (b c) ()) {3}| <> "\r\nxyz 12\r\n") ==
               ["FOO", {:str, "bar \"q\" \\"}, nil, ["a", ["b", "c"], []], {:str, "xyz"}, "12"]
    end

    test "nil is case-insensitive but quoted NIL is a string" do
      assert Parser.tokens(~S|nil "NIL"|) == [nil, {:str, "NIL"}]
    end

    test "body section atoms keep brackets and origin" do
      assert Parser.tokens("BODY[HEADER.FIELDS (FROM SUBJECT)]<0> {0}\r\n") ==
               ["BODY[HEADER.FIELDS (FROM SUBJECT)]<0>", {:str, ""}]
    end

    test "flags with backslashes" do
      assert Parser.tokens(~S|(\Answered \Flagged \* $Forwarded)|) ==
               [["\\Answered", "\\Flagged", "\\*", "$Forwarded"]]
    end

    test "errors" do
      assert catch_throw(Parser.tokens("(a b")) |> elem(0) == :parse_error
      assert catch_throw(Parser.tokens(~S|"abc|)) |> elem(0) == :parse_error
      assert catch_throw(Parser.tokens("{10}\r\nabc")) |> elem(0) == :parse_error
    end
  end

  describe "status responses" do
    test "malformed codes are returned as text" do
      for {code, expected} <- [
            {"APPENDUID x y", {:other, "APPENDUID", "x y"}},
            {"COPYUID 1 1:x 3", {:other, "COPYUID", "1 1:x 3"}},
            {"UIDNEXT", {:other, "UIDNEXT", nil}}
          ] do
        assert ExImap.Parser.parse("T1 OK [#{code}] done\r\n") ==
                 {:ok, {:tagged, "T1", :ok, expected, "done"}}
      end
    end

    test "tagged OK/NO/BAD" do
      assert parse!("T1 OK LOGIN completed\r\n") == {:tagged, "T1", :ok, nil, "LOGIN completed"}

      assert parse!("T2 NO [TRYCREATE] No such mailbox\r\n") ==
               {:tagged, "T2", :no, :trycreate, "No such mailbox"}

      assert parse!("T3 BAD\r\n") == {:tagged, "T3", :bad, nil, ""}
      assert {:error, _} = Parser.parse("T4 WAT hi\r\n")
    end

    test "greeting with capability code" do
      assert parse!("* OK [CAPABILITY IMAP4rev1 LITERAL+ AUTH=PLAIN] ready\r\n") ==
               {:untagged,
                {:status, :ok, {:capability, ["IMAP4REV1", "LITERAL+", "AUTH=PLAIN"]}, "ready"}}
    end

    test "select-related codes" do
      assert parse!("* OK [UIDVALIDITY 3857529045] UIDs valid\r\n") ==
               {:untagged, {:status, :ok, {:uidvalidity, 3_857_529_045}, "UIDs valid"}}

      assert parse!("* OK [UIDNEXT 4392] Predicted next UID\r\n") ==
               {:untagged, {:status, :ok, {:uidnext, 4392}, "Predicted next UID"}}

      assert parse!("* OK [PERMANENTFLAGS (\\Deleted \\Seen \\*)] Limited\r\n") ==
               {:untagged,
                {:status, :ok, {:permanentflags, ["\\Deleted", "\\Seen", "\\*"]}, "Limited"}}

      assert parse!("* OK [HIGHESTMODSEQ 715194045007] Highest\r\n") ==
               {:untagged, {:status, :ok, {:highestmodseq, 715_194_045_007}, "Highest"}}

      assert parse!("* OK [NOMODSEQ] Sorry\r\n") ==
               {:untagged, {:status, :ok, :nomodseq, "Sorry"}}

      assert parse!("T5 OK [READ-WRITE] SELECT completed\r\n") ==
               {:tagged, "T5", :ok, :read_write, "SELECT completed"}
    end

    test "UIDPLUS and CONDSTORE codes" do
      assert {:tagged, "A003", :ok, {:appenduid, 38505, uids}, "APPEND completed"} =
               parse!("A003 OK [APPENDUID 38505 3955] APPEND completed\r\n")

      assert to_string(uids) == "3955"

      assert {:tagged, _, :ok, {:copyuid, 38505, src, dst}, _} =
               parse!("A004 OK [COPYUID 38505 304,319:320 3956:3958] Done\r\n")

      assert {to_string(src), to_string(dst)} == {"304,319:320", "3956:3958"}

      assert {:tagged, _, :ok, {:modified, set}, _} =
               parse!("d105 OK [MODIFIED 7,9] Conditional STORE failed\r\n")

      assert to_string(set) == "7,9"
    end

    test "unknown codes are kept raw, ALERT and BYE" do
      assert parse!("* NO [XFOO bar baz] hmm\r\n") ==
               {:untagged, {:status, :no, {:other, "XFOO", "bar baz"}, "hmm"}}

      assert parse!("* OK [ALERT] System shutdown\r\n") ==
               {:untagged, {:status, :ok, :alert, "System shutdown"}}

      assert parse!("* BYE logging out\r\n") == {:untagged, {:status, :bye, nil, "logging out"}}
      assert parse!("* PREAUTH welcome\r\n") == {:untagged, {:status, :preauth, nil, "welcome"}}
    end

    test "continuation requests" do
      assert parse!("+ Ready for literal data\r\n") == {:continue, "Ready for literal data"}
      assert parse!("+\r\n") == {:continue, ""}
      assert parse!("+ \r\n") == {:continue, ""}
    end
  end

  describe "untagged data" do
    test "message counts" do
      assert parse!("* 23 EXISTS\r\n") == {:untagged, {:exists, 23}}
      assert parse!("* 5 RECENT\r\n") == {:untagged, {:recent, 5}}
      assert parse!("* 44 EXPUNGE\r\n") == {:untagged, {:expunge, 44}}
    end

    test "CAPABILITY / ENABLED / FLAGS" do
      assert parse!("* CAPABILITY IMAP4rev1 STARTTLS AUTH=GSSAPI\r\n") ==
               {:untagged, {:capability, ["IMAP4REV1", "STARTTLS", "AUTH=GSSAPI"]}}

      assert parse!("* ENABLED CONDSTORE QRESYNC\r\n") ==
               {:untagged, {:enabled, ["CONDSTORE", "QRESYNC"]}}

      assert parse!("* FLAGS (\\Answered \\Flagged \\Deleted \\Seen \\Draft)\r\n") ==
               {:untagged, {:flags, ~w(\\Answered \\Flagged \\Deleted \\Seen \\Draft)}}
    end

    test "LIST with UTF-7 names, NIL delimiter and extended data" do
      assert {:untagged, {:list, l}} = parse!(~S|* LIST (\Noselect) "/" ~/Mail/foo| <> "\r\n")
      assert l.attrs == ["\\Noselect"] and l.delim == "/" and l.mailbox == "~/Mail/foo"

      assert {:untagged, {:list, l}} = parse!(~S|* LIST () NIL inbox| <> "\r\n")
      assert l.delim == nil and l.mailbox == "INBOX"

      assert {:untagged, {:list, l}} =
               parse!(~S|* LIST (\HasNoChildren) "." "&ZeVnLIqe-"| <> "\r\n")

      assert l.mailbox == "日本語"

      assert {:untagged, {:list, l}} =
               parse!(
                 ~S|* LIST (\Subscribed) "/" "Foo" ("CHILDINFO" ("SUBSCRIBED") "OLDNAME" ("Bar"))| <>
                   "\r\n"
               )

      assert l.child_info == ["SUBSCRIBED"] and l.old_name == "Bar"

      assert {:untagged, {:list, l}} = parse!("* LIST () \"/\" {4}\r\na\"b)\r\n")
      assert l.mailbox == "a\"b)"
    end

    test "STATUS" do
      assert {:untagged, {:status_data, s}} =
               parse!(
                 "* STATUS blurdybloop (MESSAGES 231 UIDNEXT 44292 UNSEEN 3 HIGHESTMODSEQ 7011231777)\r\n"
               )

      assert s.mailbox == "blurdybloop"

      assert {s.messages, s.uid_next, s.unseen, s.highest_modseq} ==
               {231, 44292, 3, 7_011_231_777}
    end

    test "SEARCH, with MODSEQ, and SORT" do
      assert parse!("* SEARCH 2 84 882\r\n") == {:untagged, {:search, [2, 84, 882], nil}}
      assert parse!("* SEARCH\r\n") == {:untagged, {:search, [], nil}}

      assert parse!("* SEARCH 2 5 6 7 11 12 18 19 20 23 (MODSEQ 917162500)\r\n") ==
               {:untagged, {:search, [2, 5, 6, 7, 11, 12, 18, 19, 20, 23], 917_162_500}}

      assert parse!("* SORT 2 3 6\r\n") == {:untagged, {:sort, [2, 3, 6]}}
    end

    test "ESEARCH" do
      assert {:untagged, {:esearch, "A282", d}} =
               parse!(~S|* ESEARCH (TAG "A282") UID MIN 2 COUNT 3 ALL 2,10:11| <> "\r\n")

      assert d.uid and d.min == 2 and d.count == 3 and to_string(d.all) == "2,10:11"
      assert ExImap.SearchData.nums(d) == [2, 10, 11]

      assert {:untagged, {:esearch, nil, d}} = parse!("* ESEARCH\r\n")
      refute d.uid
      assert NumSet.empty?(d.all)

      assert {:untagged, {:esearch, "T1", d}} =
               parse!(~S|* ESEARCH (TAG "T1") ALL 1:3 MODSEQ 99| <> "\r\n")

      assert d.modseq == 99
    end

    test "ID and NAMESPACE" do
      assert parse!(~S|* ID ("name" "Cyrus" "version" "1.5")| <> "\r\n") ==
               {:untagged, {:id, %{"name" => "Cyrus", "version" => "1.5"}}}

      assert parse!("* ID NIL\r\n") == {:untagged, {:id, nil}}

      assert {:untagged, {:namespace, ns}} =
               parse!(
                 ~S|* NAMESPACE (("" "/")) (("~" "/")) (("#shared/" "/")("#public/" "/"))| <>
                   "\r\n"
               )

      assert ns.personal == [%{prefix: "", delim: "/"}]
      assert ns.other == [%{prefix: "~", delim: "/"}]
      assert length(ns.shared) == 2

      assert {:untagged, {:namespace, ns}} = parse!(~S|* NAMESPACE (("" ".")) NIL NIL| <> "\r\n")
      assert ns.other == [] and ns.shared == []
    end

    test "VANISHED (QRESYNC)" do
      assert {:untagged, {:vanished, true, s}} =
               parse!("* VANISHED (EARLIER) 41,43:116,118,120:211,214:540\r\n")

      assert to_string(s) == "41,43:116,118,120:211,214:540"
      assert {:untagged, {:vanished, false, s}} = parse!("* VANISHED 405,407,410,425\r\n")
      assert to_string(s) == "405,407,410,425"
    end

    test "unknown responses are preserved" do
      assert parse!("* XFOO 1 (a b)\r\n") == {:untagged, {:unknown, "XFOO", ["1", ["a", "b"]]}}
    end
  end

  describe "FETCH" do
    test "RFC 3501 example with ENVELOPE and BODY" do
      line =
        ~S|* 12 FETCH (FLAGS (\Seen) INTERNALDATE "17-Jul-1996 02:44:25 -0700" RFC822.SIZE 4286 | <>
          ~S|ENVELOPE ("Wed, 17 Jul 1996 02:23:25 -0700 (PDT)" "IMAP4rev1 WG mtg summary and minutes" | <>
          ~S|(("Terry Gray" NIL "gray" "cac.washington.edu")) (("Terry Gray" NIL "gray" "cac.washington.edu")) | <>
          ~S|(("Terry Gray" NIL "gray" "cac.washington.edu")) ((NIL NIL "imap" "cac.washington.edu")) | <>
          ~S|((NIL NIL "minutes" "CNRI.Reston.VA.US")("John Klensin" NIL "KLENSIN" "MIT.EDU")) NIL NIL | <>
          ~S|"<B27397-0100000@cac.washington.edu>") | <>
          ~S|BODY ("TEXT" "PLAIN" ("CHARSET" "US-ASCII") NIL NIL "7BIT" 3028 92))| <> "\r\n"

      assert {:untagged, {:fetch, m}} = parse!(line)
      assert m.seq == 12
      assert m.flags == ["\\Seen"]
      assert m.internal_date == ~U[1996-07-17 09:44:25Z]
      assert m.rfc822_size == 4286

      env = m.envelope
      assert env.date == ~U[1996-07-17 09:23:25Z]
      assert env.subject == "IMAP4rev1 WG mtg summary and minutes"
      assert [%{name: "Terry Gray", mailbox: "gray", host: "cac.washington.edu"}] = env.from
      assert length(env.cc) == 2
      assert ExImap.Address.addr(hd(env.to)) == "imap@cac.washington.edu"
      assert env.bcc == [] and env.in_reply_to == []
      assert env.message_id == "B27397-0100000@cac.washington.edu"

      assert %SinglePart{type: "text", subtype: "plain", size: 3028, lines: 92, extended: false} =
               m.body_structure

      assert m.body_structure.params == %{"charset" => "US-ASCII"}
    end

    test "multipart BODYSTRUCTURE (RFC 3501 example) and parts/1" do
      line =
        ~S|* 1 FETCH (BODYSTRUCTURE (("TEXT" "PLAIN" ("CHARSET" "US-ASCII") NIL NIL "7BIT" 1152 23)| <>
          ~S|("TEXT" "PLAIN" ("CHARSET" "US-ASCII" "NAME" "cc.diff") "<960723163407.20117h@cac.washington.edu>" | <>
          ~S|"Compiler diff" "BASE64" 4554 73) "MIXED"))| <> "\r\n"

      assert {:untagged,
              {:fetch, %{body_structure: %MultiPart{subtype: "mixed", children: [a, b]} = bs}}} =
               parse!(line)

      assert a.size == 1152 and a.lines == 23

      assert b.params["name"] == "cc.diff" and b.encoding == "BASE64" and
               b.description == "Compiler diff"

      assert [{[1], _}, {[2], _}] = ExImap.BodyStructure.parts(bs)
      assert ExImap.BodyStructure.mime_type(bs) == "multipart/mixed"
    end

    test "extended BODYSTRUCTURE with nested message/rfc822 and disposition" do
      line =
        ~S|* 2 FETCH (UID 7 BODYSTRUCTURE ((("text" "plain" ("charset" "utf-8") NIL NIL "quoted-printable" 10 1 NIL NIL NIL NIL)| <>
          ~S|("text" "html" ("charset" "utf-8") NIL NIL "7bit" 20 2 NIL NIL NIL NIL) "alternative" ("boundary" "b2") NIL NIL NIL)| <>
          ~S|("message" "rfc822" NIL NIL NIL "7bit" 300 (NIL "inner" NIL NIL NIL NIL NIL NIL NIL NIL) | <>
          ~S|("text" "plain" NIL NIL NIL "7bit" 5 1 NIL NIL NIL NIL) 9 NIL ("attachment" ("filename" "m.eml")) NIL NIL)| <>
          ~S| "mixed" ("boundary" "b1") NIL ("en" "fr") NIL))| <> "\r\n"

      assert {:untagged, {:fetch, m}} = parse!(line)
      assert m.uid == 7
      bs = m.body_structure

      assert %MultiPart{
               subtype: "mixed",
               extended: true,
               params: %{"boundary" => "b1"},
               language: ["en", "fr"]
             } = bs

      [alt, msg] = bs.children
      assert %MultiPart{subtype: "alternative"} = alt
      assert %SinglePart{type: "message", subtype: "rfc822", lines: 9} = msg
      assert msg.disposition == {"attachment", %{"filename" => "m.eml"}}
      assert msg.message_envelope.subject == "inner"
      assert %SinglePart{type: "text", size: 5} = msg.message_body

      paths = bs |> ExImap.BodyStructure.parts() |> Enum.map(&elem(&1, 0))
      assert paths == [[1], [1, 1], [1, 2], [2]]
    end

    test "body sections, partial, header fields, binary, modseq" do
      line =
        "* 3 FETCH (UID 99 MODSEQ (12345) BODY[HEADER.FIELDS (Subject from)] {14}\r\nSubject: x\r\n\r\n" <>
          " BODY[]<0> {4}\r\nabcd BODY[1.2.TEXT] \"hi\" BODY[2] NIL BINARY[1] ~{3}\r\n\x00\x01\x02 BINARY.SIZE[1] 3 RFC822.SIZE 10)\r\n"

      assert {:untagged, {:fetch, m}} = parse!(line)
      assert m.uid == 99 and m.modseq == 12345
      assert m.body["HEADER.FIELDS (SUBJECT FROM)"] == "Subject: x\r\n\r\n"

      assert Message.body_section(m, section: {:header_fields, ["subject", "FROM"]}) ==
               "Subject: x\r\n\r\n"

      assert Message.body_section(m, partial: {0, 4}) == "abcd"
      assert Message.body_section(m, part: [1, 2], section: :text) == "hi"
      assert Map.has_key?(m.body, "2") and m.body["2"] == nil
      assert Message.binary_section(m, [1]) == <<0, 1, 2>>
      assert m.binary_size == %{"1" => 3}
    end

    test "RFC822 items map onto body keys; unknown items go to other" do
      line = "* 4 FETCH (RFC822 {2}\r\nhi RFC822.HEADER \"h\" X-GM-MSGID 123)\r\n"
      assert {:untagged, {:fetch, m}} = parse!(line)
      assert m.body == %{"" => "hi", "HEADER" => "h"}
      assert m.other == %{"X-GM-MSGID" => "123"}
    end

    test "MIME encoded-word subjects and names are decoded" do
      line =
        ~S|* 5 FETCH (ENVELOPE (NIL "=?UTF-8?B?44GT44KT44Gr44Gh44Gv?= =?iso-8859-1?q?caf=E9?=" | <>
          ~S|(("=?utf-8?q?J=C3=B6rg_M?=" NIL "j" "x.de")) NIL NIL NIL NIL NIL "<a@b> <c@d>" NIL))| <>
          "\r\n"

      assert {:untagged, {:fetch, %{envelope: env}}} = parse!(line)
      assert env.subject == "こんにちはcafé"
      assert hd(env.from).name == "Jörg M"
      assert env.in_reply_to == ["a@b", "c@d"]
      assert env.date == nil
    end

    test "fetch items encoding" do
      enc = fn items, uid -> items |> ExImap.Fetch.encode_items(uid) |> IO.iodata_to_binary() end

      assert enc.([:flags, :envelope], false) == "(FLAGS ENVELOPE)"
      assert enc.([:flags], true) == "(UID FLAGS)"

      assert enc.(
               [
                 {:body_peek,
                  part: [1, 2], section: {:header_fields, ["From", "To"]}, partial: {0, 512}}
               ],
               false
             ) ==
               "(BODY.PEEK[1.2.HEADER.FIELDS (From To)]<0.512>)"

      assert enc.(
               [
                 {:body, []},
                 {:body_peek, section: :text},
                 {:binary_peek, part: [1]},
                 {:binary_size, [1]}
               ],
               false
             ) ==
               "(BODY[] BODY.PEEK[TEXT] BINARY.PEEK[1] BINARY.SIZE[1])"

      assert enc.([{:body_peek, part: [3], section: :mime}, :body_structure, :modseq], false) ==
               "(BODY.PEEK[3.MIME] BODYSTRUCTURE MODSEQ)"
    end
  end

  describe "dates" do
    test "internal date parse/format" do
      assert ExImap.Dates.parse_date_time(" 7-Feb-2024 01:02:03 +0900") ==
               ~U[2024-02-06 16:02:03Z]

      assert ExImap.Dates.format_date_time(~U[2024-02-06 16:02:03Z]) ==
               "06-Feb-2024 16:02:03 +0000"

      assert ExImap.Dates.format_date(~D[1994-02-01]) == "1-Feb-1994"
    end

    test "rfc5322 parse" do
      assert ExImap.Dates.parse_rfc5322("Mon, 2 Dec 2024 10:00:00 GMT") ==
               ~U[2024-12-02 10:00:00Z]

      assert ExImap.Dates.parse_rfc5322("2 Dec 24 10:00 -0130") == ~U[2024-12-02 11:30:00Z]
      assert ExImap.Dates.parse_rfc5322("garbage") == nil
    end
  end
end
