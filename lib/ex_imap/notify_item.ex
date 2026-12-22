defmodule ExImap.NotifyItem do
  @moduledoc """
  A NOTIFY item: either a special `mailbox_spec` (e.g. `:selected`,
  `:selected_delayed`, `:personal`, `:inboxes`, `:subscribed`) or a list of
  `mailboxes` (optionally with `subtree: true`), plus the `events` to monitor.
  """
  defstruct [:mailbox_spec, mailboxes: [], subtree: false, events: []]

  @type t :: %__MODULE__{
          mailbox_spec: atom | String.t() | nil,
          mailboxes: [String.t()],
          subtree: boolean,
          events: [atom | String.t()]
        }
end
