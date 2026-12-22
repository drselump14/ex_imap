defmodule ExImap.Notify do
  @moduledoc """
  NOTIFY command option encoding (RFC 5465), ported from go-imap's
  `encodeNotifyOptions`.

  Events may be given as atoms/strings:
  `:flag_change` (`FlagChange`), `:annotation_change` (`AnnotationChange`),
  `:message_new` (`MessageNew`), `:message_expunge` (`MessageExpunge`),
  `:mailbox_name` (`MailboxName`), `:subscription_change`
  (`SubscriptionChange`), `:mailbox_metadata_change`
  (`MailboxMetadataChange`) and `:server_metadata_change`
  (`ServerMetadataChange`).

  Mailbox specs may be `:selected` (`SELECTED`), `:selected_delayed`
  (`SELECTED-DELAYED`), `:personal` (`PERSONAL`), `:inboxes` (`INBOXES`) and
  `:subscribed` (`SUBSCRIBED`).
  """

  alias ExImap.{Encoder, NotifyItem, NotifyOptions}

  @specs %{
    selected: "SELECTED",
    selected_delayed: "SELECTED-DELAYED",
    personal: "PERSONAL",
    inboxes: "INBOXES",
    subscribed: "SUBSCRIBED"
  }

  @spec_values @specs |> Map.values() |> Map.new(&{String.upcase(&1), &1})

  @events %{
    flag_change: "FlagChange",
    annotation_change: "AnnotationChange",
    message_new: "MessageNew",
    message_expunge: "MessageExpunge",
    mailbox_name: "MailboxName",
    subscription_change: "SubscriptionChange",
    mailbox_metadata_change: "MailboxMetadataChange",
    server_metadata_change: "ServerMetadataChange"
  }

  @event_values @events |> Map.values() |> Map.new(&{String.upcase(&1), &1})

  @doc "Encodes NOTIFY options, returning command parts after the `NOTIFY` verb."
  @spec encode(NotifyOptions.t() | map | keyword | nil, boolean) :: [Encoder.part()]
  def encode(options, utf8?) do
    opts = normalize_options(options)

    cond do
      opts.items == [] ->
        ["NOTIFY NONE"]

      true ->
        status = if opts.status, do: [" (STATUS)"], else: []

        items =
          Enum.map(opts.items, fn item ->
            [" ", encode_item(item, utf8?)]
          end)

        ["NOTIFY SET", status, items]
    end
  end

  defp normalize_options(nil), do: %NotifyOptions{}

  defp normalize_options(%NotifyOptions{} = opts) do
    %{opts | items: Enum.map(opts.items || [], &normalize_item/1)}
  end

  defp normalize_options(opts) when is_list(opts) or is_map(opts) do
    %NotifyOptions{
      status: !!option(opts, :status, false),
      items: opts |> option(:items, []) |> List.wrap() |> Enum.map(&normalize_item/1)
    }
  end

  defp normalize_options(other),
    do: raise(ArgumentError, "invalid NOTIFY options #{inspect(other)}")

  defp normalize_item(%NotifyItem{} = item), do: item

  defp normalize_item(item) when is_list(item) or is_map(item) do
    %NotifyItem{
      mailbox_spec: option(item, :mailbox_spec, nil),
      mailboxes: item |> option(:mailboxes, []) |> List.wrap() |> Enum.map(&to_string/1),
      subtree: !!option(item, :subtree, false),
      events: item |> option(:events, []) |> List.wrap()
    }
  end

  defp normalize_item(other),
    do: raise(ArgumentError, "invalid NOTIFY item #{inspect(other)}")

  defp encode_item(%NotifyItem{} = item, utf8?) do
    spec = spec(item.mailbox_spec)
    mailboxes = item.mailboxes || []
    events = Enum.map(item.events || [], &event/1)

    if (spec == nil or spec == "") and mailboxes == [] do
      raise ArgumentError,
            "invalid NOTIFY item: must specify either MailboxSpec or Mailboxes"
    end

    target =
      if spec != nil and spec != "" do
        spec
      else
        subtree = if item.subtree, do: ["SUBTREE "], else: []

        boxes =
          mailboxes
          |> Enum.map(&Encoder.mailbox(&1, utf8?))
          |> Encoder.join()

        [subtree, "(", boxes, ")"]
      end

    evs =
      if events == [] do
        []
      else
        [" (", Enum.join(events, " "), ")"]
      end

    ["(", target, evs, ")"]
  end

  defp spec(nil), do: nil
  defp spec(""), do: nil

  defp spec(spec) when is_atom(spec) do
    case Map.fetch(@specs, spec) do
      {:ok, value} ->
        value

      :error ->
        raise ArgumentError, "invalid NOTIFY mailbox spec #{inspect(spec)}"
    end
  end

  defp spec(spec) when is_binary(spec) do
    up = String.upcase(spec)

    cond do
      Map.has_key?(@spec_values, up) -> Map.fetch!(@spec_values, up)
      Encoder.atom?(spec) -> spec
      true -> raise ArgumentError, "invalid NOTIFY mailbox spec #{inspect(spec)}"
    end
  end

  defp spec(other),
    do: raise(ArgumentError, "invalid NOTIFY mailbox spec #{inspect(other)}")

  defp event(event) when is_atom(event) do
    case Map.fetch(@events, event) do
      {:ok, value} ->
        value

      :error ->
        raise ArgumentError, "invalid NOTIFY event #{inspect(event)}"
    end
  end

  defp event(event) when is_binary(event) do
    case Map.fetch(@event_values, String.upcase(event)) do
      {:ok, value} ->
        value

      :error ->
        if Encoder.atom?(event) do
          event
        else
          raise ArgumentError, "invalid NOTIFY event #{inspect(event)}"
        end
    end
  end

  defp event(other), do: raise(ArgumentError, "invalid NOTIFY event #{inspect(other)}")

  defp option(opts, key, default) when is_list(opts) do
    case Keyword.fetch(opts, key) do
      {:ok, value} -> value
      :error -> default
    end
  end

  defp option(opts, key, default) when is_map(opts), do: Map.get(opts, key, default)
end
