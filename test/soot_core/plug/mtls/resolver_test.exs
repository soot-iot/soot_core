defmodule SootCore.Plug.MTLS.ResolverTest do
  use ExUnit.Case, async: false
  import Plug.Test

  alias SootCore.Plug.MTLS.Resolver
  alias SootCore.Test.Factories
  alias SootCore.Test.MTLS, as: TestMTLS

  setup do
    Factories.reset_ets!()
    ctx = Factories.fresh_tenant!("acme")
    serial = "ACME-EU-WIDGET-0001-000001"
    bootstrap = Factories.bootstrapped_device!(ctx, serial)
    {:ok, Map.merge(ctx, bootstrap)}
  end

  defp run(conn_pem, opts \\ []) do
    conn(:get, "/")
    |> TestMTLS.authenticate(conn_pem, require_known_certificate: true)
    |> Resolver.call(Resolver.init(opts))
  end

  test "resolves the bootstrap certificate to the matching device", ctx do
    conn = run(ctx.bootstrap_certificate.certificate_pem)

    refute conn.halted
    assert %SootCore.Device{} = conn.assigns.actor
    assert conn.assigns.actor.id == ctx.device.id
    assert conn.assigns.soot_core_device.id == ctx.device.id
  end

  test "resolves the operational certificate after enrollment", ctx do
    {:ok, op_cert} =
      AshPki.Certificate.issue(
        ctx.intermediate.id,
        op_csr_pem(),
        %{template: :client, validity_days: 90},
        authorize?: false
      )

    {:ok, _} = SootCore.Device.enroll(ctx.device, op_cert.id, authorize?: false)
    conn = run(op_cert.certificate_pem)

    refute conn.halted
    assert conn.assigns.actor.id == ctx.device.id
  end

  describe "last_seen_at" do
    defp stored(device), do: Ash.get!(SootCore.Device, device.id, authorize?: false)

    test "resolving a device stamps it, and the assigned actor carries the stamp", ctx do
      assert is_nil(stored(ctx.device).last_seen_at)
      before = DateTime.utc_now()

      conn = run(ctx.bootstrap_certificate.certificate_pem)

      assert %DateTime{} = seen = stored(ctx.device).last_seen_at
      assert DateTime.compare(seen, before) in [:gt, :eq]
      assert conn.assigns.actor.last_seen_at == seen
      assert conn.assigns.actor.tenant.status == :active
    end

    test "a device seen within the interval is not written again", ctx do
      run(ctx.bootstrap_certificate.certificate_pem)
      first = stored(ctx.device)

      run(ctx.bootstrap_certificate.certificate_pem)
      run(ctx.bootstrap_certificate.certificate_pem, touch_after: 3600)

      assert stored(ctx.device).last_seen_at == first.last_seen_at
      assert stored(ctx.device).updated_at == first.updated_at
    end

    test "a stamp older than the interval is renewed", ctx do
      old = DateTime.add(DateTime.utc_now(), -120, :second)
      Ash.Seed.update!(ctx.device, %{last_seen_at: old})

      run(ctx.bootstrap_certificate.certificate_pem)

      assert DateTime.compare(stored(ctx.device).last_seen_at, old) == :gt
    end

    test "touch_after: 0 stamps on every request, false never", ctx do
      run(ctx.bootstrap_certificate.certificate_pem, touch_after: false)
      assert is_nil(stored(ctx.device).last_seen_at)

      run(ctx.bootstrap_certificate.certificate_pem, touch_after: 0)
      first = stored(ctx.device).last_seen_at
      Process.sleep(5)
      run(ctx.bootstrap_certificate.certificate_pem, touch_after: 0)
      assert DateTime.compare(stored(ctx.device).last_seen_at, first) == :gt
    end

    test "a certificate that resolves to no device stamps nothing", ctx do
      {:ok, _} = SootCore.Device.quarantine(ctx.device, authorize?: false)
      conn = run(ctx.bootstrap_certificate.certificate_pem)

      assert conn.halted
      assert is_nil(stored(ctx.device).last_seen_at)
    end
  end

  describe "tenant status" do
    setup ctx do
      {:ok, op_cert} =
        AshPki.Certificate.issue(
          ctx.intermediate.id,
          op_csr_pem(),
          %{template: :client, validity_days: 90},
          authorize?: false
        )

      {:ok, _} = SootCore.Device.enroll(ctx.device, op_cert.id, authorize?: false)
      {:ok, op_cert: op_cert}
    end

    test "a suspended tenant's devices stop resolving, and resolve again once reactivated",
         ctx do
      admin = SootCore.Actors.admin(ctx.tenant.id)
      assert run(ctx.op_cert.certificate_pem).assigns.actor.id == ctx.device.id

      {:ok, suspended} = SootCore.Tenant.suspend(ctx.tenant, actor: admin)

      conn = run(ctx.op_cert.certificate_pem)
      assert conn.halted
      assert conn.status == 403
      body = Jason.decode!(conn.resp_body)
      assert body["error"] == "device_actor_unresolved"
      assert body["reason"] =~ "tenant_not_active"
      refute Map.has_key?(conn.assigns, :actor)

      conn = run(ctx.op_cert.certificate_pem, require_device: :assign_only)
      refute conn.halted
      refute Map.has_key?(conn.assigns, :actor)
      refute Map.has_key?(conn.assigns, :soot_core_device)

      {:ok, _} = SootCore.Tenant.reactivate(suspended, actor: admin)
      assert run(ctx.op_cert.certificate_pem).assigns.actor.id == ctx.device.id
    end

    test "an archived tenant's devices do not resolve", ctx do
      {:ok, _} = SootCore.Tenant.archive(ctx.tenant, actor: SootCore.Actors.admin(ctx.tenant.id))

      conn = run(ctx.op_cert.certificate_pem)
      assert conn.halted
      assert conn.status == 403
    end

    test "another tenant's suspension does not affect this one", ctx do
      %{tenant: other} = Factories.fresh_tenant!("globex")
      {:ok, _} = SootCore.Tenant.suspend(other, authorize?: false)

      assert run(ctx.op_cert.certificate_pem).assigns.actor.id == ctx.device.id
    end
  end

  test "halts with 403 when the cert matches no device", ctx do
    # Issue a fresh cert that no device row references.
    {:ok, stray} =
      AshPki.Certificate.issue(
        ctx.intermediate.id,
        op_csr_pem(),
        %{template: :client, validity_days: 90},
        authorize?: false
      )

    conn = run(stray.certificate_pem)

    assert conn.halted
    assert conn.status == 403

    body = Jason.decode!(conn.resp_body)
    assert body["error"] == "device_actor_unresolved"
  end

  test ":assign_only mode leaves the conn unhalted with no :actor assign", ctx do
    {:ok, stray} =
      AshPki.Certificate.issue(
        ctx.intermediate.id,
        op_csr_pem(),
        %{template: :client, validity_days: 90},
        authorize?: false
      )

    conn = run(stray.certificate_pem, require_device: :assign_only)

    refute conn.halted
    refute Map.has_key?(conn.assigns, :actor)
  end

  test "uses the configured device module when :device is supplied", ctx do
    conn = run(ctx.bootstrap_certificate.certificate_pem, device: SootCore.Device)
    refute conn.halted
    assert conn.assigns.actor.id == ctx.device.id
  end

  defp op_csr_pem do
    priv = X509.PrivateKey.new_ec(:secp256r1)
    csr = X509.CSR.new(priv, "/CN=op-cert-test")
    X509.CSR.to_pem(csr)
  end
end
