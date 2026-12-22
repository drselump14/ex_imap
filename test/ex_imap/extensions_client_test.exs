defmodule ExImap.ExtensionsClientTest do
  use ExUnit.Case, async: true

  alias ExImap.{
    Client,
    FakeServer,
    GetACLData,
    GetMetadataData,
    MyRightsData,
    NotifyItem,
    NotifyOptions,
    QuotaData,
    QuotaResourceData,
    SortCriterion,
    ThreadData
  }

  defp start(script, opts \\ []) do
    {port, _} = fs = FakeServer.start(script)
    {:ok, c} = Client.start_link([host: "127.0.0.1", port: port] ++ opts)
    {c, fs}
  end

  @greet "* PREAUTH [CAPABILITY IMAP4rev1 ACL QUOTA METADATA SORT THREAD NOTIFY UNAUTHENTICATE] hi\r\n"

  describe "ACL" do
    test "GETACL, SETACL variations and MYRIGHTS" do
      {c, fs} =
        start([
          {:send, @greet},
          {:expect, ~S|T1 GETACL "MyFolder"| <> "\r\n"},
          {:send, ~S|* ACL "MyFolder" "alice" "lrswip" "bob" "lr"| <> "\r\n" <> "T1 OK\r\n"},
          {:expect, ~S|T2 SETACL "MyFolder" "alice" "+wi"| <> "\r\n"},
          {:send, "T2 OK\r\n"},
          {:expect, ~S|T3 SETACL "MyFolder" "bob" "-rw"| <> "\r\n"},
          {:send, "T3 OK\r\n"},
          {:expect, ~S|T4 SETACL "MyFolder" "anyone" "lr"| <> "\r\n"},
          {:send, "T4 OK\r\n"},
          {:expect, "T5 MYRIGHTS INBOX\r\n"},
          {:send, ~S|* MYRIGHTS INBOX "lrswipcda"| <> "\r\nT5 OK\r\n"}
        ])

      assert {:ok,
              %GetACLData{
                mailbox: "MyFolder",
                rights: %{"alice" => "lrswip", "bob" => "lr"}
              }} = Client.get_acl(c, "MyFolder")

      assert :ok = Client.set_acl(c, "MyFolder", "alice", :add, "wi")
      assert :ok = Client.set_acl(c, "MyFolder", "bob", :remove, "rw")
      assert :ok = Client.set_acl(c, "MyFolder", "anyone", :replace, "lr")

      assert {:ok, %MyRightsData{mailbox: "INBOX", rights: "lrswipcda"}} =
               Client.my_rights(c, "INBOX")

      assert :ok = FakeServer.await(fs)

      assert {:error, {:invalid_argument, _}} =
               Client.set_acl(c, "INBOX", "alice", :bogus, "lr")
    end
  end

  describe "QUOTA" do
    test "GETQUOTA, GETQUOTAROOT (normal and out-of-order), SETQUOTA" do
      {c, fs} =
        start([
          {:send, @greet},
          {:expect, ~S|T1 GETQUOTA "root"| <> "\r\n"},
          {:send,
           ~S|* QUOTA "root" (STORAGE 10 512 MESSAGE 2 100)| <>
             "\r\nT1 OK\r\n"},
          {:expect, "T2 GETQUOTAROOT INBOX\r\n"},
          {:send,
           ~S|* QUOTAROOT INBOX "root" "other"| <>
             "\r\n" <>
             ~S|* QUOTA "root" (STORAGE 10 512)| <>
             "\r\n" <> ~S|* QUOTA "other" (MESSAGE 1 20)| <> "\r\nT2 OK\r\n"},
          {:expect, ~S|T3 GETQUOTAROOT "Other"| <> "\r\n"},
          {:send,
           ~S|* QUOTA "late" (STORAGE 1 2)| <>
             "\r\n" <> ~S|* QUOTAROOT "Other" "late"| <> "\r\nT3 OK\r\n"},
          {:expect, ~S|T4 SETQUOTA "root" (MESSAGE 50 STORAGE 1024)| <> "\r\n"},
          {:send, "T4 OK\r\n"}
        ])

      assert {:ok,
              %QuotaData{
                root: "root",
                resources: %{
                  "STORAGE" => %QuotaResourceData{usage: 10, limit: 512},
                  "MESSAGE" => %QuotaResourceData{usage: 2, limit: 100}
                }
              }} = Client.get_quota(c, "root")

      assert {:ok,
              [
                %QuotaData{
                  root: "root",
                  resources: %{"STORAGE" => %QuotaResourceData{usage: 10, limit: 512}}
                },
                %QuotaData{
                  root: "other",
                  resources: %{"MESSAGE" => %QuotaResourceData{usage: 1, limit: 20}}
                }
              ]} = Client.get_quota_root(c, "inbox")

      assert {:ok,
              [
                %QuotaData{
                  root: "late",
                  resources: %{"STORAGE" => %QuotaResourceData{usage: 1, limit: 2}}
                }
              ]} = Client.get_quota_root(c, "Other")

      assert :ok = Client.set_quota(c, "root", %{"STORAGE" => 1024, message: 50})
      assert :ok = FakeServer.await(fs)
    end
  end

  describe "METADATA" do
    test "GETMETADATA options, multiple responses, literals and SETMETADATA" do
      {c, fs} =
        start([
          {:send, @greet},
          {:expect,
           ~S|T1 GETMETADATA INBOX (MAXSIZE 1024 DEPTH 1) ("/shared/comment")| <> "\r\n"},
          {:send,
           ~S|* METADATA INBOX ("/shared/comment" "hello")| <>
             "\r\n" <> ~S|* METADATA INBOX ("/private/x" NIL)| <> "\r\nT1 OK\r\n"},
          {:expect, ~S|T2 GETMETADATA INBOX ("/a")| <> "\r\n"},
          {:send, ~S|* METADATA INBOX ("/a" {3}| <> "\r\nhey)\r\nT2 OK\r\n"},
          {:expect, ~S|T3 GETMETADATA INBOX (MAXSIZE 0 DEPTH infinity) ("/a" "/b")| <> "\r\n"},
          {:send, ~S|* METADATA INBOX ("/a" NIL "/b" "x")| <> "\r\nT3 OK\r\n"},
          {:expect, ~S|T4 SETMETADATA INBOX ("/a" "hello" "/b" NIL)| <> "\r\n"},
          {:send, "T4 OK\r\n"}
        ])

      assert {:ok,
              %GetMetadataData{
                mailbox: "INBOX",
                entries: %{"/shared/comment" => "hello", "/private/x" => nil}
              }} =
               Client.get_metadata(c, "INBOX", ["/shared/comment"], max_size: 1024, depth: :one)

      assert {:ok, %GetMetadataData{mailbox: "INBOX", entries: %{"/a" => "hey"}}} =
               Client.get_metadata(c, "INBOX", ["/a"])

      assert {:ok,
              %GetMetadataData{
                mailbox: "INBOX",
                entries: %{"/a" => nil, "/b" => "x"}
              }} =
               Client.get_metadata(c, "INBOX", ["/a", "/b"], max_size: 0, depth: :infinity)

      assert :ok = Client.set_metadata(c, "INBOX", %{"/a" => "hello", "/b" => nil})
      assert :ok = FakeServer.await(fs)

      assert {:error, {:invalid_argument, _}} =
               Client.get_metadata(c, "INBOX", ["/a"], depth: :bogus)
    end

    test "unsolicited metadata entry list and NOTIFICATIONOVERFLOW go to subscriber" do
      {c, fs} =
        start(
          [
            {:send, @greet},
            {:expect, "T1 NOOP\r\n"},
            {:send,
             ~S|* METADATA INBOX "/shared/comment" "/private/x"| <>
               "\r\n" <>
               "* OK [NOTIFICATIONOVERFLOW] too many events\r\n" <> "T1 OK\r\n"}
          ],
          subscriber: self()
        )

      assert :ok = Client.noop(c)
      assert_receive {:ex_imap, ^c, {:metadata, "INBOX", ["/shared/comment", "/private/x"]}}
      assert_receive {:ex_imap, ^c, {:notificationoverflow}}
      assert :ok = FakeServer.await(fs)
    end
  end

  describe "SORT and THREAD" do
    test "SORT/UID SORT and accumulating SORT responses" do
      {c, fs} =
        start([
          {:send, @greet},
          {:expect, ~S|T1 SORT (DATE REVERSE SUBJECT) UTF-8 FROM "alice"| <> "\r\n"},
          {:send, "* SORT 3 1\r\n* SORT 2\r\nT1 OK\r\n"},
          {:expect, "T2 UID SORT (ARRIVAL) UTF-8 ALL\r\n"},
          {:send, "* SORT 42\r\nT2 OK\r\n"},
          {:expect, ~S|T3 SORT (REVERSE FROM) UTF-8 FROM "bob"| <> "\r\n"},
          {:send, "* SORT 7\r\nT3 OK\r\n"}
        ])

      assert {:ok, [3, 1, 2]} =
               Client.sort(c, [:date, {:subject, true}], search: [from: "alice"])

      assert {:ok, [42]} = Client.uid_sort(c, [:arrival], search: [all: true])

      assert {:ok, [7]} =
               Client.sort(c, [%SortCriterion{key: :from, reverse: true}], from: "bob")

      assert :ok = FakeServer.await(fs)
    end

    test "THREAD/UID THREAD nested responses" do
      {c, fs} =
        start([
          {:send, @greet},
          {:expect, ~S|T1 THREAD REFERENCES UTF-8 SUBJECT "hi"| <> "\r\n"},
          {:send, "* THREAD (1 2 (3 4)) (5)\r\nT1 OK\r\n"},
          {:expect, "T2 UID THREAD ORDEREDSUBJECT UTF-8 ALL\r\n"},
          {:send, "* THREAD (10)\r\nT2 OK\r\n"}
        ])

      assert {:ok, [t1, t2]} = Client.thread(c, :references, search: [subject: "hi"])

      assert t1 == %ThreadData{
               chain: [1, 2],
               sub_threads: [%ThreadData{chain: [3, 4], sub_threads: []}]
             }

      assert t2 == %ThreadData{chain: [5], sub_threads: []}

      assert {:ok, [%ThreadData{chain: [10], sub_threads: []}]} =
               Client.uid_thread(c, "ORDEREDSUBJECT")

      assert :ok = FakeServer.await(fs)
    end
  end

  describe "NOTIFY" do
    test "NONE, SET with STATUS/spec/item lists and invalid item" do
      {c, fs} =
        start([
          {:send, @greet},
          {:expect, "T1 NOTIFY NONE\r\n"},
          {:send, "T1 OK\r\n"},
          {:expect, "T2 NOTIFY SET (STATUS) (SELECTED (MessageNew MessageExpunge))\r\n"},
          {:send, "T2 OK\r\n"},
          {:expect, "T3 NOTIFY SET (SUBTREE (INBOX \"Lists\") (MessageNew))\r\n"},
          {:send, "T3 OK\r\n"}
        ])

      assert :ok = Client.notify(c, nil)

      assert :ok =
               Client.notify(c, %NotifyOptions{
                 status: true,
                 items: [
                   %NotifyItem{
                     mailbox_spec: :selected,
                     events: [:message_new, :message_expunge]
                   }
                 ]
               })

      assert :ok =
               Client.notify(c,
                 items: [%{subtree: true, mailboxes: ["INBOX", "Lists"], events: [:message_new]}]
               )

      assert :ok = FakeServer.await(fs)

      assert {:error,
              {:invalid_argument,
               "invalid NOTIFY item: must specify either MailboxSpec or Mailboxes"}} =
               Client.notify(c, items: [%{events: [:message_new]}])
    end
  end

  describe "CLOSE and UNAUTHENTICATE" do
    test "unselect_and_expunge sends CLOSE and returns to authenticated" do
      {c, fs} =
        start([
          {:send, @greet},
          {:expect, "T1 SELECT INBOX\r\n"},
          {:send, "* 2 EXISTS\r\nT1 OK [READ-WRITE]\r\n"},
          {:expect, "T2 CLOSE\r\n"},
          {:send, "T2 OK CLOSE completed\r\n"}
        ])

      assert {:ok, _} = Client.select(c, "INBOX")
      assert Client.state(c) == :selected
      assert :ok = Client.unselect_and_expunge(c)
      assert Client.state(c) == :authenticated
      assert Client.mailbox(c) == nil
      assert :ok = FakeServer.await(fs)
    end

    test "unauthenticate clears mailbox/enabled and refreshes capabilities" do
      {c, fs} =
        start([
          {:send, @greet},
          {:expect, "T1 ENABLE UTF8=ACCEPT\r\n"},
          {:send, "* ENABLED UTF8=ACCEPT\r\nT1 OK\r\n"},
          {:expect, "T2 SELECT INBOX\r\n"},
          {:send, "* 1 EXISTS\r\nT2 OK [READ-WRITE]\r\n"},
          {:expect, "T3 UNAUTHENTICATE\r\n"},
          {:send, "T3 OK\r\n"},
          {:expect, "T4 CAPABILITY\r\n"},
          {:send, "* CAPABILITY IMAP4rev1 IDLE LITERAL+\r\nT4 OK\r\n"},
          {:expect, "T5 NOOP\r\n"},
          {:send, "T5 OK\r\n"}
        ])

      assert {:ok, ["UTF8=ACCEPT"]} = Client.enable(c, "UTF8=ACCEPT")
      assert {:ok, _} = Client.select(c, "INBOX")
      assert Client.state(c) == :selected

      assert :ok = Client.unauthenticate(c)
      assert :ok = Client.noop(c)
      assert Client.state(c) == :not_authenticated
      assert Client.mailbox(c) == nil
      assert Client.has_cap?(c, "IDLE")
      refute Client.has_cap?(c, "NOTIFY")
      assert Client.capabilities(c) |> Enum.sort() == ["IDLE", "IMAP4REV1", "LITERAL+"]
      assert :ok = FakeServer.await(fs)
    end

    test "unauthenticate uses a CAPABILITY response code without a refresh" do
      {c, fs} =
        start([
          {:send, @greet},
          {:expect, "T1 UNAUTHENTICATE\r\n"},
          {:send, "T1 OK [CAPABILITY IMAP4rev1 AUTH=PLAIN] done\r\n"}
        ])

      assert :ok = Client.unauthenticate(c)
      assert Client.state(c) == :not_authenticated
      assert Client.has_cap?(c, "AUTH=PLAIN")
      assert :ok = FakeServer.await(fs)
    end
  end

  describe "lifecycle helpers" do
    test "wait_greeting and await_closed" do
      {c, fs} =
        start([
          {:send, @greet},
          {:expect, "T1 NOOP\r\n"},
          {:send, "T1 OK\r\n"},
          {:sleep, 100},
          :close
        ])

      assert :ok = Client.wait_greeting(c)
      assert :ok = Client.noop(c)

      task = Task.async(fn -> Client.await_closed(c) end)
      assert :ok = Task.await(task)
      assert :ok = Client.await_closed(c)
      assert :ok = FakeServer.await(fs)
    end

    test "await_closed timeout while connection stays open" do
      {c, fs} = start([{:send, @greet}])
      assert :ok = FakeServer.await(fs)
      assert {:error, :timeout} = Client.await_closed(c, timeout: 10)
    end
  end
end
