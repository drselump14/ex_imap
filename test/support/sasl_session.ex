defmodule ExImap.SASLSession do
  @moduledoc false
  # MemServer's session with the optional callbacks it lacks: a two-step SASL
  # mechanism, UNAUTHENTICATE and an APPEND limit. Use it as
  # {ExImap.SASLSession, %ExImap.MemServer.Session{}}.

  @behaviour ExImap.Server.Session

  alias ExImap.MemServer.Session

  @impl true
  defdelegate close(session), to: Session
  @impl true
  defdelegate login(session, username, password), to: Session
  @impl true
  defdelegate select(session, mailbox, options), to: Session
  @impl true
  defdelegate create(session, mailbox, options), to: Session
  @impl true
  defdelegate delete(session, mailbox), to: Session
  @impl true
  defdelegate rename(session, mailbox, new_name, options), to: Session
  @impl true
  defdelegate subscribe(session, mailbox), to: Session
  @impl true
  defdelegate unsubscribe(session, mailbox), to: Session
  @impl true
  defdelegate list(session, conn, writer, reference, patterns, options), to: Session
  @impl true
  defdelegate status(session, mailbox, options), to: Session
  @impl true
  defdelegate append(session, conn, mailbox, data, options), to: Session
  @impl true
  defdelegate poll(session, writer, allow_expunge), to: Session
  @impl true
  defdelegate idle(session, writer, stop), to: Session
  @impl true
  defdelegate unselect(session), to: Session
  @impl true
  defdelegate expunge(session, writer, uids), to: Session
  @impl true
  defdelegate search(session, kind, criteria, options), to: Session
  @impl true
  defdelegate fetch(session, writer, num_set, options), to: Session
  @impl true
  defdelegate store(session, writer, num_set, flags, options), to: Session
  @impl true
  defdelegate copy(session, num_set, dest), to: Session

  @impl true
  def append_limit, do: 6000

  @impl true
  def authenticate_mechanisms, do: ["X-ASK"]

  # Asks for the user name, then for the password.
  @impl true
  def authenticate(session, "X-ASK") do
    ask_password = fn username ->
      {:continue, "password for #{username}", &login(session, username, &1)}
    end

    step = fn
      nil -> {:continue, "user", ask_password}
      username -> ask_password.(username)
    end

    {:ok, session, step}
  end

  def authenticate(_session, _mechanism),
    do: {:error, %ExImap.Error{type: :no, text: "SASL mechanism not supported"}}

  @impl true
  def unauthenticate(session) do
    close(session)
    {:ok, Session.new(session.server)}
  end
end
