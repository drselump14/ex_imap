defmodule ExImap.Server.SessionTracker do
  @moduledoc """
  Per-session view of a mailbox's queued updates.

  Port of go-imap's `SessionTracker`: updates are queued by
  `ExImap.Server.MailboxTracker`, flushed by `poll/3`, and `idle/3` blocks
  waiting for new updates until it receives `{:stop_idle, stop}`.
  """

  use GenServer

  alias ExImap.Server.{MailboxTracker, UpdateWriter}

  @type t :: pid()

  @doc false
  def start_link(mailbox, num_messages) do
    GenServer.start_link(__MODULE__, %{mailbox: mailbox, num_messages: num_messages})
  end

  @doc "Unregisters this session from its mailbox tracker."
  @spec close(t()) :: :ok
  def close(tracker) do
    case GenServer.call(tracker, :close) do
      {:ok, mailbox} ->
        if is_pid(mailbox), do: MailboxTracker.remove_session(mailbox, tracker)
        GenServer.stop(tracker, :normal)
        :ok

      :ok ->
        :ok
    end
  catch
    :exit, _ -> :ok
  end

  @doc false
  def queue_update(tracker, update, total_num_messages) do
    GenServer.call(tracker, {:queue, update, total_num_messages})
  catch
    :exit, _ -> :ok
  end

  @doc """
  Flushes queued updates through `writer`.

  When `allow_expunge` is false, updates stop at the first queued `EXPUNGE`
  which stays in the queue together with all later updates.
  """
  @spec poll(t(), UpdateWriter.t(), boolean()) :: :ok
  def poll(tracker, %UpdateWriter{} = writer, allow_expunge) do
    updates = GenServer.call(tracker, {:take, allow_expunge})

    Enum.reduce_while(updates, :ok, fn
      {:expunge, seq}, _acc ->
        case UpdateWriter.write_expunge(writer, seq) do
          :ok -> {:cont, :ok}
          {:error, _} = err -> {:halt, err}
        end

      {:num_messages, n}, _acc ->
        UpdateWriter.write_num_messages(writer, n)
        {:cont, :ok}

      {:mailbox_flags, flags}, _acc ->
        UpdateWriter.write_mailbox_flags(writer, flags)
        {:cont, :ok}

      {:message_flags, seq, uid, flags}, _acc ->
        UpdateWriter.write_message_flags(writer, seq, uid, flags)
        {:cont, :ok}
    end)

    :ok
  end

  @doc """
  Continuously flushes mailbox updates until `{:stop_idle, stop}` arrives.

  Only one `idle/3` call may be active per session tracker at a time.
  """
  @spec idle(t(), UpdateWriter.t(), reference()) :: :ok | {:error, term()}
  def idle(tracker, %UpdateWriter{} = writer, stop) do
    case GenServer.call(tracker, {:register_waiter, self()}) do
      :ok ->
        idle_loop(tracker, writer, stop)

      {:error, _} = err ->
        err
    end
  end

  defp idle_loop(tracker, writer, stop) do
    poll(tracker, writer, true)

    receive do
      {:tracker_update, _tracker} ->
        idle_loop(tracker, writer, stop)

      {:stop_idle, ^stop} ->
        GenServer.call(tracker, {:unregister_waiter, self()})
        :ok
    end
  end

  @doc false
  def set_num_messages(tracker, n) do
    GenServer.call(tracker, {:set_num_messages, n})
  catch
    :exit, _ -> :ok
  end

  @doc """
  Converts a client-view sequence number into the server-view sequence number.

  Returns `0` if the message no longer exists on the server.
  """
  @spec decode_seq_num(t(), non_neg_integer()) :: non_neg_integer()
  def decode_seq_num(tracker, seq), do: GenServer.call(tracker, {:decode_seq_num, seq})

  @doc """
  Converts a server-view sequence number into the client-view sequence number.

  Returns `0` if the message does not exist from the client's point of view.
  """
  @spec encode_seq_num(t(), non_neg_integer()) :: non_neg_integer()
  def encode_seq_num(tracker, seq), do: tracker |> encode_seq_nums([seq]) |> hd()

  @doc "Like `encode_seq_num/2` for many numbers, with a single call to the tracker."
  @spec encode_seq_nums(t(), Enumerable.t()) :: [non_neg_integer()]
  def encode_seq_nums(tracker, seqs), do: GenServer.call(tracker, {:encode_seq_nums, seqs})

  # `queue` holds the updates with the newest first.
  @impl true
  def init(state), do: {:ok, Map.merge(state, %{queue: [], waiter: nil})}

  @impl true
  def handle_call(:close, _from, state) do
    {:reply, {:ok, state.mailbox}, %{state | mailbox: nil, waiter: nil}}
  end

  def handle_call({:queue, update, total}, _from, state) do
    state = %{state | queue: [update | state.queue], num_messages: total}

    if is_pid(state.waiter) do
      send(state.waiter, {:tracker_update, self()})
    end

    {:reply, :ok, state}
  end

  def handle_call({:take, true}, _from, state) do
    {:reply, Enum.reverse(state.queue), %{state | queue: []}}
  end

  def handle_call({:take, false}, _from, state) do
    {taken, rest} =
      state.queue |> Enum.reverse() |> Enum.split_while(&(elem(&1, 0) != :expunge))

    {:reply, taken, %{state | queue: Enum.reverse(rest)}}
  end

  def handle_call({:register_waiter, pid}, _from, state) do
    if state.waiter == nil do
      {:reply, :ok, %{state | waiter: pid}}
    else
      {:reply, {:error, :already_idling}, state}
    end
  end

  def handle_call({:unregister_waiter, pid}, _from, state) do
    state = if state.waiter == pid, do: %{state | waiter: nil}, else: state
    {:reply, :ok, state}
  end

  def handle_call({:set_num_messages, n}, _from, state) do
    {:reply, :ok, %{state | num_messages: n}}
  end

  def handle_call({:decode_seq_num, seq}, _from, state) do
    result =
      if seq == 0 do
        0
      else
        seq = state.queue |> Enum.reverse() |> apply_expunges(seq)

        if seq > state.num_messages do
          0
        else
          seq
        end
      end

    {:reply, result, state}
  end

  def handle_call({:encode_seq_nums, seqs}, _from, state) do
    # Flag updates do not change sequence numbers.
    queue = Enum.filter(state.queue, &(elem(&1, 0) in [:num_messages, :expunge]))

    {:reply, Enum.map(seqs, &encode(&1, queue, state.num_messages)), state}
  end

  defp encode(seq, _queue, num_messages) when seq == 0 or seq > num_messages, do: 0

  defp encode(seq, queue, _num_messages) do
    Enum.reduce(queue, seq, fn
      {:num_messages, n}, acc when acc == n -> 0
      {:expunge, expunge}, acc when acc >= expunge -> acc + 1
      _update, acc -> acc
    end)
  end

  defp apply_expunges(queue, seq) do
    Enum.reduce_while(queue, seq, fn
      {:expunge, expunge}, acc ->
        cond do
          acc == expunge -> {:halt, 0}
          acc > expunge -> {:cont, acc - 1}
          true -> {:cont, acc}
        end

      _update, acc ->
        {:cont, acc}
    end)
  end
end
