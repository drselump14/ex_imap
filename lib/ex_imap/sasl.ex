defmodule ExImap.SASL do
  @moduledoc """
  SASL client mechanisms for `ExImap.Client.authenticate/3`.

  A mechanism is plain data: its name, an optional initial response (sent
  with SASL-IR when the server supports it) and a `step` function that turns
  a server challenge (already base64-decoded) into a response:

      %ExImap.SASL{
        mechanism: "X-CUSTOM",
        initial_response: "hello",
        step: fn challenge -> {:ok, "response"} end
      }

  `step` may return `{:error, reason}` to abort (the client sends `*`).

  Built in: `plain/3`, `xoauth2/2`, `oauthbearer/3`.
  """

  @enforce_keys [:mechanism]
  defstruct [:mechanism, :initial_response, step: nil]

  @type t :: %__MODULE__{
          mechanism: String.t(),
          initial_response: binary | nil,
          step: (binary -> {:ok, binary} | {:error, term}) | nil
        }

  @doc "PLAIN (RFC 4616). `authzid` is optional."
  @spec plain(String.t(), String.t(), String.t()) :: t
  def plain(username, password, authzid \\ "") do
    %__MODULE__{
      mechanism: "PLAIN",
      initial_response: authzid <> <<0>> <> username <> <<0>> <> password,
      step: fn _ -> {:error, :unexpected_challenge} end
    }
  end

  @doc """
  XOAUTH2 (Google/Microsoft). On failure the server sends a JSON error as a
  challenge, to which the client must reply with an empty response; the
  command then fails with the server's NO.
  """
  @spec xoauth2(String.t(), String.t()) :: t
  def xoauth2(username, token) do
    %__MODULE__{
      mechanism: "XOAUTH2",
      initial_response: "user=" <> username <> "\x01auth=Bearer " <> token <> "\x01\x01",
      step: fn _error_json -> {:ok, ""} end
    }
  end

  @doc """
  OAUTHBEARER (RFC 7628). `opts` may include `:host` and `:port`.
  On an error challenge the client replies with `\\x01` as the RFC requires.
  """
  @spec oauthbearer(String.t(), String.t(), keyword) :: t
  def oauthbearer(username, token, opts \\ []) do
    gs2 = "n,a=" <> escape_saslname(username) <> ","

    kvs =
      [
        opts[:host] && "host=" <> opts[:host],
        opts[:port] && "port=" <> to_string(opts[:port]),
        "auth=Bearer " <> token
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.map_join(&(&1 <> "\x01"))

    %__MODULE__{
      mechanism: "OAUTHBEARER",
      initial_response: gs2 <> "\x01" <> kvs <> "\x01",
      step: fn _error_json -> {:ok, "\x01"} end
    }
  end

  defp escape_saslname(s), do: s |> String.replace("=", "=3D") |> String.replace(",", "=2C")
end
