defmodule ExImap.MemServer do
  @moduledoc """
  An in-memory IMAP backend for `ExImap.Server`, meant for tests.

  Port of go-imap's `imapmemserver`. Everything is lost when the process stops.

      {:ok, mem} = ExImap.MemServer.start_link()
      {:ok, user} = ExImap.MemServer.User.start_link("user", "pass")
      :ok = ExImap.MemServer.User.create(user, "INBOX")
      :ok = ExImap.MemServer.add_user(mem, user)

      {:ok, server} =
        ExImap.Server.start_link(
          insecure_auth: true,
          caps: ["IMAP4rev1", "IMAP4rev2"],
          new_session: fn _conn -> {:ok, ExImap.MemServer.new_session(mem)} end
        )
  """

  use Agent

  alias ExImap.MemServer.{Session, User}

  @type t :: Agent.agent()

  @doc "Starts a backend without users."
  @spec start_link(keyword()) :: Agent.on_start()
  def start_link(opts \\ []), do: Agent.start_link(fn -> %{} end, opts)

  @doc "Adds a user started with `ExImap.MemServer.User.start_link/2`."
  @spec add_user(t(), User.t()) :: :ok
  def add_user(server, user) do
    name = User.username(user)
    Agent.update(server, &Map.put(&1, name, user))
  end

  @doc false
  @spec user(t(), String.t()) :: User.t() | nil
  def user(server, username), do: Agent.get(server, &Map.get(&1, username))

  @doc "Creates the session value for one connection."
  @spec new_session(t()) :: Session.t()
  def new_session(server), do: Session.new(server)
end
