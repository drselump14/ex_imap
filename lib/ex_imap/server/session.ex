defmodule ExImap.Server.Session do
  @moduledoc """
  Behaviour implemented by IMAP server backends.

  A session value is created for each accepted connection by the
  `:new_session` callback passed to `ExImap.Server`. It is commonly a struct
  whose module implements this behaviour, e.g. `%ExImap.MemServer.Session{}`.
  Every callback receives the session value as its first argument and returns
  an updated session value (when the backend keeps per-connection state).

  Callbacks may return `:ok` (or `{:ok, session}`) for commands with no result.
  Commands returning data use `{:ok, session, result}`. Errors are returned as
  `{:error, %ExImap.Error{}}` (or any exception/error term; unexpected errors
  are converted to `NO [SERVERBUG] Internal server error`).

  Two callbacks, `list/6` and `append/5`, also receive the connection handle so
  backends can inspect connection-scoped information. The connection handle
  implements `ExImap.Server.Conn.enabled_caps/1` and `ExImap.Server.Conn.bye/2`.
  `list/5` and `append/4` are accepted as fallbacks for convenience.

  Optional callbacks are detected with `function_exported?/3` on the session
  module. In particular `authenticate_mechanisms/0` and `append_limit/0` take
  no session argument; `namespace/1`, `move/4`, `authenticate/2`,
  `unauthenticate/1` take the session value.
  """

  alias ExImap.{
    AppendData,
    CopyData,
    Error,
    NamespaceData,
    SearchData,
    SelectData,
    StatusData
  }

  alias ExImap.Server.{
    Conn,
    CreateOptions,
    ExpungeWriter,
    FetchOptions,
    FetchWriter,
    ListOptions,
    ListWriter,
    MoveWriter,
    NumSet,
    RenameOptions,
    SearchCriteria,
    SearchOptions,
    SelectOptions,
    StatusOptions,
    StoreFlags,
    StoreOptions,
    UpdateWriter
  }

  @type state :: term()
  @type result(t) :: {:ok, state(), t} | {:ok, state()} | :ok | {:error, term()}

  @callback close(state()) :: :ok | {:error, term()}

  # Not authenticated state
  @callback login(state(), username :: String.t(), password :: String.t()) ::
              {:ok, state()} | :ok | {:error, term()}

  # Authenticated state
  @callback select(state(), mailbox :: String.t(), SelectOptions.t()) ::
              {:ok, state(), SelectData.t()} | {:error, term()}
  @callback create(state(), mailbox :: String.t(), CreateOptions.t()) ::
              {:ok, state()} | :ok | {:error, term()}
  @callback delete(state(), mailbox :: String.t()) :: {:ok, state()} | :ok | {:error, term()}

  @callback rename(state(), mailbox :: String.t(), new_name :: String.t(), RenameOptions.t()) ::
              {:ok, state()} | :ok | {:error, term()}

  @callback subscribe(state(), mailbox :: String.t()) :: {:ok, state()} | :ok | {:error, term()}
  @callback unsubscribe(state(), mailbox :: String.t()) :: {:ok, state()} | :ok | {:error, term()}

  @callback list(
              state(),
              conn :: Conn.t(),
              writer :: ListWriter.t(),
              reference :: String.t(),
              patterns :: [String.t()],
              ListOptions.t()
            ) :: {:ok, state()} | :ok | {:error, term()}

  @callback status(state(), mailbox :: String.t(), StatusOptions.t()) ::
              {:ok, state(), StatusData.t()} | {:error, term()}

  @callback append(
              state(),
              conn :: Conn.t(),
              mailbox :: String.t(),
              data :: binary(),
              options :: ExImap.Server.AppendOptions.t()
            ) :: {:ok, state(), AppendData.t() | nil} | {:error, term()}

  @callback poll(state(), writer :: UpdateWriter.t(), allow_expunge :: boolean()) ::
              {:ok, state()} | :ok | {:error, term()}

  @callback idle(state(), writer :: UpdateWriter.t(), stop :: reference()) ::
              {:ok, state()} | :ok | {:error, term()}

  # Selected state
  @callback unselect(state()) :: {:ok, state()} | :ok | {:error, term()}

  @callback expunge(state(), writer :: ExpungeWriter.t(), uids :: ExImap.NumSet.t() | nil) ::
              {:ok, state()} | :ok | {:error, term()}

  @callback search(
              state(),
              kind :: :seq | :uid,
              criteria :: SearchCriteria.t(),
              options :: SearchOptions.t()
            ) ::
              {:ok, state(), SearchData.t()} | {:error, term()}

  @callback fetch(
              state(),
              writer :: FetchWriter.t(),
              num_set :: NumSet.t(),
              options :: FetchOptions.t()
            ) ::
              {:ok, state()} | :ok | {:error, term()}

  @callback store(
              state(),
              writer :: FetchWriter.t(),
              num_set :: NumSet.t(),
              flags :: StoreFlags.t(),
              options :: StoreOptions.t()
            ) :: {:ok, state()} | :ok | {:error, term()}

  @callback copy(state(), num_set :: NumSet.t(), dest :: String.t()) ::
              {:ok, state(), CopyData.t() | nil} | {:error, term()}

  # Optional authenticated/selected commands
  @callback namespace(state()) :: {:ok, state(), NamespaceData.t()} | {:error, term()}

  @callback move(state(), writer :: MoveWriter.t(), num_set :: NumSet.t(), dest :: String.t()) ::
              {:ok, state()} | :ok | {:error, term()}

  @doc "SASL mechanisms to advertise. Without this callback only PLAIN is offered, using `login/3`."
  @callback authenticate_mechanisms() :: [String.t()]

  @doc """
  Starts a SASL exchange. The returned step function is called with the
  client's response (`nil` if it sent no initial response) and returns

    * `{:continue, challenge}` or `{:continue, challenge, next_step}`
    * `{:ok, state}` with the session state of the authenticated user, or `:ok`
    * `{:error, reason}`

  A `{module, state}` pair works too; it is called as `module.next(state, response)`.
  """
  @callback authenticate(state(), mechanism :: String.t()) ::
              {:ok, state(), term()} | {:error, term()}
  @callback unauthenticate(state()) :: {:ok, state()} | :ok | {:error, term()}
  @callback append_limit() :: non_neg_integer()

  @optional_callbacks [
    namespace: 1,
    move: 4,
    authenticate_mechanisms: 0,
    authenticate: 2,
    unauthenticate: 1,
    append_limit: 0
  ]

  @doc false
  def auth_failed do
    %Error{
      type: :no,
      code: :authenticationfailed,
      text: "Authentication failed"
    }
  end

  @doc false
  def split(session) when is_struct(session), do: {session.__struct__, session}
  def split({module, state}) when is_atom(module), do: {module, state}
  def split(module) when is_atom(module), do: {module, nil}

  @doc false
  def join({module, _state}, new_state) when is_atom(module), do: {module, new_state}
  def join(module, new_state) when is_atom(module), do: new_state

  @doc false
  def join(original, new_state, :wrapper) do
    case original do
      {_module, _state} -> join(original, new_state)
      %{__struct__: module} -> %{new_state | __struct__: module}
      _ -> new_state
    end
  end

  @doc false
  def dispatch(session, fun, args) do
    {module, state} = split(session)
    original = session

    result =
      if function_exported?(module, fun, length(args) + 1) do
        apply(module, fun, [state | args])
      else
        {:error, %Error{type: :bad, code: :clientbug, text: "#{fun} is not supported"}}
      end

    normalize_result(original, result)
  end

  @doc false
  def normalize_result(original, :ok), do: {:ok, original}
  def normalize_result(original, {:ok, new_state}), do: {:ok, join_state(original, new_state)}

  def normalize_result(original, {:ok, new_state, result}),
    do: {:ok, join_state(original, new_state), result}

  def normalize_result(_original, {:error, _} = err), do: err
  def normalize_result(_original, {:error, _, _} = err), do: err

  defp join_state(original, new_state) do
    case original do
      {module, _state} -> {module, new_state}
      %{__struct__: _module} -> new_state
      module when is_atom(module) -> new_state
      _ -> new_state
    end
  end

  @doc false
  def export?(session, fun, arity) do
    {module, _state} = split(session)
    function_exported?(module, fun, arity)
  end

  @doc false
  def module_export?(session, fun, arity) do
    {module, _state} = split(session)
    function_exported?(module, fun, arity)
  end

  @doc false
  def optional(session, fun, args) do
    {module, _state} = split(session)

    if function_exported?(module, fun, length(args) + 1) do
      dispatch(session, fun, args)
    else
      {:error, %Error{type: :bad, code: :clientbug, text: "#{fun} is not supported"}}
    end
  end
end
