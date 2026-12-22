defmodule ExImap.ExtensionsParserTest do
  use ExUnit.Case, async: true

  alias ExImap.{
    GetACLData,
    MyRightsData,
    Parser,
    QuotaData,
    QuotaResourceData,
    ThreadData
  }

  defp parse!(line) do
    {:ok, frame, ""} = Parser.frame(line)
    {:ok, resp} = Parser.parse(frame)
    resp
  end

  describe "ACL responses" do
    test "ACL" do
      assert parse!(~S|* ACL "INBOX" "alice" "lrswip" "anyone" "lr"| <> "\r\n") ==
               {:untagged,
                {:acl,
                 %GetACLData{
                   mailbox: "INBOX",
                   rights: %{"alice" => "lrswip", "anyone" => "lr"}
                 }}}

      assert parse!("* ACL INBOX alice lrs bob lr\r\n") ==
               {:untagged,
                {:acl, %GetACLData{mailbox: "INBOX", rights: %{"alice" => "lrs", "bob" => "lr"}}}}
    end

    test "ACL with UTF-7 mailbox and malformed pair count" do
      assert {:untagged, {:acl, %GetACLData{mailbox: "日本語", rights: %{"alice" => "lr"}}}} =
               parse!("* ACL \"&ZeVnLIqe-\" alice lr\r\n")

      assert {:error, {:bad_acl, _}} = Parser.parse("* ACL INBOX alice lr bob\r\n")
    end

    test "MYRIGHTS" do
      assert parse!(~S|* MYRIGHTS INBOX "lrswipcda"| <> "\r\n") ==
               {:untagged, {:myrights, %MyRightsData{mailbox: "INBOX", rights: "lrswipcda"}}}

      assert {:error, {:bad_myrights, _}} = Parser.parse("* MYRIGHTS INBOX\r\n")
    end
  end

  describe "QUOTA responses" do
    test "QUOTA" do
      assert parse!(~S|* QUOTA "root" (STORAGE 10 512 MESSAGE 2 100)| <> "\r\n") ==
               {:untagged,
                {:quota,
                 %QuotaData{
                   root: "root",
                   resources: %{
                     "STORAGE" => %QuotaResourceData{usage: 10, limit: 512},
                     "MESSAGE" => %QuotaResourceData{usage: 2, limit: 100}
                   }
                 }}}
    end

    test "QUOTAROOT with roots and empty root list" do
      assert parse!(~S|* QUOTAROOT "INBOX" "" "other"| <> "\r\n") ==
               {:untagged, {:quotaroot, "INBOX", ["", "other"]}}

      assert parse!("* QUOTAROOT INBOX\r\n") == {:untagged, {:quotaroot, "INBOX", []}}
    end

    test "malformed QUOTA" do
      assert {:error, {:bad_quota, _}} = Parser.parse("* QUOTA root\r\n")
      assert {:error, {:bad_quota_resource, _}} = Parser.parse("* QUOTA root (STORAGE 10)\r\n")
    end
  end

  describe "METADATA responses" do
    test "entry/value list including NIL, quoted and literal values" do
      assert parse!(~S|* METADATA "INBOX" ("/shared/comment" "hello" "/private/x" NIL)| <> "\r\n") ==
               {:untagged,
                {:metadata, "INBOX", %{"/shared/comment" => "hello", "/private/x" => nil}, []}}

      assert parse!("* METADATA INBOX (\"/shared/comment\" {5}\r\nhello)\r\n") ==
               {:untagged, {:metadata, "INBOX", %{"/shared/comment" => "hello"}, []}}
    end

    test "entry list form and empty value list" do
      assert parse!(~S|* METADATA INBOX "/shared/comment" "/private/x"| <> "\r\n") ==
               {:untagged, {:metadata, "INBOX", %{}, ["/shared/comment", "/private/x"]}}

      assert parse!("* METADATA INBOX ()\r\n") ==
               {:untagged, {:metadata, "INBOX", %{}, []}}
    end

    test "malformed metadata" do
      assert {:error, {:bad_metadata, _}} = Parser.parse("* METADATA INBOX\r\n")
      assert {:error, {:bad_metadata_entry, _}} = Parser.parse("* METADATA INBOX (foo)\r\n")
    end
  end

  describe "THREAD and SORT responses" do
    test "nested THREAD lists" do
      assert parse!("* THREAD (1 2 (3 4 (5 6)) (7 8)) (9)\r\n") ==
               {:untagged,
                {:thread,
                 [
                   %ThreadData{
                     chain: [1, 2],
                     sub_threads: [
                       %ThreadData{
                         chain: [3, 4],
                         sub_threads: [%ThreadData{chain: [5, 6], sub_threads: []}]
                       },
                       %ThreadData{chain: [7, 8], sub_threads: []}
                     ]
                   },
                   %ThreadData{chain: [9], sub_threads: []}
                 ]}}
    end

    test "SORT and NOTIFICATIONOVERFLOW status code" do
      assert parse!("* SORT 3 1 2\r\n") == {:untagged, {:sort, [3, 1, 2]}}

      assert parse!("* OK [NOTIFICATIONOVERFLOW] overflow\r\n") ==
               {:untagged, {:status, :ok, :notificationoverflow, "overflow"}}
    end
  end
end
