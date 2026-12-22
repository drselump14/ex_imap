defmodule ExImap.IntegrationCase do
  @moduledoc false
  # Client tests that run against a real server. The same tests run against
  # go-imap's imapserver (ExImap.TestServer) and against ExImap.Server
  # (ExImap.ElixirServer), so both must behave the same:
  #
  #     use ExImap.IntegrationCase, backend: ExImap.TestServer

  defmacro __using__(opts) do
    quote location: :keep do
      use ExUnit.Case, async: false

      alias ExImap.{Client, Message, NumSet, SASL, SearchData}

      @backend unquote(opts[:backend])
      @moduletag :integration

      setup_all do
        server = @backend.start!()
        on_exit(fn -> @backend.stop(server) end)
        {:ok, server: server}
      end

      # -- helpers ---------------------------------------------------------------

      defp connect(server, which \\ :plain, opts \\ []) do
        {host, port} = Map.fetch!(server, which)
        {:ok, c} = Client.start_link([host: host, port: port] ++ opts)
        c
      end

      defp login(server, which \\ :plain, opts \\ []) do
        c = connect(server, which, opts)
        assert :ok = Client.login(c, "user", "pass")
        c
      end

      defp unique(prefix \\ "t"), do: "#{prefix}-#{System.unique_integer([:positive])}"

      defp msg(subject, body \\ nil) do
        "From: Alice <a@example.com>\r\nTo: b@example.com\r\nSubject: #{subject}\r\n" <>
          "Date: Mon, 02 Dec 2024 10:00:00 +0000\r\nMessage-ID: <#{subject}@example.com>\r\n\r\n" <>
          (body || "body of #{subject}\r\n")
      end

      # Creates a fresh mailbox with `n` messages and selects it.
      defp fresh_mailbox(c, n, flags \\ []) do
        mbox = unique("box")
        assert :ok = Client.create(c, mbox)
        for i <- 1..n//1, do: {:ok, _} = Client.append(c, mbox, msg("m#{i}"), flags: flags)
        {:ok, _} = Client.select(c, mbox)
        mbox
      end

      # -- connection & auth ---------------------------------------------------------

      describe "connection and authentication" do
        test "greeting, capabilities, login, state", %{server: s} do
          c = connect(s)
          assert Client.state(c) == :not_authenticated
          caps = Client.capabilities(c)
          assert "IMAP4REV2" in caps
          assert "AUTH=PLAIN" in caps
          assert Client.has_cap?(c, "imap4rev1")
          # implied by IMAP4rev2
          assert Client.has_cap?(c, "LITERAL-")
          assert {:ok, list} = Client.capability(c)
          assert "IMAP4REV1" in list

          assert :ok = Client.login(c, "user", "pass")
          assert Client.state(c) == :authenticated
          # capabilities are refreshed after login
          assert Client.has_cap?(c, "IDLE")
          assert :ok = Client.logout(c)
        end

        test "bad credentials return an ExImap.Error", %{server: s} do
          c = connect(s)
          assert {:error, %ExImap.Error{type: :no}} = Client.login(c, "user", "wrong")
          assert Client.state(c) == :not_authenticated
        end

        test "password needing a literal (non-ASCII without UTF-8 quoting)", %{server: s} do
          # Goes over the REV1 server (no UTF-8 quoting) -> sent as a literal.
          c = connect(s, :rev1)
          assert {:error, %ExImap.Error{type: :no}} = Client.login(c, "user", "pässwörd")
          assert :ok = Client.login(c, "user", "pass")
        end

        test "AUTHENTICATE PLAIN with SASL-IR", %{server: s} do
          c = connect(s)
          assert Client.has_cap?(c, "SASL-IR")
          assert :ok = Client.authenticate(c, SASL.plain("user", "pass"))
          assert Client.state(c) == :authenticated
          assert {:ok, _} = Client.list(c)
        end

        test "AUTHENTICATE PLAIN failure", %{server: s} do
          c = connect(s)

          assert {:error, %ExImap.Error{type: :no}} =
                   Client.authenticate(c, SASL.plain("user", "nope"))

          # connection still usable
          assert :ok = Client.login(c, "user", "pass")
        end

        test "STARTTLS", %{server: s} do
          c = connect(s, :plain, tls: :starttls, ssl_opts: [verify: :verify_none])
          refute Client.has_cap?(c, "STARTTLS")
          assert :ok = Client.login(c, "user", "pass")
          assert {:ok, %ExImap.SelectData{}} = Client.select(c, "INBOX")
        end

        test "implicit TLS", %{server: s} do
          c = connect(s, :tls, tls: true, ssl_opts: [verify: :verify_none])
          assert :ok = Client.login(c, "user", "pass")
          assert :ok = Client.noop(c)
        end

        test "TLS certificate verification failure is reported", %{server: s} do
          {host, port} = s.tls
          Process.flag(:trap_exit, true)
          assert {:error, _} = Client.start_link(host: host, port: port, tls: true)
        end

        test "ID, NAMESPACE, ENABLE", %{server: s} do
          c = login(s)
          # imapmemserver does not implement ID; the BAD must surface as an error
          assert {:error, %ExImap.Error{type: :bad}} =
                   Client.id(c, %{"name" => "ex_imap", "version" => "0.1.0"})

          assert {:ok, %ExImap.NamespaceData{personal: [%{prefix: _, delim: "/"} | _]}} =
                   Client.namespace(c)

          assert {:ok, enabled} = Client.enable(c, ["UTF8=ACCEPT"])
          assert is_list(enabled)
        end
      end

      # -- mailbox commands -------------------------------------------------------

      describe "mailboxes" do
        test "list, create, rename, delete, subscribe", %{server: s} do
          c = login(s)
          {:ok, l} = Client.list(c, "", "*")
          names = Enum.map(l, & &1.mailbox)
          assert "INBOX" in names and "Archive" in names and "Sent" in names
          assert Enum.all?(l, &(&1.delim == "/"))

          name = unique("Parent")
          assert :ok = Client.create(c, name)
          assert :ok = Client.create(c, name <> "/child")
          {:ok, l} = Client.list(c, "", name <> "*", return: [:children])
          assert Enum.sort(Enum.map(l, & &1.mailbox)) == [name, name <> "/child"]
          # (imapmemserver ignores RETURN (CHILDREN), so attrs are not asserted)

          assert :ok = Client.rename(c, name <> "/child", name <> "/renamed")
          {:ok, [l]} = Client.list(c, "", name <> "/%")
          assert l.mailbox == name <> "/renamed"

          assert :ok = Client.subscribe_mailbox(c, name <> "/renamed")
          {:ok, subs} = Client.list(c, "", "*", select: [:subscribed])

          assert Enum.any?(
                   subs,
                   &(&1.mailbox == name <> "/renamed" and "\\Subscribed" in &1.attrs)
                 )

          assert :ok = Client.unsubscribe_mailbox(c, name <> "/renamed")

          assert :ok = Client.delete(c, name <> "/renamed")
          {:ok, l} = Client.list(c, "", name <> "/*")
          assert l == []
          assert {:error, %ExImap.Error{type: :no}} = Client.delete(c, unique("nonexistent"))
        end

        test "non-ASCII mailbox names round-trip (UTF-8 server)", %{server: s} do
          c = login(s)
          name = "Entwürfe & 日本語 " <> unique()
          assert :ok = Client.create(c, name)
          {:ok, l} = Client.list(c, "", "*")
          assert name in Enum.map(l, & &1.mailbox)
          assert {:ok, %{mailbox: ^name}} = Client.status(c, name, [:messages])
          assert {:ok, _} = Client.select(c, name)
        end

        test "non-ASCII mailbox names round-trip (modified UTF-7 on IMAP4rev1)", %{server: s} do
          c = login(s, :rev1)
          name = "Entwürfe & 日本語 " <> unique()
          assert :ok = Client.create(c, name)
          {:ok, l} = Client.list(c, "", "*")
          assert name in Enum.map(l, & &1.mailbox)
          assert {:ok, _} = Client.select(c, name)
        end

        test "LIST-STATUS", %{server: s} do
          c = login(s)
          mbox = fresh_mailbox(c, 2)
          {:ok, l} = Client.list(c, "", mbox, return: [{:status, [:messages, :uid_next]}])
          assert [%{mailbox: ^mbox, status: %{messages: 2}}] = l
        end

        test "STATUS", %{server: s} do
          c = login(s)
          mbox = fresh_mailbox(c, 3, ["\\Seen"])
          {:ok, _} = Client.append(c, mbox, msg("unseen"))

          assert {:ok, st} =
                   Client.status(c, mbox, [
                     :messages,
                     :uid_next,
                     :uid_validity,
                     :unseen,
                     :deleted,
                     :size
                   ])

          assert st.mailbox == mbox
          assert st.messages == 4 and st.unseen == 1 and st.deleted == 0
          assert st.uid_next == 5 and st.uid_validity > 0 and st.size > 0
        end

        test "SELECT / EXAMINE / UNSELECT", %{server: s} do
          c = login(s)
          mbox = fresh_mailbox(c, 2)

          assert {:ok, sel} = Client.select(c, mbox)
          assert sel.num_messages == 2 and sel.uid_next == 3 and sel.uid_validity > 0
          assert is_list(sel.flags)
          assert "\\*" in sel.permanent_flags
          refute sel.read_only
          assert Client.state(c) == :selected
          assert %{name: ^mbox, num_messages: 2} = Client.mailbox(c)

          assert {:ok, ex} = Client.examine(c, mbox)
          assert ex.read_only

          assert :ok = Client.unselect(c)
          assert Client.state(c) == :authenticated
          assert Client.mailbox(c) == nil

          assert {:error, %ExImap.Error{}} = Client.select(c, unique("missing"))
          assert Client.state(c) == :authenticated
        end
      end

      # -- messages ---------------------------------------------------------------

      describe "append and fetch" do
        test "append returns APPENDUID; fetch flags, uid, dates, size, envelope", %{server: s} do
          c = login(s)
          mbox = unique("box")
          :ok = Client.create(c, mbox)
          date = ~U[2023-05-06 07:08:09Z]
          raw = msg("hello")

          assert {:ok, %ExImap.AppendData{uid: 1, uid_validity: v}} =
                   Client.append(c, mbox, raw,
                     flags: ["\\Flagged", "$Label1"],
                     internal_date: date
                   )

          assert v > 0
          {:ok, _} = Client.select(c, mbox)

          assert {:ok, [m]} =
                   Client.fetch(c, 1, [
                     :uid,
                     :flags,
                     :internal_date,
                     :rfc822_size,
                     :envelope,
                     :body_structure
                   ])

          assert %Message{seq: 1, uid: 1, rfc822_size: size} = m
          assert size == byte_size(raw)
          # imapmemserver lower-cases keywords; system flags are canonicalised by the client
          assert Enum.sort(Enum.map(m.flags, &String.downcase/1)) == ["$label1", "\\flagged"]
          assert "\\Flagged" in m.flags
          assert m.internal_date == date
          assert m.envelope.subject == "hello"
          assert m.envelope.message_id == "hello@example.com"
          assert [%{name: "Alice", mailbox: "a", host: "example.com"}] = m.envelope.from
          assert m.envelope.date == ~U[2024-12-02 10:00:00Z]

          assert %ExImap.BodyStructure.SinglePart{type: "text", subtype: "plain"} =
                   m.body_structure
        end

        test "fetch body sections: full, header fields, text, partial, peek", %{server: s} do
          c = login(s)
          _mbox = fresh_mailbox(c, 1)
          raw = msg("m1")
          [header, body] = String.split(raw, "\r\n\r\n", parts: 2)

          items = [
            {:body_peek, []},
            {:body_peek, section: :header},
            {:body_peek, section: :text},
            {:body_peek, section: {:header_fields, ["Subject"]}},
            {:body_peek, partial: {0, 10}}
          ]

          assert {:ok, [m]} = Client.uid_fetch(c, 1, items)
          assert m.uid == 1
          assert Message.body_section(m, []) == raw
          assert Message.body_section(m, section: :header) == header <> "\r\n\r\n"
          assert Message.body_section(m, section: :text) == body

          assert Message.body_section(m, section: {:header_fields, ["subject"]}) ==
                   "Subject: m1\r\n\r\n"

          assert Message.body_section(m, partial: {0, 10}) == binary_part(raw, 0, 10)

          # peek did not set \Seen
          {:ok, [m]} = Client.fetch(c, 1, [:flags])
          refute "\\Seen" in m.flags
          # BODY[] does
          {:ok, [_]} = Client.fetch(c, 1, [{:body, []}])
          {:ok, [m]} = Client.fetch(c, 1, [:flags])
          assert "\\Seen" in m.flags
        end

        test "large message uses a synchronising literal; binary body survives", %{server: s} do
          c = login(s)
          mbox = unique("box")
          :ok = Client.create(c, mbox)

          body =
            for(i <- 1..20_000, into: "", do: <<rem(i, 94) + 33>>) |> String.replace("=", "x")

          big = msg("big", body <> "\r\n")
          assert byte_size(big) > 4096

          assert {:ok, %{uid: 1}} = Client.append(c, mbox, big)
          {:ok, _} = Client.select(c, mbox)
          assert {:ok, [m]} = Client.fetch(c, "1:*", [{:body_peek, []}, :rfc822_size])
          assert m.rfc822_size == byte_size(big)
          assert m.body[""] == big
        end

        test "multipart BODYSTRUCTURE and part fetch", %{server: s} do
          c = login(s)
          mbox = unique("box")
          :ok = Client.create(c, mbox)

          raw =
            "From: a@example.com\r\nSubject: mp\r\nMIME-Version: 1.0\r\n" <>
              "Content-Type: multipart/mixed; boundary=XX\r\n\r\n" <>
              "--XX\r\nContent-Type: text/plain; charset=utf-8\r\n\r\nhello part one\r\n" <>
              "--XX\r\nContent-Type: application/octet-stream; name=\"f.bin\"\r\n" <>
              "Content-Disposition: attachment; filename=\"f.bin\"\r\nContent-Transfer-Encoding: base64\r\n\r\n" <>
              "AAECAw==\r\n--XX--\r\n"

          {:ok, _} = Client.append(c, mbox, raw)
          {:ok, _} = Client.select(c, mbox)

          assert {:ok, [m]} =
                   Client.fetch(c, 1, [
                     :body_structure,
                     {:body_peek, part: [1]},
                     {:binary_peek, part: [2]}
                   ])

          bs = m.body_structure
          assert %ExImap.BodyStructure.MultiPart{subtype: "mixed", children: [p1, p2]} = bs
          assert p1.type == "text" and p1.params["charset"] == "utf-8"
          assert p2.disposition == {"attachment", %{"filename" => "f.bin"}}
          assert Message.body_section(m, part: [1]) == "hello part one"
          assert Message.binary_section(m, [2]) == <<0, 1, 2, 3>>
        end
      end

      describe "store, search, copy, move, expunge" do
        test "STORE add/remove/set, silent", %{server: s} do
          c = login(s)
          fresh_mailbox(c, 3)

          assert {:ok, msgs} = Client.store(c, "1:2", :add, ["\\Seen", "$Work"])
          assert Enum.map(msgs, & &1.seq) == [1, 2]

          assert Enum.all?(
                   msgs,
                   &("\\Seen" in &1.flags and
                       "$work" in Enum.map(&1.flags, fn f -> String.downcase(f) end))
                 )

          assert {:ok, [m]} = Client.uid_store(c, 2, :remove, "$Work")
          assert m.uid == 2 and m.flags == ["\\Seen"]

          assert {:ok, []} = Client.store(c, 3, :set, ["\\Flagged"], silent: true)
          {:ok, msgs} = Client.fetch(c, "1:*", [:flags])

          assert Enum.map(msgs, &Enum.sort(Enum.map(&1.flags, fn f -> String.downcase(f) end))) ==
                   [["$work", "\\seen"], ["\\seen"], ["\\flagged"]]

          assert {:error, {:invalid_argument, _}} = Client.store(c, 1, :add, ["bad flag"])
        end

        test "UID SEARCH with criteria and ESEARCH return options", %{server: s} do
          c = login(s)
          fresh_mailbox(c, 5)
          {:ok, _} = Client.store(c, "2,4", :add, ["\\Seen"])
          {:ok, _} = Client.store(c, 5, :add, ["\\Flagged"])

          assert {:ok, %SearchData{} = r} = Client.uid_search(c, all: true)
          assert SearchData.nums(r) == [1, 2, 3, 4, 5]

          assert {:ok, r} = Client.uid_search(c, flag: "\\Seen")
          assert SearchData.nums(r) == [2, 4]
          assert {:ok, r} = Client.uid_search(c, not_flag: ["\\Seen", "\\Flagged"])
          assert SearchData.nums(r) == [1, 3]
          assert {:ok, r} = Client.uid_search(c, subject: "m3")
          assert SearchData.nums(r) == [3]
          assert {:ok, r} = Client.uid_search(c, or: {[subject: "m1"], [subject: "m5"]})
          assert SearchData.nums(r) == [1, 5]
          assert {:ok, r} = Client.uid_search(c, uid: 2..4, not: [flag: "\\Seen"])
          assert SearchData.nums(r) == [3]

          assert {:ok, r} =
                   Client.search(c,
                     header: {"Message-ID", "<m4@example.com>"},
                     since: ~D[2000-01-01]
                   )

          assert SearchData.nums(r) == [4]
          assert {:ok, r} = Client.uid_search(c, body: "body of m2", larger: 10)
          assert SearchData.nums(r) == [2]

          assert {:ok, r} = Client.uid_search(c, [flag: "\\Seen"], return: [:min, :max, :count])
          assert {r.min, r.max, r.count} == {2, 4, 2}

          assert {:ok, r} = Client.uid_search(c, subject: "nothing-matches")
          assert SearchData.nums(r) == []
        end

        test "COPY and MOVE with COPYUID", %{server: s} do
          c = login(s)
          src = fresh_mailbox(c, 3)
          dst = unique("dst")
          :ok = Client.create(c, dst)

          assert {:ok, %ExImap.CopyData{source_uids: su, dest_uids: du}} =
                   Client.uid_copy(c, "1:2", dst)

          assert to_string(su) == "1:2" and to_string(du) == "1:2"

          assert {:ok, %ExImap.CopyData{source_uids: su}} = Client.uid_move(c, 3, dst)
          assert to_string(su) == "3"
          assert {:ok, %{messages: 3}} = Client.status(c, dst, [:messages])
          assert Client.mailbox(c).num_messages == 2
          assert Client.mailbox(c).name == src
        end

        test "EXPUNGE and UID EXPUNGE", %{server: s} do
          c = login(s)
          fresh_mailbox(c, 5)
          {:ok, _} = Client.store(c, "2,4", :add, ["\\Deleted"], silent: true)
          assert {:ok, seqs} = Client.expunge(c)
          # seq numbers are relative to the mailbox at the time of each EXPUNGE
          assert Enum.sort(seqs) in [[2, 3], [2, 4]]
          assert Client.mailbox(c).num_messages == 3

          {:ok, _} = Client.uid_store(c, "1,5", :add, ["\\Deleted"], silent: true)
          assert {:ok, [_]} = Client.uid_expunge(c, 5)
          {:ok, msgs} = Client.fetch(c, "1:*", [:uid])
          assert Enum.map(msgs, & &1.uid) == [1, 3]
        end

        test "concurrent pipelined commands from many processes", %{server: s} do
          c = login(s)
          fresh_mailbox(c, 10)

          results =
            1..10
            |> Task.async_stream(
              fn i -> Client.fetch(c, i, [:uid, {:body_peek, section: :header}]) end,
              max_concurrency: 10
            )
            |> Enum.map(fn {:ok, {:ok, [m]}} ->
              {m.seq, m.uid, m.body["HEADER"] =~ "Subject: m#{m.seq}"}
            end)

          assert results == for(i <- 1..10, do: {i, i, true})
        end
      end

      test "SEARCHRES: a saved result is used as a set", %{server: s} do
        c = login(s)
        fresh_mailbox(c, 4)
        {:ok, _} = Client.search(c, [subject: "m3"], return: [:save])
        assert {:ok, [%{seq: 3, uid: 3}]} = Client.fetch(c, :searchres, [:uid])
        assert {:ok, [%{uid: 3}]} = Client.uid_store(c, :searchres, :add, ["\\Flagged"])
        {:ok, r} = Client.uid_search(c, uid: :searchres)
        assert SearchData.nums(r) == [3]
        assert {:ok, %ExImap.CopyData{}} = Client.copy(c, :searchres, "Archive")
      end

      describe "IMAP4rev1-only server" do
        test "classic SEARCH, LITERAL+ append, MOVE fallback", %{server: s} do
          c = login(s, :rev1)
          refute Client.has_cap?(c, "MOVE")
          refute Client.has_cap?(c, "ESEARCH")
          assert Client.has_cap?(c, "LITERAL+")
          mbox = unique("box")
          :ok = Client.create(c, mbox)
          big = msg("big", String.duplicate("y", 10_000))

          for i <- 1..3,
              do: {:ok, _} = Client.append(c, mbox, if(i == 3, do: big, else: msg("m#{i}")))

          {:ok, _} = Client.select(c, mbox)

          assert {:ok, r} = Client.uid_search(c, subject: "m")
          assert SearchData.nums(r) == [1, 2]

          dst = unique("dst")
          :ok = Client.create(c, dst)
          assert {:ok, %ExImap.CopyData{}} = Client.uid_move(c, 1, dst)
          {:ok, msgs} = Client.fetch(c, "1:*", [:uid])
          assert Enum.map(msgs, & &1.uid) == [2, 3]
          assert {:ok, %{messages: 1}} = Client.status(c, dst, [:messages])
          assert {:ok, %ExImap.NamespaceData{}} = Client.namespace(c)
        end
      end

      # -- unilateral data and IDLE -------------------------------------------------

      describe "IDLE and unilateral data" do
        test "IDLE receives EXISTS when another connection appends", %{server: s} do
          a = login(s, :plain, subscriber: self())
          b = login(s)
          mbox = fresh_mailbox(a, 1)
          {:ok, _} = Client.select(b, mbox)

          assert :ok = Client.idle(a)
          assert {:error, :idling} = Client.noop(a)
          {:ok, _} = Client.append(b, mbox, msg("new"))

          assert_receive {:ex_imap, ^a, {:exists, 2}}, 5_000
          assert :ok = Client.idle_done(a)
          assert {:error, :not_idling} = Client.idle_done(a)
          assert Client.mailbox(a).num_messages == 2
          assert {:ok, [%{uid: 2}]} = Client.fetch(a, 2, [:uid])
        end

        test "IDLE is restarted transparently", %{server: s} do
          a = login(s, :plain, subscriber: self(), idle_restart: 150)
          b = login(s)
          mbox = fresh_mailbox(a, 1)

          assert :ok = Client.idle(a)
          Process.sleep(700)
          # several restarts have happened; the session must still deliver updates
          {:ok, _} = Client.append(b, mbox, msg("after restarts"))
          assert_receive {:ex_imap, ^a, {:exists, 2}}, 5_000
          assert :ok = Client.idle_done(a)
          assert :ok = Client.noop(a)
        end

        test "unilateral FETCH and EXPUNGE are delivered on NOOP", %{server: s} do
          a = login(s, :plain, subscriber: self())
          b = login(s)
          mbox = fresh_mailbox(a, 2)
          {:ok, _} = Client.select(b, mbox)

          {:ok, _} = Client.store(b, 1, :add, ["\\Flagged"])
          {:ok, _} = Client.store(b, 2, :add, ["\\Deleted"], silent: true)
          {:ok, _} = Client.expunge(b)

          assert :ok = Client.noop(a)
          assert_receive {:ex_imap, ^a, {:fetch, %Message{seq: 1, flags: flags}}}, 2_000
          assert "\\Flagged" in flags
          assert_receive {:ex_imap, ^a, {:expunge, 2}}, 2_000
          assert Client.mailbox(a).num_messages == 1
        end
      end

      describe "logout and connection loss" do
        test "LOGOUT stops the client", %{server: s} do
          {host, port} = s.plain
          {:ok, c} = Client.start(host: host, port: port, subscriber: self())
          :ok = Client.login(c, "user", "pass")
          ref = Process.monitor(c)
          assert :ok = Client.logout(c)
          assert_receive {:DOWN, ^ref, :process, ^c, :normal}, 2_000
        end

        test "pending callers get {:error, :closed} when the socket dies", %{server: s} do
          {host, port} = s.plain
          {:ok, c} = Client.start(host: host, port: port, subscriber: self())
          :ok = Client.login(c, "user", "pass")
          ref = Process.monitor(c)
          :sys.replace_state(c, fn st -> st.transport.shutdown(st.socket, :read_write) && st end)
          assert_receive {:ex_imap, ^c, {:closed, _}}, 2_000
          assert_receive {:DOWN, ^ref, :process, ^c, :normal}, 2_000
        end
      end

      test "NumSet helpers interoperate with the client", %{server: s} do
        c = login(s)
        fresh_mailbox(c, 4)
        {:ok, msgs} = Client.uid_fetch(c, NumSet.new([1, 3..4]), [:flags])
        assert Enum.map(msgs, & &1.uid) == [1, 3, 4]
      end
    end
  end
end
