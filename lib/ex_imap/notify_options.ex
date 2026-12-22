defmodule ExImap.NotifyOptions do
  @moduledoc """
  Options for NOTIFY (RFC 5465). `status: true` requests `(STATUS)` in the
  command; `items` is a list of `ExImap.NotifyItem` (or maps/keyword lists).
  An empty item list (or `nil` options) disables notifications with
  `NOTIFY NONE`.
  """
  defstruct status: false, items: []

  @type t :: %__MODULE__{status: boolean, items: [ExImap.NotifyItem.t() | map | keyword]}
end
