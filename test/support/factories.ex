defmodule SootCore.Test.Factories do
  @moduledoc false

  def reset_ets! do
    for resource <- [
          SootCore.Tenant,
          SootCore.SerialScheme,
          SootCore.ProductionBatch,
          SootCore.Device,
          SootCore.DeviceShadow,
          SootCore.EnrollmentToken,
          AshPki.Certificate,
          AshPki.CertificateAuthority,
          AshPki.RevocationList,
          AshPki.EnrollmentToken,
          SootCore.Test.Plain.EnrollmentToken,
          SootCore.Test.Plain.Device,
          SootCore.Test.Plain.Certificate,
          SootCore.Test.Tx.EnrollmentToken,
          SootCore.Test.Tx.Device,
          SootCore.Test.Tx.Certificate
        ] do
      try do
        :ets.delete_all_objects(resource)
      rescue
        _ -> :ok
      end
    end
  end

  # Factories use `authorize?: false` for setup. Allowed in
  # `test/support/` by the `AshPki.Credo.NoAuthorizeFalse` check; mirrors upstream
  # Ash test convention.

  def fresh_tenant!(slug \\ "acme") do
    {:ok, root} =
      AshPki.CertificateAuthority.create_root(
        "root-#{slug}",
        "/CN=#{slug} root",
        %{validity_days: 365},
        authorize?: false
      )

    {:ok, intermediate} =
      AshPki.CertificateAuthority.create_intermediate(
        "int-#{slug}",
        root.id,
        "/CN=#{slug} intermediate",
        %{validity_days: 180},
        authorize?: false
      )

    {:ok, tenant} =
      SootCore.Tenant.create(
        slug,
        "#{slug |> String.capitalize()} Inc",
        %{issuing_ca_id: intermediate.id},
        authorize?: false
      )

    %{tenant: tenant, root: root, intermediate: intermediate}
  end

  def fresh_scheme!(tenant_id, opts \\ []) do
    name = Keyword.get(opts, :name, "scheme-#{System.unique_integer([:positive])}")
    prefix = Keyword.get(opts, :prefix, "ACME-EU-WIDGET")

    {:ok, scheme} =
      SootCore.SerialScheme.create(
        tenant_id,
        name,
        prefix,
        %{check_digit: Keyword.get(opts, :check_digit, :none)},
        authorize?: false
      )

    scheme
  end

  def fresh_batch!(tenant_id, scheme_id, opts \\ []) do
    code = Keyword.get(opts, :code, "B-#{System.unique_integer([:positive])}")

    {:ok, batch} =
      SootCore.ProductionBatch.create(tenant_id, scheme_id, code, authorize?: false)

    batch
  end

  @doc """
  Issue a bootstrap cert from the tenant's intermediate, persist the
  certificate row, and bootstrap a fresh device against it. Uses the
  configured device, token and certificate resources.
  Returns `{device, bootstrap_private_key, plaintext_token}`.
  """
  def bootstrapped_device!(ctx, serial) do
    %{tenant: tenant, intermediate: intermediate} = ctx

    bootstrap_priv = X509.PrivateKey.new_ec(:secp256r1)
    csr = X509.CSR.new(bootstrap_priv, "/CN=#{serial}")
    csr_pem = X509.CSR.to_pem(csr)

    {:ok, bootstrap_cert} =
      AshPki.certificate().issue(
        intermediate.id,
        csr_pem,
        %{template: :client, validity_days: 1},
        authorize?: false
      )

    {:ok, device} =
      SootCore.device().create_unprovisioned(tenant.id, serial, authorize?: false)

    {:ok, device} = SootCore.device().bootstrap(device, bootstrap_cert.id, authorize?: false)

    {:ok, et, plaintext} = mint_token(tenant.id, device.id)

    %{
      device: device,
      bootstrap_private_key: bootstrap_priv,
      bootstrap_certificate: bootstrap_cert,
      enrollment_token: et,
      plaintext_token: plaintext
    }
  end

  @doc """
  Enroll a device made by `bootstrapped_device!/2` through
  `SootCore.Plug.Enroll`, with a CSR whose subject is `csr_subject`.
  Returns `{device, operational_private_key, enroll_response_body}`.
  """
  def enroll!(bootstrapped, csr_subject \\ "/CN=whatever-the-device-wrote") do
    key = X509.PrivateKey.new_ec(:secp256r1)
    csr_pem = key |> X509.CSR.new(csr_subject) |> X509.CSR.to_pem()
    body = %{"token" => bootstrapped.plaintext_token, "csr_pem" => csr_pem}

    conn =
      Plug.Test.conn(:post, "/enroll", Jason.encode!(body))
      |> SootCore.Test.MTLS.authenticate(bootstrapped.bootstrap_certificate.certificate_pem)
      |> SootCore.Plug.Enroll.call([])

    200 = conn.status
    {:ok, device} = Ash.get(SootCore.device(), bootstrapped.device.id, authorize?: false)
    {device, key, Jason.decode!(conn.resp_body)}
  end

  def mint_token(tenant_id, device_id, valid_for_seconds \\ 600) do
    valid_until = DateTime.utc_now() |> DateTime.add(valid_for_seconds, :second)

    {:ok, et} =
      SootCore.enrollment_token().mint(tenant_id, device_id, valid_until, authorize?: false)

    plaintext = et.__metadata__[:plaintext_token]
    {:ok, et, plaintext}
  end
end
