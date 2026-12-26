defmodule ExImap.ClientTest do
  # Client behaviour against a scripted fake server: SASL exchanges,
  # CONDSTORE/QRESYNC (which imapmemserver lacks), literal handling,
  # response routing and connection edge cases.
  use ExUnit.Case, async: true

  alias ExImap.{Client, FakeServer, Message, SASL}

  defp start(script, opts \\ []) do
    {port, _} = fs = FakeServer.start(script)
    {:ok, c} = Client.start_link([host: "127.0.0.1", port: port] ++ opts)
    {c, fs}
  end

  @greet "* OK [CAPABILITY IMAP4rev1 AUTH=PLAIN] hi\r\n"
  @preauth "* PREAUTH [CAPABILITY IMAP4rev1 CONDSTORE QRESYNC ENABLE ESEARCH LITERAL+ IDLE] ok\r\n"

  describe "SASL" do
    test "AUTHENTICATE without SASL-IR sends the initial response after +" do
      ir = Base.encode64("\0u\0p")

      {c, fs} =
        start([
          {:send, @greet},
          {:expect, "T1 AUTHENTICATE PLAIN\r\n"},
          {:send, "+ \r\n"},
          {:expect, ir <> "\r\n"},
          {:send, "T1 OK [CAPABILITY IMAP4rev1 IDLE] done\r\n"}
        ])

      assert :ok = Client.authenticate(c, SASL.plain("u", "p"))
      assert Client.state(c) == :authenticated
      assert Client.has_cap?(c, "IDLE")
      assert :ok = FakeServer.await(fs)
    end

    test "XOAUTH2 failure: empty response to the error challenge, NO is returned" do
      ir = Base.encode64("user=me@x.com\x01auth=Bearer tok\x01\x01")
      err = Base.encode64(~s({"status":"401","schemes":"bearer"}))

      {c, fs} =
        start([
          {:send, "* OK [CAPABILITY IMAP4rev1 SASL-IR AUTH=XOAUTH2] hi\r\n"},
          {:expect, "T1 AUTHENTICATE XOAUTH2 #{ir}\r\n"},
          {:send, "+ #{err}\r\n"},
          {:expect, "\r\n"},
          {:send, "T1 NO [AUTHENTICATIONFAILED] Invalid credentials\r\n"}
        ])

      assert {:error, %ExImap.Error{type: :no, code: :authenticationfailed}} =
               Client.authenticate(c, SASL.xoauth2("me@x.com", "tok"))

      assert Client.state(c) == :not_authenticated
      assert :ok = FakeServer.await(fs)
    end

    test "OAUTHBEARER success refreshes capabilities with an internal CAPABILITY" do
      ir =
        Base.encode64("n,a=me@x.com,\x01host=imap.x.com\x01port=993\x01auth=Bearer tok\x01\x01")

      {c, fs} =
        start([
          {:send, "* OK [CAPABILITY IMAP4rev1 SASL-IR AUTH=OAUTHBEARER] hi\r\n"},
          {:expect, "T1 AUTHENTICATE OAUTHBEARER #{ir}\r\n"},
          {:send, "T1 OK welcome\r\n"},
          {:expect, "T2 CAPABILITY\r\n"},
          {:send, "* CAPABILITY IMAP4rev1 LITERAL+ MOVE\r\nT2 OK\r\n"},
          # held back until caps were refreshed, so LITERAL+ is used
          {:expect, "T3 LOGIN \"a\" {2+}\r\n\xC3\xA9\r\n"},
          {:send, "T3 NO already authenticated\r\n"}
        ])

      assert :ok =
               Client.authenticate(
                 c,
                 SASL.oauthbearer("me@x.com", "tok", host: "imap.x.com", port: 993)
               )

      assert {:error, %ExImap.Error{}} = Client.login(c, "a", "é")
      assert Client.has_cap?(c, "MOVE")
      assert :ok = FakeServer.await(fs)
    end

    test "custom mechanism with multi-step challenges and abort" do
      {c, fs} =
        start([
          {:send, "* OK [CAPABILITY IMAP4rev1 SASL-IR] hi\r\n"},
          {:expect, "T1 AUTHENTICATE X-TEST\r\n"},
          {:send, "+ #{Base.encode64("ping")}\r\n"},
          {:expect, Base.encode64("pong") <> "\r\n"},
          {:send, "+ #{Base.encode64("bad")}\r\n"},
          {:expect, "*\r\n"},
          {:send, "T1 BAD cancelled\r\n"}
        ])

      mech = %SASL{
        mechanism: "X-TEST",
        step: fn
          "ping" -> {:ok, "pong"}
          _ -> {:error, :nope}
        end
      }

      assert {:error, %ExImap.Error{type: :bad}} = Client.authenticate(c, mech)
      assert :ok = FakeServer.await(fs)
    end
  end

  describe "CONDSTORE / QRESYNC (RFC 7162 examples)" do
    test "ENABLE, SELECT with QRESYNC, VANISHED (EARLIER), FETCH CHANGEDSINCE, STORE UNCHANGEDSINCE" do
      {c, fs} =
        start([
          {:send, @preauth},
          {:expect, "T1 ENABLE QRESYNC\r\n"},
          {:send, "* ENABLED QRESYNC\r\nT1 OK Enabled\r\n"},
          {:expect, "T2 SELECT INBOX (QRESYNC (67890007 90060115194045000 41:211,214:541))\r\n"},
          {:send,
           "* OK [CLOSED]\r\n" <>
             "* 314 EXISTS\r\n" <>
             "* 0 RECENT\r\n" <>
             "* OK [UIDVALIDITY 67890007] UIDVALIDITY\r\n" <>
             "* OK [UIDNEXT 567] Predicted next UID\r\n" <>
             "* FLAGS (\\Answered \\Flagged \\Deleted \\Seen \\Draft)\r\n" <>
             "* OK [PERMANENTFLAGS (\\Deleted \\Seen \\*)] Limited\r\n" <>
             "* OK [HIGHESTMODSEQ 90060115205545359] Highest mailbox mod-sequence\r\n" <>
             "* VANISHED (EARLIER) 41,43:116,118,120:211,214:540\r\n" <>
             "* 49 FETCH (UID 117 FLAGS (\\Seen \\Answered) MODSEQ (90060115194045001))\r\n" <>
             "* 50 FETCH (UID 119 FLAGS (\\Draft $MDNSent) MODSEQ (90060115194045308))\r\n" <>
             "T2 OK [READ-WRITE] mailbox selected\r\n"},
          {:expect, "T3 UID FETCH 300:500 (UID FLAGS) (CHANGEDSINCE 12345 VANISHED)\r\n"},
          {:send,
           "* VANISHED (EARLIER) 300:310,405,411\r\n" <>
             "* 1 FETCH (UID 404 MODSEQ (65402) FLAGS (\\Seen))\r\n" <>
             "* 2 FETCH (UID 406 MODSEQ (75403) FLAGS (\\Deleted))\r\n" <>
             "T3 OK Conditional UID FETCH completed\r\n"},
          {:expect, "T4 STORE 5,7,9 (UNCHANGEDSINCE 320162338) +FLAGS.SILENT (\\Deleted)\r\n"},
          {:send,
           "* 5 FETCH (MODSEQ (320162350))\r\n" <>
             "T4 OK [MODIFIED 7,9] Conditional STORE failed\r\n"},
          {:expect, "T5 SEARCH MODSEQ 620162338\r\n"},
          {:send,
           "* SEARCH 2 5 6 7 11 12 18 19 20 23 (MODSEQ 917162500)\r\nT5 OK Search complete\r\n"},
          {:expect, "T6 FETCH 1:* (FLAGS MODSEQ)\r\n"},
          {:send, "* 1 FETCH (FLAGS () MODSEQ (624140003))\r\nT6 OK\r\n"}
        ])

      assert Client.state(c) == :authenticated
      assert {:ok, ["QRESYNC"]} = Client.enable(c, "QRESYNC")

      assert {:ok, sel} =
               Client.select(c, "INBOX",
                 qresync: {67_890_007, 90_060_115_194_045_000, "41:211,214:541"}
               )

      assert sel.num_messages == 314 and sel.uid_validity == 67_890_007 and sel.uid_next == 567
      assert sel.highest_modseq == 90_060_115_205_545_359
      assert sel.permanent_flags == ["\\Deleted", "\\Seen", "\\*"]
      assert to_string(sel.vanished) == "41,43:116,118,120:211,214:540"

      assert [%Message{uid: 117, modseq: 90_060_115_194_045_001}, %Message{uid: 119}] =
               sel.changed

      refute sel.read_only

      assert {:ok, msgs, vanished} =
               Client.uid_fetch(c, 300..500, [:flags], changed_since: 12345, vanished: true)

      assert to_string(vanished) == "300:310,405,411"
      assert Enum.map(msgs, &{&1.uid, &1.modseq}) == [{404, 65402}, {406, 75403}]

      assert {:ok, [%Message{seq: 5, modseq: 320_162_350}], modified} =
               Client.store(c, [7, 5, 9], :add, "\\Deleted",
                 silent: true,
                 unchanged_since: 320_162_338
               )

      assert to_string(modified) == "7,9"

      assert {:ok, r} = Client.search(c, modseq: 620_162_338)
      assert ExImap.SearchData.nums(r) == [2, 5, 6, 7, 11, 12, 18, 19, 20, 23]
      assert r.modseq == 917_162_500

      assert {:ok, [%Message{modseq: 624_140_003, flags: []}]} =
               Client.fetch(c, :all, [:flags, :modseq])

      assert :ok = FakeServer.await(fs)
    end

    test "SELECT (CONDSTORE), NOMODSEQ, unilateral VANISHED to subscriber" do
      {c, fs} =
        start(
          [
            {:send, @preauth},
            {:expect, "T1 EXAMINE \"Foo\" (CONDSTORE)\r\n"},
            {:send, "* 3 EXISTS\r\n* OK [NOMODSEQ] none\r\nT1 OK [READ-ONLY] done\r\n"},
            {:expect, "T2 NOOP\r\n"},
            {:send,
             "* VANISHED 5:6\r\n* 1 FETCH (UID 1 FLAGS (\\Seen))\r\n* 4 EXISTS\r\nT2 OK\r\n"}
          ],
          subscriber: self()
        )

      assert {:ok, sel} = Client.examine(c, "Foo", condstore: true)
      assert sel.read_only and sel.nomodseq and sel.num_messages == 3
      assert :ok = Client.noop(c)
      assert_receive {:ex_imap, ^c, {:vanished, false, set}}
      assert to_string(set) == "5:6"
      assert_receive {:ex_imap, ^c, {:fetch, %Message{seq: 1, uid: 1, flags: ["\\Seen"]}}}
      assert_receive {:ex_imap, ^c, {:exists, 4}}
      assert Client.mailbox(c).num_messages == 4
      assert :ok = FakeServer.await(fs)
    end
  end

  describe "literals and routing" do
    test "rejected synchronising literal fails the command and unblocks the queue" do
      {c, fs} =
        start([
          {:send, @greet},
          {:expect, "T1 APPEND INBOX {5}\r\n"},
          {:send, "T1 NO [TOOBIG] too big\r\n"},
          {:expect, "T2 NOOP\r\n"},
          {:send, "T2 OK\r\n"}
        ])

      parent = self()
      spawn_link(fn -> send(parent, {:append, Client.append(c, "INBOX", "hello")}) end)
      Process.sleep(50)
      # submitted while APPEND is blocked on its literal; queued, then sent
      assert :ok = Client.noop(c)
      assert_receive {:append, {:error, %ExImap.Error{code: :toobig}}}
      assert :ok = FakeServer.await(fs)
    end

    test "APPEND with continuation, flags and date; APPENDUID" do
      {c, fs} =
        start([
          {:send, @greet},
          {:expect, "T1 APPEND \"Drafts\" (\\Draft) \"01-Feb-2024 10:20:30 +0000\" {5}\r\n"},
          {:send, "+ go ahead\r\n"},
          {:expect, "hello\r\n"},
          {:send, "T1 OK [APPENDUID 38505 3955] APPEND completed\r\n"}
        ])

      assert {:ok, %ExImap.AppendData{uid_validity: 38505, uid: 3955}} =
               Client.append(c, "Drafts", "hello",
                 flags: ["\\Draft"],
                 internal_date: ~U[2024-02-01 10:20:30Z]
               )

      assert :ok = FakeServer.await(fs)
    end

    test "a malformed response code does not hide the result of the command" do
      {c, fs} =
        start([
          {:send, @greet},
          {:expect, "T1 APPEND INBOX {5}\r\n"},
          {:send, "+ go ahead\r\n"},
          {:expect, "hello\r\n"},
          {:send, "* OK [UIDNEXT x] ignored\r\nT1 OK [APPENDUID x y] done\r\n"}
        ])

      assert {:ok, %ExImap.AppendData{uid: nil}} =
               Client.append(c, "INBOX", "hello", timeout: 1_000)

      assert :ok = FakeServer.await(fs)
    end

    test "ESEARCH is matched by its TAG correlator; RETURN options are sent" do
      {c, fs} =
        start([
          {:send, @preauth},
          {:expect, "T1 UID SEARCH RETURN (MIN COUNT) UNSEEN SUBJECT \"hi\"\r\n"},
          {:send,
           "* ESEARCH (TAG \"T99\") UID MIN 1\r\n* ESEARCH (TAG \"T1\") UID MIN 4 COUNT 2\r\nT1 OK\r\n"}
        ])

      assert {:ok, r} =
               Client.uid_search(c, [not_flag: "\\Seen", subject: "hi"], return: [:min, :count])

      assert r.uid and r.min == 4 and r.count == 2
      assert :ok = FakeServer.await(fs)
    end

    test "non-ASCII search strings use CHARSET UTF-8 and literals on IMAP4rev1" do
      {c, fs} =
        start([
          {:send, @preauth},
          {:expect, "T1 SEARCH CHARSET UTF-8 SUBJECT {2+}\r\n\xC3\xA9 KEYWORD $Foo\r\n"},
          {:send, "* SEARCH 1\r\nT1 OK\r\n"}
        ])

      assert {:ok, r} = Client.search(c, subject: "é", flag: "$Foo")
      assert ExImap.SearchData.nums(r) == [1]
      assert :ok = FakeServer.await(fs)
    end

    test "mailbox names are modified UTF-7 encoded/decoded on IMAP4rev1" do
      {c, fs} =
        start([
          {:send, @preauth},
          {:expect, "T1 LIST \"\" \"*\"\r\n"},
          {:send,
           "* LIST (\\HasNoChildren) \".\" \"&ZeVnLIqe-\"\r\n* LIST () \".\" Inbox\r\nT1 OK\r\n"},
          {:expect, "T2 CREATE \"&ZeVnLIqe-.&-co\"\r\n"},
          {:send, "T2 OK\r\n"},
          {:expect, "T3 STATUS INBOX (MESSAGES)\r\n"},
          {:send, "* STATUS \"inbox\" (MESSAGES 3)\r\nT3 OK\r\n"}
        ])

      assert {:ok, [%{mailbox: "日本語", delim: "."}, %{mailbox: "INBOX"}]} = Client.list(c)
      assert :ok = Client.create(c, "日本語.&co")
      assert {:ok, %{messages: 3, mailbox: "INBOX"}} = Client.status(c, "inbox", [:messages])
      assert :ok = FakeServer.await(fs)
    end

    test "ID, NAMESPACE" do
      {c, fs} =
        start([
          {:send, @preauth},
          {:expect, "T1 ID (\"name\" \"ex_imap\")\r\n"},
          {:send, "* ID (\"name\" \"Dovecot\")\r\nT1 OK\r\n"},
          {:expect, "T2 NAMESPACE\r\n"},
          {:send, "* NAMESPACE ((\"\" \".\")) NIL NIL\r\nT2 OK\r\n"},
          {:expect, "T3 ID NIL\r\n"},
          {:send, "* ID NIL\r\nT3 OK\r\n"}
        ])

      assert {:ok, %{"name" => "Dovecot"}} = Client.id(c, %{"name" => "ex_imap"})

      assert {:ok, %ExImap.NamespaceData{personal: [%{prefix: "", delim: "."}]}} =
               Client.namespace(c)

      assert {:ok, nil} = Client.id(c)
      assert :ok = FakeServer.await(fs)
    end

    test "IDLE stop while the server is slow to answer" do
      {c, fs} =
        start(
          [
            {:send, @preauth},
            {:expect, "T1 IDLE\r\n"},
            {:send, "+ idling\r\n"},
            {:send, "* 2 EXPUNGE\r\n* 9 EXISTS\r\n"},
            {:expect, "DONE\r\n"},
            {:sleep, 50},
            {:send, "T1 OK IDLE terminated\r\n"}
          ],
          subscriber: self()
        )

      assert :ok = Client.idle(c)
      assert_receive {:ex_imap, ^c, {:expunge, 2}}
      assert_receive {:ex_imap, ^c, {:exists, 9}}
      assert :ok = Client.idle_done(c)
      assert :ok = FakeServer.await(fs)
    end
  end

  describe "dead connections during IDLE" do
    @idling [{:send, @preauth}, {:expect, "T1 IDLE\r\n"}, {:send, "+ idling\r\n"}]
    @restart [idle_restart: 20, idle_restart_timeout: 50]

    test "no answer to DONE closes the connection" do
      {c, fs} = start(@idling ++ [{:expect, "DONE\r\n"}, :wait_close], subscribed(@restart))

      assert :ok = Client.idle(c)
      assert_receive {:ex_imap, ^c, {:closed, :idle_timeout}}, 1_000
      assert :ok = FakeServer.await(fs)
    end

    test "no answer to the new IDLE closes the connection" do
      script =
        @idling ++
          [
            {:expect, "DONE\r\n"},
            {:send, "T1 OK done\r\n"},
            {:expect, "T2 IDLE\r\n"},
            :wait_close
          ]

      {c, fs} = start(script, subscribed(@restart))

      assert :ok = Client.idle(c)
      assert_receive {:ex_imap, ^c, {:closed, :idle_timeout}}, 1_000
      assert :ok = FakeServer.await(fs)
    end

    test "an answered restart keeps the connection past the deadline" do
      script =
        @idling ++
          [
            {:expect, "DONE\r\n"},
            {:send, "T1 OK done\r\n"},
            {:expect, "T2 IDLE\r\n"},
            {:send, "+ idling\r\n"},
            {:sleep, 300},
            {:send, "* 5 EXISTS\r\n"}
          ]

      {c, fs} = start(script, subscribed(idle_restart: 1_000, idle_restart_timeout: 100))

      assert :ok = Client.idle(c)
      assert :ok = FakeServer.await(fs)
      assert_receive {:ex_imap, ^c, {:exists, 5}}
      refute_received {:ex_imap, ^c, {:closed, _}}
    end

    defp subscribed(opts), do: [subscriber: self()] ++ opts
  end

  test "status reports and crash logs leave out credentials" do
    {c, _fs} = start([{:send, @greet}])
    ref = make_ref()
    send(c, {:"$gen_call", {self(), ref}, {:cmd, :login, {"u", "hunter2"}}})
    assert [%{kind: :login}] = :sys.get_state(c).pending

    refute c |> :sys.get_status() |> inspect(limit: :infinity) =~ "hunter2"

    message = {:"$gen_call", {self(), ref}, {:cmd, :login, {"u", "hunter2"}}}
    refute inspect(Client.format_status(%{message: message})) =~ "hunter2"
  end

  describe "connection edge cases" do
    test "BYE and close are reported; pending callers get :closed" do
      {c, fs} =
        start(
          [
            {:send, @greet},
            {:expect, "T1 NOOP\r\n"},
            {:send, "* BYE server shutting down\r\n"},
            :close
          ],
          subscriber: self()
        )

      Process.flag(:trap_exit, true)
      assert {:error, :closed} = Client.noop(c)
      assert_receive {:ex_imap, ^c, {:bye, "server shutting down"}}
      assert_receive {:ex_imap, ^c, {:closed, :closed}}
      assert :ok = FakeServer.await(fs)
    end

    test "greeting BYE fails start" do
      {port, _} = fs = FakeServer.start([{:send, "* BYE go away\r\n"}, :close])
      Process.flag(:trap_exit, true)

      assert {:error, %ExImap.Error{type: :bye, text: "go away"}} =
               Client.start_link(host: "127.0.0.1", port: port)

      assert :ok = FakeServer.await(fs)
    end

    test "STARTTLS refuses a PREAUTH greeting" do
      {port, _} = fs = FakeServer.start([{:send, "* PREAUTH hi\r\n"}, :wait_close])
      Process.flag(:trap_exit, true)

      assert {:error, :preauth_on_unencrypted_connection} =
               Client.start_link(host: "127.0.0.1", port: port, tls: :starttls)

      assert :ok = FakeServer.await(fs)
    end

    @tag :capture_log
    test "unparseable responses are skipped and invalid arguments are rejected locally" do
      {c, fs} =
        start([
          {:send, @greet},
          {:expect, "T2 NOOP\r\n"},
          {:send, "* 1 FETCH (BODY[] {3}\r\nab)\r\n"},
          {:send, "* 1 FETCH (UID\r\n"},
          {:send, "T2 OK\r\n"}
        ])

      assert {:error, {:invalid_argument, _}} = Client.store(c, 1, :add, ["has space"])
      assert :ok = Client.noop(c)
      assert :ok = FakeServer.await(fs)
    end
  end
end
