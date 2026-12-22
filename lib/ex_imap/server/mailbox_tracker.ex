defmodule ExImap.Server.MailboxTracker do
  @moduledoc """
  Tracks the state of a mailbox shared between sessions.

  Port of go-imap's `MailboxTracker`. Updates are queued to each session's
  `ExImap.Server.SessionTracker` in order; the source session (if any) is
  excluded from message flag updates.
  """

  use GenServer

  alias ExImap.Server.SessionTracker

  @type t :: pid()

  @doc "Starts a mailbox tracker with `num_messages` messages."
  @spec start_link(non_neg_integer()) :: GenServer.on_start()
  def start_link(num_messages), do: GenServer.start_link(__MODULE__, num_messages)

  @doc "Starts an unlinked mailbox tracker."
  @spec start(non_neg_integer()) :: GenServer.on_start()
  def start(num_messages), do: GenServer.start(__MODULE__, num_messages)

  @doc "Creates a new session view for this mailbox."
  @spec new_session(t()) :: {:ok, SessionTracker.t()}
  def new_session(tracker), do: GenServer.call(tracker, :new_session)

  @doc "Queues an `EXPUNGE` update for sequence number `seq`."
  @spec queue_expunge(t(), pos_integer(), pid() | nil) :: :ok
  def queue_expunge(tracker, seq, source \\ nil),
    do: GenServer.call(tracker, {:queue, {:expunge, seq}, source})

  @doc "Queues an `EXISTS` update."
  @spec queue_num_messages(t(), non_neg_integer()) :: :ok
  def queue_num_messages(tracker, n),
    do: GenServer.call(tracker, {:queue, {:num_messages, n}, nil})

  @doc "Queues a mailbox `FLAGS` update."
  @spec queue_mailbox_flags(t(), [binary()]) :: :ok
  def queue_mailbox_flags(tracker, flags),
    do: GenServer.call(tracker, {:queue, {:mailbox_flags, flags || []}, nil})

  @doc "Queues a message `FLAGS` update; `source` session is excluded."
  @spec queue_message_flags(t(), pos_integer(), non_neg_integer(), [binary()], pid() | nil) :: :ok
  def queue_message_flags(tracker, seq, uid, flags, source \\ nil) do
    GenServer.call(tracker, {:queue, {:message_flags, seq, uid, flags || []}, source})
  end

  @doc "Returns the current number of messages."
  @spec num_messages(t()) :: non_neg_integer()
  def num_messages(tracker), do: GenServer.call(tracker, :num_messages)

  @doc false
  def remove_session(tracker, session), do: GenServer.cast(tracker, {:remove_session, session})

  @impl true
  def init(num_messages), do: {:ok, %{num_messages: num_messages, sessions: %{}}}

  @impl true
  def handle_call(:new_session, _from, state) do
    {:ok, session} = SessionTracker.start_link(self(), state.num_messages)
    state = %{state | sessions: Map.put(state.sessions, session, true)}
    {:reply, {:ok, session}, state}
  end

  def handle_call(:num_messages, _from, state), do: {:reply, state.num_messages, state}

  def handle_call({:queue, update, source}, _from, state) do
    new_num_messages = validate_and_next(state.num_messages, update)

    sessions =
      state.sessions
      |> Map.keys()
      |> Enum.reject(&(&1 == source))

    Enum.each(sessions, fn session ->
      SessionTracker.queue_update(session, update, new_num_messages)
    end)

    {:reply, :ok, %{state | num_messages: new_num_messages}}
  end

  @impl true
  def handle_cast({:remove_session, session}, state) do
    {:noreply, %{state | sessions: Map.delete(state.sessions, session)}}
  end

  defp validate_and_next(num_messages, {:expunge, seq}) do
    cond do
      not is_integer(seq) or seq <= 0 ->
        raise ArgumentError, "imapserver: invalid expunge sequence number #{inspect(seq)}"

      seq > num_messages ->
        raise ArgumentError,
              "imapserver: expunge sequence number (#{seq}) out of range (#{num_messages} messages in mailbox)"

      true ->
        num_messages - 1
    end
  end

  defp validate_and_next(num_messages, {:num_messages, n}) do
    if n < num_messages do
      raise ArgumentError,
            "imapserver: cannot decrease mailbox number of messages from #{num_messages} to #{n}"
    end

    n
  end

  defp validate_and_next(num_messages, _update), do: num_messages
end
