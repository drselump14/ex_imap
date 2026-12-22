defmodule ExImap.MemServer.Session do
  @moduledoc "The `ExImap.Server.Session` implementation of `ExImap.MemServer`."

  @behaviour ExImap.Server.Session

  alias ExImap.{AppendData, CopyData, Error, ListData, NamespaceData, NumSet}
  alias ExImap.MemServer
  alias ExImap.MemServer.{Mailbox, Message, User}

  alias ExImap.Server.{
    AppendOptions,
    FetchOptions,
    FetchWriter,
    ListWriter,
    MoveWriter,
    SearchCriteria,
    SessionTracker
  }

  # `mailbox` and `tracker` are set while a mailbox is selected. `search_res`
  # holds the UIDs saved by SEARCH RETURN (SAVE).
  defstruct [:server, :user, :mailbox, :tracker, read_only: false, search_res: %NumSet{}]

  @type t :: %__MODULE__{}

  @doc false
  def new(server), do: %__MODULE__{server: server}

  @impl true
  def close(%{tracker: nil}), do: :ok
  def close(%{tracker: tracker}), do: SessionTracker.close(tracker)

  @impl true
  def login(session, username, password) do
    with user when user != nil <- MemServer.user(session.server, username),
         :ok <- User.login(user, username, password) do
      {:ok, %{session | user: user}}
    else
      nil -> {:error, ExImap.Server.Session.auth_failed()}
      error -> error
    end
  end

  @impl true
  def select(session, name, options) do
    with {:ok, mailbox} <- User.mailbox(session.user, name) do
      {data, tracker} = Mailbox.open(mailbox)

      session = %{
        session
        | mailbox: mailbox,
          tracker: tracker,
          read_only: options.read_only,
          search_res: %NumSet{}
      }

      {:ok, session, data}
    end
  end

  @impl true
  def unselect(session) do
    :ok = SessionTracker.close(session.tracker)
    {:ok, %{session | mailbox: nil, tracker: nil}}
  end

  @impl true
  def create(session, name, options), do: User.create(session.user, name, options)

  @impl true
  def delete(session, name), do: User.delete(session.user, name)

  @impl true
  def rename(session, name, new_name, _options), do: User.rename(session.user, name, new_name)

  @impl true
  def subscribe(session, name), do: set_subscribed(session, name, true)

  @impl true
  def unsubscribe(session, name), do: set_subscribed(session, name, false)

  defp set_subscribed(session, name, value) do
    with {:ok, mailbox} <- User.mailbox(session.user, name),
         do: Mailbox.set_subscribed(mailbox, value)
  end

  @impl true
  def list(_session, _conn, writer, _reference, [], _options) do
    data = %ListData{mailbox: "", delim: Mailbox.delim(), attrs: ["\\Noselect"]}
    ListWriter.write_list(writer, data)
  end

  def list(session, _conn, writer, reference, patterns, options) do
    for {name, mailbox} <- User.mailboxes(session.user),
        Enum.any?(patterns, &ExImap.Server.match_list?(name, Mailbox.delim(), reference, &1)),
        data = Mailbox.list_data(mailbox, options),
        do: ListWriter.write_list(writer, data)

    :ok
  end

  @impl true
  def status(session, name, options) do
    with {:ok, mailbox} <- User.mailbox(session.user, name),
         do: {:ok, session, Mailbox.status_data(mailbox, options)}
  end

  @impl true
  def append(session, _conn, name, data, options) do
    with {:ok, mailbox} <- destination(session, name) do
      {uid_validity, [uid]} = Mailbox.append(mailbox, [{data, options}])
      {:ok, session, %AppendData{uid_validity: uid_validity, uid: uid}}
    end
  end

  @impl true
  def namespace(session),
    do:
      {:ok, session,
       %NamespaceData{personal: [%{prefix: "", delim: Mailbox.delim()}], other: nil, shared: nil}}

  @impl true
  def poll(%{tracker: nil}, _writer, _allow_expunge), do: :ok

  def poll(session, writer, allow_expunge),
    do: SessionTracker.poll(session.tracker, writer, allow_expunge)

  @impl true
  def idle(%{tracker: nil}, _writer, _stop), do: :ok
  def idle(session, writer, stop), do: SessionTracker.idle(session.tracker, writer, stop)

  @impl true
  def expunge(session, _writer, uids) do
    # The EXPUNGE responses come from the tracker, like those of other sessions.
    Mailbox.expunge(session.mailbox, if(uids, do: resolve(session, uids)))
  end

  @impl true
  def search(session, kind, criteria, options) do
    criteria = resolve_criteria(session, criteria)
    {data, uids} = Mailbox.search(session.mailbox, session.tracker, kind, criteria)
    session = if options.return_save, do: %{session | search_res: uids}, else: session
    {:ok, session, data}
  end

  @impl true
  def fetch(session, writer, num_set, options) do
    mark_seen = not session.read_only and Enum.any?(options.body_section, &(not &1.peek))

    session.mailbox
    |> Mailbox.take(session.tracker, set(session, num_set), mark_seen: mark_seen)
    |> write_messages(writer, options)
  end

  @impl true
  def store(session, writer, num_set, flags, _options) do
    messages = Mailbox.store(session.mailbox, session.tracker, set(session, num_set), flags)

    if flags.silent,
      do: :ok,
      else: write_messages(messages, writer, %FetchOptions{flags: true})
  end

  @impl true
  def copy(session, num_set, name) do
    with {:ok, dest} <- other_mailbox(session, name),
         do: {:ok, session, copy_messages(session, num_set, dest)}
  end

  @impl true
  def move(session, writer, num_set, name) do
    with {:ok, dest} <- other_mailbox(session, name) do
      data = copy_messages(session, num_set, dest)
      MoveWriter.write_copy_data(writer, data)
      Mailbox.remove(session.mailbox, data.source_uids)
    end
  end

  # The source mailbox process never calls the destination, so that two
  # sessions copying in opposite directions cannot deadlock.
  defp copy_messages(session, num_set, dest) do
    messages = Mailbox.take(session.mailbox, session.tracker, set(session, num_set))

    {uid_validity, uids} =
      Mailbox.append(
        dest,
        for {_seq, msg} <- messages do
          {msg.data, %AppendOptions{flags: Message.flag_list(msg), time: msg.time}}
        end
      )

    source_uids = for {_seq, msg} <- messages, do: msg.uid
    %CopyData{uid_validity: uid_validity, source_uids: source_uids, dest_uids: uids}
  end

  defp write_messages(messages, writer, options) do
    for {seq, msg} <- messages,
        do: Message.fetch(msg, FetchWriter.create_message(writer, seq), options)

    :ok
  end

  defp destination(session, name) do
    with {:error, _} <- User.mailbox(session.user, name),
         do: {:error, %Error{type: :no, code: :trycreate, text: "No such mailbox"}}
  end

  defp other_mailbox(session, name) do
    case destination(session, name) do
      {:ok, mailbox} when mailbox == session.mailbox ->
        {:error, %Error{type: :no, text: "Source and destination mailboxes are identical"}}

      result ->
        result
    end
  end

  # `$` stands for UIDs, even in a command that takes sequence numbers.
  defp set(session, %{set: :searchres}), do: {:uid, session.search_res}
  defp set(_session, %{kind: kind, set: set}), do: {kind, set}

  defp resolve(session, :searchres), do: session.search_res
  defp resolve(_session, set), do: set

  defp resolve_criteria(session, %SearchCriteria{} = c) do
    %{
      c
      | uid: Enum.map(c.uid, &resolve(session, &1)),
        not: Enum.map(c.not, &resolve_criteria(session, &1)),
        or: Enum.map(c.or, fn pair -> Enum.map(pair, &resolve_criteria(session, &1)) end)
    }
  end
end
