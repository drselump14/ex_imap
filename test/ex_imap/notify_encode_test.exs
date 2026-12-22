defmodule ExImap.NotifyEncodeTest do
  use ExUnit.Case, async: true

  alias ExImap.{Notify, NotifyItem, NotifyOptions}

  defp encode(options, utf8? \\ false),
    do: options |> Notify.encode(utf8?) |> IO.iodata_to_binary()

  test "NONE for nil or empty items" do
    assert encode(nil) == "NOTIFY NONE"
    assert encode(%NotifyOptions{}) == "NOTIFY NONE"
    assert encode(%NotifyOptions{items: []}) == "NOTIFY NONE"
  end

  test "selected and selected-delayed specs" do
    assert encode(%NotifyOptions{
             items: [
               %NotifyItem{
                 mailbox_spec: "SELECTED",
                 events: ["MessageNew", "MessageExpunge"]
               }
             ]
           }) == "NOTIFY SET (SELECTED (MessageNew MessageExpunge))"

    assert encode(%NotifyOptions{
             items: [
               %NotifyItem{
                 mailbox_spec: :selected_delayed,
                 events: [:message_new, :message_expunge]
               }
             ]
           }) == "NOTIFY SET (SELECTED-DELAYED (MessageNew MessageExpunge))"
  end

  test "personal, inboxes and subscribed specs" do
    assert encode(%NotifyOptions{
             items: [
               %NotifyItem{
                 mailbox_spec: :personal,
                 events: [:mailbox_name, :subscription_change]
               }
             ]
           }) == "NOTIFY SET (PERSONAL (MailboxName SubscriptionChange))"

    assert encode(%NotifyOptions{
             items: [
               %NotifyItem{mailbox_spec: :inboxes, events: [:message_new]}
             ]
           }) == "NOTIFY SET (INBOXES (MessageNew))"

    assert encode(%NotifyOptions{
             items: [
               %NotifyItem{
                 mailbox_spec: :subscribed,
                 events: [:message_new, :mailbox_name]
               }
             ]
           }) == "NOTIFY SET (SUBSCRIBED (MessageNew MailboxName))"
  end

  test "subtree and mailbox lists" do
    assert encode(%NotifyOptions{
             items: [
               %NotifyItem{
                 subtree: true,
                 mailboxes: ["INBOX", "Lists"],
                 events: [:message_new]
               }
             ]
           }) == ~S|NOTIFY SET (SUBTREE (INBOX "Lists") (MessageNew))|

    assert encode(%NotifyOptions{
             items: [
               %NotifyItem{
                 mailboxes: ["INBOX", "Sent"],
                 events: [:message_new, :message_expunge, :flag_change]
               }
             ]
           }) == ~S|NOTIFY SET ((INBOX "Sent") (MessageNew MessageExpunge FlagChange))|
  end

  test "STATUS indicator and multiple items" do
    assert encode(%NotifyOptions{
             status: true,
             items: [
               %NotifyItem{
                 mailbox_spec: :selected,
                 events: [:message_new, :message_expunge]
               },
               %NotifyItem{
                 mailbox_spec: :personal,
                 events: [:mailbox_name, :subscription_change]
               },
               %NotifyItem{mailbox_spec: :inboxes, events: [:message_new]}
             ]
           }) ==
             "NOTIFY SET (STATUS) (SELECTED (MessageNew MessageExpunge)) " <>
               "(PERSONAL (MailboxName SubscriptionChange)) (INBOXES (MessageNew))"
  end

  test "all events and no events" do
    all_events = [
      :message_new,
      :message_expunge,
      :flag_change,
      :annotation_change,
      :mailbox_name,
      :subscription_change,
      :mailbox_metadata_change,
      :server_metadata_change
    ]

    assert encode(%NotifyOptions{
             items: [%NotifyItem{mailbox_spec: :selected, events: all_events}]
           }) ==
             "NOTIFY SET (SELECTED (MessageNew MessageExpunge FlagChange AnnotationChange " <>
               "MailboxName SubscriptionChange MailboxMetadataChange ServerMetadataChange))"

    assert encode(%NotifyOptions{
             items: [%NotifyItem{mailbox_spec: :selected, events: []}]
           }) == "NOTIFY SET (SELECTED)"
  end

  test "complex mixed options and UTF-7 mailboxes" do
    assert encode(%NotifyOptions{
             status: true,
             items: [
               %NotifyItem{
                 mailbox_spec: :selected,
                 events: [:message_new, :message_expunge]
               },
               %NotifyItem{
                 subtree: true,
                 mailboxes: ["INBOX"],
                 events: [:message_new]
               },
               %NotifyItem{
                 mailboxes: ["Drafts", "Sent"],
                 events: [:flag_change]
               }
             ]
           }) ==
             ~S|NOTIFY SET (STATUS) (SELECTED (MessageNew MessageExpunge)) (SUBTREE (INBOX) (MessageNew)) (("Drafts" "Sent") (FlagChange))|

    assert encode(%NotifyOptions{
             items: [
               %NotifyItem{
                 mailboxes: ["INBOX", "Foo Bar", "Test&Mailbox"],
                 events: [:message_new]
               }
             ]
           }) == ~S|NOTIFY SET ((INBOX "Foo Bar" "Test&-Mailbox") (MessageNew))|

    assert encode(
             %NotifyOptions{
               items: [
                 %NotifyItem{
                   mailboxes: ["INBOX", "日本語"],
                   events: [:message_new]
                 }
               ]
             },
             true
           ) == ~S|NOTIFY SET ((INBOX "日本語") (MessageNew))|
  end

  test "accepts keyword and map options" do
    assert encode(items: [%{mailbox_spec: :selected, events: [:message_new]}]) ==
             "NOTIFY SET (SELECTED (MessageNew))"

    assert encode(%{
             status: true,
             items: [%{mailboxes: ["INBOX"], events: ["MessageNew"]}]
           }) == "NOTIFY SET (STATUS) ((INBOX) (MessageNew))"
  end

  test "invalid items, specs and events raise ArgumentError" do
    assert_raise ArgumentError,
                 "invalid NOTIFY item: must specify either MailboxSpec or Mailboxes",
                 fn ->
                   encode(items: [%{events: [:message_new]}])
                 end

    assert_raise ArgumentError, fn -> encode(items: [%{mailbox_spec: :bogus}]) end

    assert_raise ArgumentError, fn ->
      encode(items: [%{mailboxes: ["INBOX"], events: [:bogus]}])
    end

    assert_raise ArgumentError, fn -> encode(:bogus) end
  end
end
