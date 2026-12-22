defmodule ExImap.MemServer.Mailbox do
  @moduledoc """
  An in-memory mailbox. It can be shared between connections and users.

  The process serialises changes, so that the messages and the updates queued
  in the `ExImap.Server.MailboxTracker` stay in step. Functions that depend on
  a client's view of the mailbox take its `ExImap.Server.SessionTracker`.
  """

  use GenServer

  alias ExImap.{ListData, NumSet, SearchData, SelectData, StatusData}
  alias ExImap.MemServer.Message
  alias ExImap.Server.{AppendOptions, MailboxTracker, SearchCriteria, SessionTracker}

  @type t :: pid()

  @delim "/"

  def start_link(name, uid_validity, special_use \\ []),
    do: GenServer.start_link(__MODULE__, {name, uid_validity, special_use})

  @doc "Hierarchy delimiter of all mailboxes."
  def delim, do: @delim

  def list_data(mailbox, options), do: GenServer.call(mailbox, {:list_data, options})
  def status_data(mailbox, options), do: GenServer.call(mailbox, {:status_data, options})
  def rename(mailbox, name), do: GenServer.call(mailbox, {:rename, name})
  def set_subscribed(mailbox, value), do: GenServer.call(mailbox, {:set_subscribed, value})

  @doc "Opens a view: returns the SELECT data and a new session tracker."
  def open(mailbox), do: GenServer.call(mailbox, :open)

  @doc "Appends `{data, options}` messages and returns `{uid_validity, uids}`."
  def append(mailbox, messages), do: GenServer.call(mailbox, {:append, messages}, :infinity)

  @doc """
  Returns the messages of a set as `{client_seq, message}` pairs. With
  `mark_seen: true` they get the `\\Seen` flag first.
  """
  def take(mailbox, tracker, set, opts \\ []),
    do: GenServer.call(mailbox, {:take, tracker, set, opts}, :infinity)

  @doc "Changes flags. The session of `tracker` gets no update for them."
  def store(mailbox, tracker, set, flags),
    do: GenServer.call(mailbox, {:store, tracker, set, flags}, :infinity)

  @doc "Searches; returns the data for the client and the UIDs of all matches."
  def search(mailbox, tracker, kind, criteria),
    do: GenServer.call(mailbox, {:search, tracker, kind, criteria}, :infinity)

  @doc "Removes messages flagged `\\Deleted`, optionally only those in `uids`."
  def expunge(mailbox, uids),
    do: GenServer.call(mailbox, {:expunge, uids}, :infinity)

  @doc "Removes the messages with these UIDs, whatever their flags."
  def remove(mailbox, uids), do: GenServer.call(mailbox, {:remove, uids}, :infinity)

  @impl true
  def init({name, uid_validity, special_use}) do
    {:ok, tracker} = MailboxTracker.start_link(0)

    {:ok,
     %{
       name: name,
       uid_validity: uid_validity,
       special_use: special_use,
       tracker: tracker,
       subscribed: false,
       messages: [],
       uid_next: 1
     }}
  end

  @impl true
  def handle_call({:list_data, options}, _from, state) do
    hidden? =
      (options.select_subscribed and not state.subscribed) or
        (options.select_special_use and state.special_use == [])

    special_use? = options.return_special_use or options.select_special_use

    data = %ListData{
      mailbox: state.name,
      delim: @delim,
      attrs:
        if(state.subscribed, do: ["\\Subscribed"], else: []) ++
          if(special_use?, do: state.special_use, else: []),
      status: options.return_status && status(state)
    }

    {:reply, if(hidden?, do: nil, else: data), state}
  end

  def handle_call({:status_data, _options}, _from, state), do: {:reply, status(state), state}
  def handle_call({:rename, name}, _from, state), do: {:reply, :ok, %{state | name: name}}

  def handle_call({:set_subscribed, value}, _from, state),
    do: {:reply, :ok, %{state | subscribed: value}}

  def handle_call(:open, _from, state) do
    {:ok, tracker} = MailboxTracker.new_session(state.tracker)
    flags = state.messages |> Enum.flat_map(& &1.flags) |> Enum.uniq() |> Enum.sort()
    unseen = Enum.find_index(state.messages, &(not Message.flag?(&1, "\\Seen")))

    data = %SelectData{
      mailbox: state.name,
      flags: flags,
      permanent_flags: flags ++ ["\\*"],
      num_messages: length(state.messages),
      first_unseen: unseen && unseen + 1,
      uid_next: state.uid_next,
      uid_validity: state.uid_validity
    }

    {:reply, {data, tracker}, state}
  end

  def handle_call({:append, messages}, _from, state) do
    new =
      for {{data, %AppendOptions{} = options}, uid} <- Enum.with_index(messages, state.uid_next) do
        flags = MapSet.new(options.flags, &Message.canonical_flag/1)
        %Message{uid: uid, data: data, time: options.time || DateTime.utc_now(), flags: flags}
      end

    count = length(state.messages)

    # One update per message: trackers cannot handle a jump in the number of
    # messages (see SessionTracker.encode_seq_num/2).
    for {_message, n} <- Enum.with_index(new, count + 1),
        do: MailboxTracker.queue_num_messages(state.tracker, n)

    state = %{
      state
      | messages: state.messages ++ new,
        uid_next: state.uid_next + length(new)
    }

    {:reply, {state.uid_validity, Enum.map(new, & &1.uid)}, state}
  end

  def handle_call({:take, tracker, set, opts}, _from, state) do
    if Keyword.get(opts, :mark_seen, false) do
      {taken, state} =
        update(state, tracker, set, &%{&1 | flags: MapSet.put(&1.flags, "\\seen")}, nil)

      {:reply, taken, state}
    else
      {:reply, for({_seq, client_seq, msg} <- select(state, tracker, set), do: {client_seq, msg}),
       state}
    end
  end

  def handle_call({:store, tracker, set, flags}, _from, state) do
    {taken, state} = update(state, tracker, set, &Message.store(&1, flags), tracker)
    {:reply, taken, state}
  end

  def handle_call({:search, tracker, kind, criteria}, _from, state) do
    criteria = static_criteria(criteria, state)

    matches =
      for {_seq, client_seq, msg} <- numbered(state, tracker),
          Message.match?(msg, client_seq, criteria),
          do: {client_seq, msg.uid}

    uids = Enum.map(matches, &elem(&1, 1))
    nums = if kind == :uid, do: uids, else: for({seq, _uid} <- matches, seq != 0, do: seq)

    data = %SearchData{
      uid: kind == :uid,
      all: NumSet.new(nums),
      min: Enum.min(nums, fn -> nil end),
      max: Enum.max(nums, fn -> nil end),
      count: length(nums)
    }

    {:reply, {data, NumSet.new(uids)}, state}
  end

  def handle_call({:expunge, uids}, _from, state) do
    {:reply, :ok,
     remove_messages(state, fn msg ->
       Message.flag?(msg, "\\Deleted") and (uids == nil or NumSet.contains?(uids, msg.uid))
     end)}
  end

  def handle_call({:remove, uids}, _from, state) do
    uids = MapSet.new(uids)
    {:reply, :ok, remove_messages(state, &MapSet.member?(uids, &1.uid))}
  end

  defp status(state) do
    count = length(state.messages)

    %StatusData{
      mailbox: state.name,
      messages: count,
      uid_next: state.uid_next,
      uid_validity: state.uid_validity,
      unseen: count - Enum.count(state.messages, &Message.flag?(&1, "\\Seen")),
      deleted: Enum.count(state.messages, &Message.flag?(&1, "\\Deleted")),
      size: state.messages |> Enum.map(&byte_size(&1.data)) |> Enum.sum(),
      recent: 0
    }
  end

  # Messages in the set as {server_seq, client_seq, message}.
  defp select(state, tracker, {kind, set}) do
    set = static_set(set, max_num(state, kind))

    for {seq, client_seq, msg} <- numbered(state, tracker),
        NumSet.contains?(set, if(kind == :uid, do: msg.uid, else: client_seq)),
        do: {seq, client_seq, msg}
  end

  # All messages as {server_seq, client_seq, message}.
  defp numbered(state, tracker) do
    seqs = Enum.to_list(1..length(state.messages)//1)
    Enum.zip([seqs, SessionTracker.encode_seq_nums(tracker, seqs), state.messages])
  end

  defp update(state, tracker, set, fun, source) do
    updated =
      for {seq, client_seq, msg} <- select(state, tracker, set), do: {seq, client_seq, fun.(msg)}

    for {seq, _client_seq, msg} <- updated do
      MailboxTracker.queue_message_flags(
        state.tracker,
        seq,
        msg.uid,
        Message.flag_list(msg),
        source
      )
    end

    by_uid = Map.new(updated, fn {_seq, _client_seq, msg} -> {msg.uid, msg} end)
    messages = Enum.map(state.messages, &Map.get(by_uid, &1.uid, &1))

    {for({_seq, client_seq, msg} <- updated, do: {client_seq, msg}),
     %{state | messages: messages}}
  end

  # Queues the updates from the last message to the first, which keeps the
  # remaining sequence numbers valid.
  defp remove_messages(state, fun) do
    {removed, kept} = state.messages |> Enum.with_index(1) |> Enum.split_with(&fun.(elem(&1, 0)))

    for {_msg, seq} <- Enum.reverse(removed),
        do: MailboxTracker.queue_expunge(state.tracker, seq)

    %{state | messages: Enum.map(kept, &elem(&1, 0))}
  end

  defp max_num(state, :seq), do: length(state.messages)
  defp max_num(state, :uid), do: state.uid_next - 1

  # Replaces "*" (0) by the largest number in use.
  defp static_set(set, max) do
    Enum.reduce(set.ranges, %NumSet{}, fn {first, last}, acc ->
      first = if first == 0, do: max, else: first
      last = if last == 0, do: max, else: last
      NumSet.add_range(acc, min(first, last), max(first, last))
    end)
  end

  defp static_criteria(%SearchCriteria{} = c, state) do
    %{
      c
      | seq_num: Enum.map(c.seq_num, &static_set(&1, max_num(state, :seq))),
        uid: Enum.map(c.uid, &static_set(&1, max_num(state, :uid))),
        not: Enum.map(c.not, &static_criteria(&1, state)),
        or: Enum.map(c.or, fn pair -> Enum.map(pair, &static_criteria(&1, state)) end)
    }
  end
end
