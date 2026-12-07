defmodule SootCore.Plug.EnrollTest do
  use ExUnit.Case, async: false

  @moduletag capture_log: true
  import Plug.Test
  import Plug.Conn

  alias SootCore.Test.Factories
  alias SootCore.Test.MTLS, as: TestMTLS

  setup do
    Factories.reset_ets!()
    ctx = Factories.fresh_tenant!("acme")
    serial = "ACME-EU-WIDGET-0001-000001"
    bootstrap = Factories.bootstrapped_device!(ctx, serial)
    {:ok, Map.merge(ctx, bootstrap)}
  end

  defp run_enroll(bootstrap_cert, body) do
    pem = bootstrap_cert.certificate_pem

    conn(:post, "/enroll", Jason.encode!(body))
    |> put_req_header("content-type", "application/json")
    |> TestMTLS.authenticate(pem, require_known_certificate: true)
    |> SootCore.Plug.Enroll.call([])
  end

  defp issue_csr_pem do
    priv = X509.PrivateKey.new_ec(:secp256r1)
    csr = X509.CSR.new(priv, "/CN=device-operational")
    {priv, X509.CSR.to_pem(csr)}
  end

  test "happy path: token + CSR yields operational cert and transitions device", ctx do
    {_priv, csr_pem} = issue_csr_pem()

    conn =
      run_enroll(ctx.bootstrap_certificate, %{
        "token" => ctx.plaintext_token,
        "csr_pem" => csr_pem
      })

    assert conn.status == 200
    body = Jason.decode!(conn.resp_body)
    assert body["state"] == "operational"
    assert String.starts_with?(body["certificate_pem"], "-----BEGIN CERTIFICATE-----")

    # chain_pem must contain *both* the leaf and the intermediate, in that order.
    chain = body["chain_pem"]
    cert_blocks = Regex.scan(~r/-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----/s, chain)
    assert length(cert_blocks) == 2

    {:ok, leaf_cert} = X509.Certificate.from_pem(body["certificate_pem"])
    {:ok, root_cert} = X509.Certificate.from_pem(ctx.root.certificate_pem)
    {:ok, inter_cert} = X509.Certificate.from_pem(ctx.intermediate.certificate_pem)

    der_chain = [
      X509.Certificate.to_der(inter_cert),
      X509.Certificate.to_der(leaf_cert)
    ]

    assert {:ok, _} =
             :public_key.pkix_path_validation(X509.Certificate.to_der(root_cert), der_chain, [])

    {:ok, device} = Ash.get(SootCore.Device, ctx.device.id, authorize?: false)
    assert device.state == :operational
    refute is_nil(device.operational_certificate_id)

    {:ok, et} = Ash.get(SootCore.EnrollmentToken, ctx.enrollment_token.id, authorize?: false)
    refute is_nil(et.used_at)
  end

  test "the response identifies the device: id, tenant, serial, identity URI", ctx do
    {_priv, csr_pem} = issue_csr_pem()

    conn =
      run_enroll(ctx.bootstrap_certificate, %{
        "token" => ctx.plaintext_token,
        "csr_pem" => csr_pem
      })

    assert conn.status == 200
    body = Jason.decode!(conn.resp_body)

    assert body["device_id"] == ctx.device.id
    assert body["tenant_id"] == ctx.tenant.id
    assert body["serial"] == ctx.device.serial

    assert body["identity_uri"] ==
             "urn:soot:tenant:#{ctx.tenant.id}:device:#{ctx.device.id}"

    assert SootCore.Plug.Enroll.parse_identity_uri(body["identity_uri"]) ==
             {:ok, %{tenant_id: ctx.tenant.id, device_id: ctx.device.id}}

    assert String.starts_with?(body["chain_pem"], body["certificate_pem"])
  end

  test "the operational certificate carries the identity URI as its only SAN, whatever the CSR asks for",
       ctx do
    forged = SootCore.Plug.Enroll.identity_uri(Ash.UUID.generate(), Ash.UUID.generate())
    priv = X509.PrivateKey.new_ec(:secp256r1)

    csr =
      X509.CSR.new(priv, "/CN=device-operational",
        extension_request: [
          X509.Certificate.Extension.subject_alt_name([
            {:uniformResourceIdentifier, to_charlist(forged)}
          ])
        ]
      )

    conn =
      run_enroll(ctx.bootstrap_certificate, %{
        "token" => ctx.plaintext_token,
        "csr_pem" => X509.CSR.to_pem(csr)
      })

    assert conn.status == 200
    body = Jason.decode!(conn.resp_body)
    {:ok, leaf} = X509.Certificate.from_pem(body["certificate_pem"])

    assert AshPki.PKI.subject_alt_names(leaf) == [
             {:uniformResourceIdentifier, to_charlist(body["identity_uri"])}
           ]

    # The resolver still finds the device from the certificate row.
    {:ok, device} = Ash.get(SootCore.Device, ctx.device.id, authorize?: false)

    {:ok, cert} =
      Ash.get(AshPki.Certificate, device.operational_certificate_id, authorize?: false)

    assert cert.certificate_pem == body["certificate_pem"]
  end

  test "the operational certificate's subject is /O=<tenant>/CN=<device>, whatever the CSR asks for",
       ctx do
    other = Factories.bootstrapped_device!(ctx, "ACME-EU-WIDGET-0001-000002")
    priv = X509.PrivateKey.new_ec(:secp256r1)
    # A device asking for another device's name.
    csr = X509.CSR.new(priv, "/O=#{Ash.UUID.generate()}/CN=#{other.device.id}")

    conn =
      run_enroll(ctx.bootstrap_certificate, %{
        "token" => ctx.plaintext_token,
        "csr_pem" => X509.CSR.to_pem(csr)
      })

    assert conn.status == 200
    body = Jason.decode!(conn.resp_body)
    {:ok, leaf} = X509.Certificate.from_pem(body["certificate_pem"])
    subject = X509.Certificate.subject(leaf)

    assert X509.RDNSequence.to_string(subject) == "/O=#{ctx.tenant.id}/CN=#{ctx.device.id}"
    assert X509.RDNSequence.get_attr(subject, :commonName) == [ctx.device.id]
    assert X509.RDNSequence.get_attr(subject, :organizationName) == [ctx.tenant.id]
    assert ctx.device.id == String.downcase(ctx.device.id)
    assert X509.Certificate.public_key(leaf) == X509.PublicKey.derive(priv)

    {:ok, device} = Ash.get(SootCore.Device, ctx.device.id, authorize?: false)

    {:ok, cert} =
      Ash.get(AshPki.Certificate, device.operational_certificate_id, authorize?: false)

    assert cert.subject_dn == SootCore.BrokerAuth.subject(ctx.tenant.id, ctx.device.id)

    assert SootCore.BrokerAuth.parse_subject(cert.subject_dn) ==
             {:ok, %{tenant_id: ctx.tenant.id, device_id: ctx.device.id}}
  end

  test "a body already parsed by Plug.Parsers (Phoenix endpoint) is accepted", ctx do
    {_priv, csr_pem} = issue_csr_pem()
    body = Jason.encode!(%{"token" => ctx.plaintext_token, "csr_pem" => csr_pem})

    conn =
      conn(:post, "/enroll", body)
      |> put_req_header("content-type", "application/json")
      |> Plug.Parsers.call(Plug.Parsers.init(parsers: [:json], json_decoder: Jason))
      |> TestMTLS.authenticate(ctx.bootstrap_certificate.certificate_pem)
      |> SootCore.Plug.Enroll.call([])

    assert conn.status == 200
    assert Jason.decode!(conn.resp_body)["state"] == "operational"
  end

  test "a parsed JSON body that is not an object is 400", ctx do
    conn =
      conn(:post, "/enroll", "[1]")
      |> put_req_header("content-type", "application/json")
      |> Plug.Parsers.call(Plug.Parsers.init(parsers: [:json], json_decoder: Jason))
      |> TestMTLS.authenticate(ctx.bootstrap_certificate.certificate_pem)
      |> SootCore.Plug.Enroll.call([])

    assert conn.status == 400
    assert Jason.decode!(conn.resp_body)["error"] == "invalid_body"
  end

  test "parse_identity_uri/1 refuses anything else" do
    assert SootCore.Plug.Enroll.parse_identity_uri("urn:soot:tenant::device:x") == :error
    assert SootCore.Plug.Enroll.parse_identity_uri("urn:soot:tenant:a") == :error
    assert SootCore.Plug.Enroll.parse_identity_uri("https://example.com") == :error
  end

  test "token replay is rejected", ctx do
    {_priv, csr_pem} = issue_csr_pem()

    body = %{"token" => ctx.plaintext_token, "csr_pem" => csr_pem}
    assert run_enroll(ctx.bootstrap_certificate, body).status == 200

    second = run_enroll(ctx.bootstrap_certificate, body)
    assert second.status == 403
    assert Jason.decode!(second.resp_body)["error"] == "invalid_token"
  end

  test "a device that is not bootstrapped is rejected before a cert is issued", ctx do
    {:ok, _} = SootCore.Device.quarantine(ctx.device, authorize?: false)
    {:ok, before} = Ash.read(AshPki.Certificate, authorize?: false)
    {_priv, csr_pem} = issue_csr_pem()

    conn =
      run_enroll(ctx.bootstrap_certificate, %{
        "token" => ctx.plaintext_token,
        "csr_pem" => csr_pem
      })

    assert conn.status == 409
    assert Jason.decode!(conn.resp_body)["error"] == "transition_failed"

    {:ok, after_enroll} = Ash.read(AshPki.Certificate, authorize?: false)
    assert length(after_enroll) == length(before)
  end

  test "an oversized body → 413", ctx do
    conn =
      run_enroll(ctx.bootstrap_certificate, %{
        "token" => ctx.plaintext_token,
        "csr_pem" => String.duplicate("a", 70_000)
      })

    assert conn.status == 413
    assert Jason.decode!(conn.resp_body)["error"] == "body_too_large"
  end

  test "token bound to another device is rejected", ctx do
    other_serial = "ACME-EU-WIDGET-0001-000002"

    other =
      Factories.bootstrapped_device!(
        %{tenant: ctx.tenant, intermediate: ctx.intermediate},
        other_serial
      )

    {_priv, csr_pem} = issue_csr_pem()

    conn =
      run_enroll(ctx.bootstrap_certificate, %{
        "token" => other.plaintext_token,
        "csr_pem" => csr_pem
      })

    assert conn.status == 403
    assert Jason.decode!(conn.resp_body)["error"] == "token_device_mismatch"
  end

  test "missing fields → 400", ctx do
    conn = run_enroll(ctx.bootstrap_certificate, %{"token" => ctx.plaintext_token})
    assert conn.status == 400
    assert Jason.decode!(conn.resp_body)["error"] == "missing_fields"
  end

  test "a CSR that is not PEM, or whose signature does not verify → 400, token not spent",
       ctx do
    conn =
      run_enroll(ctx.bootstrap_certificate, %{
        "token" => ctx.plaintext_token,
        "csr_pem" => "not a csr"
      })

    assert conn.status == 400
    assert Jason.decode!(conn.resp_body)["error"] == "invalid_csr"

    # A CSR carrying someone else's public key: the self-signature fails.
    {_priv, csr_pem} = issue_csr_pem()
    other_public = X509.PrivateKey.new_ec(:secp256r1) |> X509.PublicKey.derive()

    forged =
      csr_pem
      |> X509.CSR.from_pem!()
      |> put_in(
        [
          Access.elem(1),
          Access.elem(3)
        ],
        X509.PublicKey.wrap(other_public, :CertificationRequestInfo_subjectPKInfo)
      )
      |> X509.CSR.to_pem()

    conn =
      run_enroll(ctx.bootstrap_certificate, %{"token" => ctx.plaintext_token, "csr_pem" => forged})

    assert conn.status == 400
    assert Jason.decode!(conn.resp_body)["error"] == "invalid_csr"

    {:ok, et} = Ash.get(SootCore.EnrollmentToken, ctx.enrollment_token.id, authorize?: false)
    assert is_nil(et.used_at)
    {:ok, certs} = Ash.read(AshPki.Certificate, authorize?: false)
    assert length(certs) == 1
  end

  test "a server-side failure does not describe itself to the device", ctx do
    {_priv, csr_pem} = issue_csr_pem()
    pem = ctx.bootstrap_certificate.certificate_pem

    authenticated =
      conn(
        :post,
        "/enroll",
        Jason.encode!(%{"token" => ctx.plaintext_token, "csr_pem" => csr_pem})
      )
      |> put_req_header("content-type", "application/json")
      |> TestMTLS.authenticate(pem, require_known_certificate: true)

    refute authenticated.halted

    # The tenant's issuing CA disappears before the certificate is issued.
    :ok = Ash.destroy(ctx.intermediate, authorize?: false)

    conn = SootCore.Plug.Enroll.call(authenticated, [])

    assert conn.status == 500
    assert Jason.decode!(conn.resp_body) == %{"error" => "issuance_failed"}

    {:ok, et} = Ash.get(SootCore.EnrollmentToken, ctx.enrollment_token.id, authorize?: false)
    assert is_nil(et.used_at)
    {:ok, device} = Ash.get(SootCore.Device, ctx.device.id, authorize?: false)
    assert device.state == :bootstrapped
  end

  test "non-POST → 405", ctx do
    conn =
      conn(:get, "/enroll")
      |> TestMTLS.authenticate(ctx.bootstrap_certificate.certificate_pem,
        require_known_certificate: true
      )
      |> SootCore.Plug.Enroll.call([])

    assert conn.status == 405
    assert Jason.decode!(conn.resp_body)["error"] == "method_not_allowed"
  end

  test "missing mTLS actor → 401" do
    conn =
      conn(:post, "/enroll", Jason.encode!(%{"token" => "x", "csr_pem" => "x"}))
      |> put_req_header("content-type", "application/json")
      |> SootCore.Plug.Enroll.call([])

    assert conn.status == 401
    assert Jason.decode!(conn.resp_body)["error"] == "mtls_required"
  end

  test "invalid JSON body → 400", ctx do
    pem = ctx.bootstrap_certificate.certificate_pem

    conn =
      conn(:post, "/enroll", "{not json")
      |> put_req_header("content-type", "application/json")
      |> TestMTLS.authenticate(pem, require_known_certificate: true)
      |> SootCore.Plug.Enroll.call([])

    assert conn.status == 400
    assert Jason.decode!(conn.resp_body)["error"] == "invalid_body"
  end

  test "unknown / expired token → 403", ctx do
    {_priv, csr_pem} = issue_csr_pem()

    conn =
      run_enroll(ctx.bootstrap_certificate, %{
        "token" => "totally-bogus-token-string",
        "csr_pem" => csr_pem
      })

    assert conn.status == 403
    assert Jason.decode!(conn.resp_body)["error"] == "invalid_token"
  end

  test "tenant without an issuing CA → 500", ctx do
    # Mint a token + bootstrap a device under a tenant that has no
    # issuing_ca_id, but reuse the existing bootstrap cert (still on
    # file in AshPki) so MTLS passes and the enrollment plug reaches
    # the tenant resolution step.
    {:ok, broken_tenant} = SootCore.Tenant.create("broken", "Broken Tenant", authorize?: false)

    {:ok, broken_device} =
      SootCore.Device.create_unprovisioned(broken_tenant.id, "BROKEN-1", authorize?: false)

    {:ok, broken_device} =
      SootCore.Device.bootstrap(broken_device, ctx.bootstrap_certificate.id, authorize?: false)

    {:ok, _et, plaintext} = Factories.mint_token(broken_tenant.id, broken_device.id)

    {_priv, csr_pem} = issue_csr_pem()

    conn =
      run_enroll(ctx.bootstrap_certificate, %{
        "token" => plaintext,
        "csr_pem" => csr_pem
      })

    assert conn.status == 500
    assert Jason.decode!(conn.resp_body)["error"] == "tenant_misconfigured"
  end

  test "suspended tenant → 403", ctx do
    {:ok, _} = SootCore.Tenant.suspend(ctx.tenant, authorize?: false)

    {_priv, csr_pem} = issue_csr_pem()

    conn =
      run_enroll(ctx.bootstrap_certificate, %{
        "token" => ctx.plaintext_token,
        "csr_pem" => csr_pem
      })

    assert conn.status == 403
    assert Jason.decode!(conn.resp_body)["error"] == "tenant_inactive"
  end

  test "bootstrap cert chain-valid but not on file → 401", ctx do
    # Wipe every issued cert but keep the CAs, the device, and the token.
    # Now MTLS chain-validates (CAs still trusted), the actor is built
    # with certificate_id: nil (require_known_certificate: false), and the
    # plug rejects at the load_device step because no row links the cert
    # to a device.
    bootstrap_pem = ctx.bootstrap_certificate.certificate_pem
    :ets.delete_all_objects(AshPki.Certificate)

    {_priv, csr_pem} = issue_csr_pem()

    conn =
      conn(
        :post,
        "/enroll",
        Jason.encode!(%{"token" => ctx.plaintext_token, "csr_pem" => csr_pem})
      )
      |> put_req_header("content-type", "application/json")
      |> TestMTLS.authenticate(bootstrap_pem, require_known_certificate: false)
      |> SootCore.Plug.Enroll.call([])

    assert conn.status == 401
    assert Jason.decode!(conn.resp_body)["error"] == "unknown_cert"
  end
end
