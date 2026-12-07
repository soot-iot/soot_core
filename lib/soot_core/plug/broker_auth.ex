defmodule SootCore.Plug.BrokerAuth do
  @moduledoc """
  HTTP authentication endpoint for an MQTT broker (EMQX's HTTP
  authenticator). It answers one question per connection attempt: may
  this client use the client id and username it claims, given the
  certificate it presented? The decision is `SootCore.BrokerAuth.decide/1`.

  It is called by the broker, never by devices. In a Phoenix router (this
  is what `mix soot_core.install` generates):

      scope "/broker" do
        forward "/auth", SootCore.Plug.BrokerAuth
      end

  ## Configuration

      # config/runtime.exs
      config :soot_core, broker_auth_secret: System.fetch_env!("SOOT_BROKER_AUTH_SECRET")

  The secret is a string of at least 32 bytes (`mix phx.gen.secret`)
  shared with the broker. It is read on every request, so it can come
  from `runtime.exs`. The plug option `secret: "..."` overrides the
  application environment and is checked when the plug is initialised
  (`ArgumentError` if it is too short). Without a usable secret the
  endpoint answers every request with 503 and logs an error; it never
  decides anything unauthenticated.

  ## Request

      POST /broker/auth
      authorization: Bearer <secret>
      content-type: application/json

      {
        "clientid":         "<MQTT client id>",
        "username":         "<MQTT username>",
        "cert_common_name": "<CN of the verified client certificate>",
        "cert_subject":     "<subject of the verified client certificate>",
        "peerhost":         "<client address>"
      }

  In EMQX terms the body is `clientid = "${clientid}"`, `username =
  "${username}"`, `cert_common_name = "${cert_common_name}"`,
  `cert_subject = "${cert_subject}"`, `peerhost = "${peerhost}"`.
  `peerhost` is only logged. The secret is compared in constant time.

  ## Responses

  | Status | Body | When |
  | --- | --- | --- |
  | 200 | `{"result":"allow","is_superuser":false}` | the certificate is the operational certificate subject of the device named by `clientid`, in the tenant named by `username`; device `:operational`, tenant `:active` |
  | 200 | `{"result":"deny"}` | a certificate was presented and anything above does not hold; also a body that is not a JSON object or is over 16 KiB |
  | 200 | `{"result":"ignore"}` | `cert_common_name` and `cert_subject` are both absent, empty or `"undefined"`: no client certificate, not a device |
  | 401 | `{"error":"unauthorized"}` | missing or wrong `authorization` header |
  | 405 | `{"error":"method_not_allowed"}` | not a POST |
  | 503 | `{"error":"broker_auth_not_configured"}` | no secret configured |

  The reason for a deny is logged (level `:info`), not returned.

  ## What the broker must do

    * Require and verify a client certificate on the device listener,
      against the fleet's CAs. `"ignore"` means "no certificate was
      presented"; on a listener that does not require one, a client can
      get that answer by not sending one, and whatever authenticator
      comes next decides.
    * Leave the client id and username as the client sent them
      (`peer_cert_as_username` and `peer_cert_as_clientid` off).
    * Treat this authenticator's failure as a refusal. EMQX takes any
      status other than 200/204, and an unreachable endpoint, as
      `ignore` and moves on to the next authenticator; with no
      authenticator left the connection is refused. Do not put an
      authenticator behind this one that would let a device in.
    * Call this endpoint over a network path devices cannot reach, or
      over TLS. The secret keeps a device from asking questions here; it
      does not protect the answer in transit.
  """

  @behaviour Plug
  import Plug.Conn

  require Logger

  @max_body_bytes 16 * 1024
  @min_secret_bytes 32

  @impl true
  def init(opts) do
    case Keyword.fetch(opts, :secret) do
      {:ok, secret} ->
        if not usable?(secret) do
          raise ArgumentError,
                "SootCore.Plug.BrokerAuth: :secret must be a string of at least " <>
                  "#{@min_secret_bytes} bytes"
        end

        opts

      :error ->
        opts
    end
  end

  @impl true
  def call(conn, opts) do
    with {:ok, secret} <- fetch_secret(opts),
         :ok <- authenticate(conn, secret),
         :ok <- check_method(conn) do
      decide(conn)
    else
      {:error, :not_configured} ->
        Logger.error(
          "SootCore.Plug.BrokerAuth is mounted but `config :soot_core, :broker_auth_secret` " <>
            "is not set to a string of at least #{@min_secret_bytes} bytes; refusing to serve"
        )

        respond(conn, 503, %{error: "broker_auth_not_configured"})

      {:error, :unauthorized} ->
        respond(conn, 401, %{error: "unauthorized"})

      {:error, :method_not_allowed} ->
        respond(conn, 405, %{error: "method_not_allowed"})
    end
  end

  @doc """
  The configured secret, or an `ArgumentError` if there is none. Call it
  from the application's `start/2` to refuse to boot without one.
  """
  @spec secret!() :: String.t()
  def secret! do
    case fetch_secret([]) do
      {:ok, secret} ->
        secret

      {:error, :not_configured} ->
        raise ArgumentError,
              "`config :soot_core, :broker_auth_secret` must be a string of at least " <>
                "#{@min_secret_bytes} bytes"
    end
  end

  defp fetch_secret(opts) do
    secret = Keyword.get(opts, :secret) || Application.get_env(:soot_core, :broker_auth_secret)
    if usable?(secret), do: {:ok, secret}, else: {:error, :not_configured}
  end

  defp usable?(secret), do: is_binary(secret) and byte_size(secret) >= @min_secret_bytes

  defp authenticate(conn, secret) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> given] ->
        if Plug.Crypto.secure_compare(given, secret), do: :ok, else: {:error, :unauthorized}

      _ ->
        {:error, :unauthorized}
    end
  end

  defp check_method(%Plug.Conn{method: "POST"}), do: :ok
  defp check_method(_), do: {:error, :method_not_allowed}

  defp decide(conn) do
    {input, decision} =
      case read_json_body(conn) do
        {:ok, body} -> {body, SootCore.BrokerAuth.decide(body)}
        {:error, reason} -> {%{}, {:deny, reason}}
      end

    case decision do
      :allow ->
        respond(conn, 200, %{result: "allow", is_superuser: false})

      :ignore ->
        respond(conn, 200, %{result: "ignore"})

      {:deny, reason} ->
        Logger.info(
          "broker auth denied: #{inspect(reason)} " <>
            "clientid=#{inspect(input["clientid"])} username=#{inspect(input["username"])} " <>
            "cert_subject=#{inspect(input["cert_subject"])} peerhost=#{inspect(input["peerhost"])}"
        )

        respond(conn, 200, %{result: "deny"})
    end
  end

  # Behind a Phoenix endpoint `Plug.Parsers` has usually read the body
  # already; the parsed map is then in `conn.body_params`.
  # `Plug.Parsers` puts JSON that is not an object under "_json".
  defp read_json_body(%Plug.Conn{body_params: %{"_json" => _}}),
    do: {:error, :invalid_json_body}

  defp read_json_body(%Plug.Conn{body_params: %{} = body})
       when not is_struct(body) and map_size(body) > 0,
       do: {:ok, body}

  defp read_json_body(conn) do
    with {:ok, raw, _conn} <- Plug.Conn.read_body(conn, length: @max_body_bytes),
         {:ok, body} when is_map(body) <- Jason.decode(raw) do
      {:ok, body}
    else
      {:more, _partial, _conn} -> {:error, :body_too_large}
      _ -> {:error, :invalid_json_body}
    end
  end

  defp respond(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
    |> halt()
  end
end
