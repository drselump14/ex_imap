defmodule ExImap do
  @moduledoc """
  An IMAP4rev1 / IMAP4rev2 client, ported from the client side of
  [go-imap v2](https://github.com/emersion/go-imap) (MIT).

  The main entry point is `ExImap.Client`:

      {:ok, c} = ExImap.Client.start_link(host: "imap.example.com", tls: true)
      :ok = ExImap.Client.login(c, "user", "secret")
      {:ok, _} = ExImap.Client.select(c, "INBOX")
      {:ok, msgs} = ExImap.Client.uid_fetch(c, "1:*", [:flags, :envelope])

  Supporting modules:

    * `ExImap.Parser` - pure incremental response parser
    * `ExImap.Encoder`, `ExImap.Search`, `ExImap.Fetch` - command encoding
    * `ExImap.NumSet` - sequence/UID sets
    * `ExImap.UTF7` - modified UTF-7 mailbox names
    * `ExImap.SASL` - PLAIN, XOAUTH2, OAUTHBEARER and custom mechanisms
  """

  @doc "Shortcut for `ExImap.Client.start_link/1`."
  defdelegate connect(opts), to: ExImap.Client, as: :start_link
end
