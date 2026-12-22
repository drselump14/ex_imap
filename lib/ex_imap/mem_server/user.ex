defmodule ExImap.MemServer.User do
  @moduledoc "A user of `ExImap.MemServer`, with a password and mailboxes."

  use GenServer

  alias ExImap.Error
  alias ExImap.MemServer.Mailbox
  alias ExImap.Server.CreateOptions

  @type t :: pid()

  @spec start_link(String.t(), String.t()) :: GenServer.on_start()
  def start_link(username, password),
    do: GenServer.start_link(__MODULE__, {username, password})

  @spec username(t()) :: String.t()
  def username(user), do: GenServer.call(user, :username)

  @spec login(t(), String.t(), String.t()) :: :ok | {:error, Error.t()}
  def login(user, username, password), do: GenServer.call(user, {:login, username, password})

  @doc "Creates a mailbox."
  @spec create(t(), String.t(), CreateOptions.t()) :: :ok | {:error, Error.t()}
  def create(user, name, options \\ %CreateOptions{}),
    do: GenServer.call(user, {:create, name, options})

  @doc """
  Deletes a mailbox. Its process stays alive until the user stops, because
  other sessions may still have the mailbox selected.
  """
  @spec delete(t(), String.t()) :: :ok | {:error, Error.t()}
  def delete(user, name), do: GenServer.call(user, {:delete, name})

  @spec rename(t(), String.t(), String.t()) :: :ok | {:error, Error.t()}
  def rename(user, old_name, new_name), do: GenServer.call(user, {:rename, old_name, new_name})

  @spec mailbox(t(), String.t()) :: {:ok, Mailbox.t()} | {:error, Error.t()}
  def mailbox(user, name), do: GenServer.call(user, {:mailbox, name})

  @doc "All mailboxes as `{name, pid}`, sorted by name."
  @spec mailboxes(t()) :: [{String.t(), Mailbox.t()}]
  def mailboxes(user), do: GenServer.call(user, :mailboxes)

  @impl true
  def init({username, password}),
    do: {:ok, %{username: username, password: password, mailboxes: %{}, uid_validity: 0}}

  @impl true
  def handle_call(:username, _from, state), do: {:reply, state.username, state}

  def handle_call({:login, username, password}, _from, state) do
    valid? = username == state.username and same?(password, state.password)
    {:reply, if(valid?, do: :ok, else: {:error, ExImap.Server.Session.auth_failed()}), state}
  end

  def handle_call({:create, name, options}, _from, state) do
    name = String.trim_trailing(name, Mailbox.delim())

    if Map.has_key?(state.mailboxes, name) do
      {:reply, already_exists(), state}
    else
      # UIDVALIDITY must change if a mailbox is deleted and created again.
      uid_validity = state.uid_validity + 1
      {:ok, mailbox} = Mailbox.start_link(name, uid_validity, options.special_use)

      {:reply, :ok,
       %{
         state
         | mailboxes: Map.put(state.mailboxes, name, mailbox),
           uid_validity: uid_validity
       }}
    end
  end

  def handle_call({:delete, name}, _from, state) do
    case Map.pop(state.mailboxes, name) do
      {nil, _} -> {:reply, not_found(), state}
      {_mailbox, mailboxes} -> {:reply, :ok, %{state | mailboxes: mailboxes}}
    end
  end

  def handle_call({:rename, old_name, new_name}, _from, state) do
    new_name = String.trim_trailing(new_name, Mailbox.delim())

    case state.mailboxes do
      %{^old_name => _, ^new_name => _} ->
        {:reply, already_exists(), state}

      %{^old_name => mailbox} ->
        :ok = Mailbox.rename(mailbox, new_name)
        mailboxes = state.mailboxes |> Map.delete(old_name) |> Map.put(new_name, mailbox)
        {:reply, :ok, %{state | mailboxes: mailboxes}}

      _ ->
        {:reply, not_found(), state}
    end
  end

  def handle_call({:mailbox, name}, _from, state) do
    case state.mailboxes do
      %{^name => mailbox} -> {:reply, {:ok, mailbox}, state}
      _ -> {:reply, not_found(), state}
    end
  end

  def handle_call(:mailboxes, _from, state), do: {:reply, Enum.sort(state.mailboxes), state}

  defp same?(a, b), do: byte_size(a) == byte_size(b) and :crypto.hash_equals(a, b)

  defp not_found,
    do: {:error, %Error{type: :no, code: :nonexistent, text: "No such mailbox"}}

  defp already_exists,
    do: {:error, %Error{type: :no, code: :alreadyexists, text: "Mailbox already exists"}}
end
