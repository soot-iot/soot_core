defmodule SootCore.Plug.MTLS.EndToEndTest do
  @moduledoc """
  From a client certificate presented in a real TLS handshake to the
  `Device` actor that Ash policies see: an HTTPS server (Bandit) runs
  `AshPki.Plug.MTLS`, `SootCore.Plug.MTLS.Resolver` and
  `SootCore.Plug.Enroll`; the test is the device, speaking TLS with its
  own key and certificate.
  """

  use ExUnit.Case, async: false

  alias SootCore.Test.Factories

  @moduletag capture_log: true

  defmodule WhoAmI do
    @moduledoc false
    # Stands in for a device-facing endpoint: everything it reads, it
    # reads as the resolved device actor.
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      actor = conn.assigns.actor

      body =
        with {:ok, device} <- Ash.get(SootCore.Device, actor.id, actor: actor),
             {:ok, device} <- Ash.load(device, :tenant, actor: actor),
             {:ok, visible} <- Ash.read(SootCore.Device, actor: actor) do
          %{
            device_id: device.id,
            serial: device.serial,
            state: device.state,
            tenant: device.tenant.slug,
            visible_devices: length(visible)
          }
        else
          {:error, %Ash.Error.Forbidden{}} -> :forbidden
        end

      case body do
        :forbidden -> send_resp(conn, 403, Jason.encode!(%{error: "forbidden"}))
        body -> send_resp(conn, 200, Jason.encode!(body))
      end
    end
  end

  defmodule EnrollPipeline do
    @moduledoc false
    use Plug.Builder

    plug(AshPki.Plug.MTLS)
    plug(SootCore.Plug.Enroll)
  end

  defmodule DevicePipeline do
    @moduledoc false
    use Plug.Builder

    plug(AshPki.Plug.MTLS)
    plug(SootCore.Plug.MTLS.Resolver)
    plug(SootCore.Plug.MTLS.EndToEndTest.WhoAmI)
  end

  defmodule Endpoint do
    @moduledoc false
    use Plug.Router

    plug(:match)
    plug(:dispatch)

    forward("/enroll", to: SootCore.Plug.MTLS.EndToEndTest.EnrollPipeline)
    forward("/whoami", to: SootCore.Plug.MTLS.EndToEndTest.DevicePipeline)
  end

  setup do
    Factories.reset_ets!()
    tenant_ctx = Factories.fresh_tenant!("acme")
    bootstrap = Factories.bootstrapped_device!(tenant_ctx, "ACME-EU-WIDGET-0001-000001")

    server_key = X509.PrivateKey.new_ec(:secp256r1)

    server_cert =
      X509.Certificate.self_signed(server_key, "/CN=localhost", template: :server)

    # The TLS layer asks for a client certificate and accepts whatever it
    # gets, so that every accept/reject decision below is the plugs'.
    accept_any = {fn _cert, _event, state -> {:valid, state} end, nil}

    server =
      start_supervised!(
        {Bandit,
         plug: Endpoint,
         scheme: :https,
         ip: :loopback,
         port: 0,
         startup_log: false,
         thousand_island_options: [
           transport_options: [
             cert: X509.Certificate.to_der(server_cert),
             key: {:ECPrivateKey, X509.PrivateKey.to_der(server_key)},
             verify: :verify_peer,
             cacerts:
               for ca <- [tenant_ctx.root, tenant_ctx.intermediate] do
                 ca.certificate_pem |> X509.Certificate.from_pem!() |> X509.Certificate.to_der()
               end,
             fail_if_no_peer_cert: false,
             verify_fun: accept_any
           ]
         ]}
      )

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)

    {:ok, tenant_ctx |> Map.merge(bootstrap) |> Map.put(:port, port)}
  end

  # One HTTPS request over a fresh TLS connection, authenticated with the
  # given key and certificate (or with none).
  defp request(ctx, method, path, identity, body \\ nil) do
    identity_opts =
      case identity do
        nil ->
          []

        {key, certificate_pem} ->
          der = certificate_pem |> X509.Certificate.from_pem!() |> X509.Certificate.to_der()
          [cert: der, key: {:ECPrivateKey, X509.PrivateKey.to_der(key)}]
      end

    {:ok, socket} =
      :ssl.connect(
        ~c"localhost",
        ctx.port,
        [verify: :verify_none, active: false, mode: :binary] ++ identity_opts,
        5_000
      )

    payload = if body, do: Jason.encode!(body), else: ""

    :ok =
      :ssl.send(socket, [
        "#{method} #{path} HTTP/1.1\r\n",
        "host: localhost\r\n",
        "connection: close\r\n",
        "content-type: application/json\r\n",
        "content-length: #{byte_size(payload)}\r\n\r\n",
        payload
      ])

    response = receive_all(socket, "")
    :ssl.close(socket)

    [head, response_body] = String.split(response, "\r\n\r\n", parts: 2)
    ["HTTP/1.1 " <> status_line | _] = String.split(head, "\r\n")
    {status, _} = Integer.parse(status_line)
    {status, Jason.decode!(response_body)}
  end

  defp receive_all(socket, acc) do
    case :ssl.recv(socket, 0, 5_000) do
      {:ok, data} -> receive_all(socket, acc <> data)
      {:error, :closed} -> acc
    end
  end

  defp new_identity(ctx) do
    key = X509.PrivateKey.new_ec(:secp256r1)
    csr_pem = key |> X509.CSR.new("/CN=#{ctx.device.serial}") |> X509.CSR.to_pem()
    {key, csr_pem}
  end

  defp bootstrap_identity(ctx),
    do: {ctx.bootstrap_private_key, ctx.bootstrap_certificate.certificate_pem}

  defp enroll!(ctx) do
    {key, csr_pem} = new_identity(ctx)

    {200, body} =
      request(ctx, "POST", "/enroll", bootstrap_identity(ctx), %{
        "token" => ctx.plaintext_token,
        "csr_pem" => csr_pem
      })

    {key, body["certificate_pem"]}
  end

  test "a device enrolls with its bootstrap certificate, then acts as itself with the operational one",
       ctx do
    {key, csr_pem} = new_identity(ctx)

    assert {200, enrolled} =
             request(ctx, "POST", "/enroll", bootstrap_identity(ctx), %{
               "token" => ctx.plaintext_token,
               "csr_pem" => csr_pem
             })

    assert enrolled["device_id"] == ctx.device.id
    assert enrolled["state"] == "operational"

    # A second device in the same tenant, which the first must not see.
    Factories.bootstrapped_device!(ctx, "ACME-EU-WIDGET-0001-000002")

    assert {200, me} = request(ctx, "GET", "/whoami", {key, enrolled["certificate_pem"]})

    assert me == %{
             "device_id" => ctx.device.id,
             "serial" => "ACME-EU-WIDGET-0001-000001",
             "state" => "operational",
             "tenant" => "acme",
             "visible_devices" => 1
           }
  end

  test "a bootstrapped device is resolved but may read nothing yet", ctx do
    assert {403, %{"error" => "forbidden"}} =
             request(ctx, "GET", "/whoami", bootstrap_identity(ctx))
  end

  test "after enrollment the bootstrap certificate no longer resolves to the device", ctx do
    enroll!(ctx)

    assert {403, %{"error" => "device_actor_unresolved"}} =
             request(ctx, "GET", "/whoami", bootstrap_identity(ctx))
  end

  test "a quarantined device is refused by the policies", ctx do
    identity = enroll!(ctx)
    assert {200, _} = request(ctx, "GET", "/whoami", identity)

    device = Ash.get!(SootCore.Device, ctx.device.id, authorize?: false)
    {:ok, _} = SootCore.Device.quarantine(device, authorize?: false)

    assert {403, %{"error" => "forbidden"}} = request(ctx, "GET", "/whoami", identity)
  end

  test "a revoked operational certificate is refused by the mTLS plug", ctx do
    {_key, certificate_pem} = identity = enroll!(ctx)

    fingerprint = certificate_pem |> X509.Certificate.from_pem!() |> AshPki.PKI.fingerprint()
    {:ok, row} = AshPki.Certificate.get_by_fingerprint(fingerprint, authorize?: false)
    {:ok, _} = AshPki.Certificate.revoke(row, %{reason: :key_compromise}, authorize?: false)

    assert {403, %{"error" => "mtls_failed"}} = request(ctx, "GET", "/whoami", identity)
  end

  test "a certificate of this PKI that belongs to no device is not an actor", ctx do
    key = X509.PrivateKey.new_ec(:secp256r1)
    csr_pem = key |> X509.CSR.new("/CN=not-a-device") |> X509.CSR.to_pem()

    {:ok, stray} =
      AshPki.Certificate.issue(ctx.intermediate.id, csr_pem, %{template: :client},
        authorize?: false
      )

    assert {403, %{"error" => "device_actor_unresolved"}} =
             request(ctx, "GET", "/whoami", {key, stray.certificate_pem})
  end

  test "a certificate from a foreign CA is refused, even claiming the device's name", ctx do
    foreign_ca_key = X509.PrivateKey.new_ec(:secp256r1)

    foreign_ca =
      X509.Certificate.self_signed(foreign_ca_key, "/CN=acme root", template: :root_ca)

    key = X509.PrivateKey.new_ec(:secp256r1)

    forged =
      key
      |> X509.PublicKey.derive()
      |> X509.Certificate.new("/CN=#{ctx.device.serial}", foreign_ca, foreign_ca_key)
      |> X509.Certificate.to_pem()

    assert {403, %{"error" => "mtls_failed"}} = request(ctx, "GET", "/whoami", {key, forged})

    assert {403, %{"error" => "mtls_failed"}} =
             request(ctx, "POST", "/enroll", {key, forged}, %{
               "token" => ctx.plaintext_token,
               "csr_pem" => elem(new_identity(ctx), 1)
             })
  end

  test "no client certificate, no actor", ctx do
    assert {403, %{"error" => "mtls_failed"}} = request(ctx, "GET", "/whoami", nil)
  end

  test "someone else's certificate without its private key does not get through TLS", ctx do
    {_key, certificate_pem} = enroll!(ctx)
    wrong_key = X509.PrivateKey.new_ec(:secp256r1)

    result =
      try do
        request(ctx, "GET", "/whoami", {wrong_key, certificate_pem})
      rescue
        error -> {:tls_failure, error}
      end

    assert {:tls_failure, _} = result
  end
end
