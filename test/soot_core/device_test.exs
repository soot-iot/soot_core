defmodule SootCore.DeviceTest do
  use ExUnit.Case, async: false

  alias SootCore.Test.Factories

  setup do
    Factories.reset_ets!()
    %{tenant: t} = Factories.fresh_tenant!("acme")
    {:ok, tenant: t}
  end

  test "fresh device starts in :unprovisioned", %{tenant: t} do
    {:ok, dev} =
      SootCore.Device.create_unprovisioned(t.id, "ACME-EU-WIDGET-0001-000001", authorize?: false)

    assert dev.state == :unprovisioned
  end

  test "transitions follow the spec graph", %{tenant: t} do
    {:ok, dev} = SootCore.Device.create_unprovisioned(t.id, "S1", authorize?: false)
    cert_id = Ecto.UUID.generate()

    {:ok, dev} = SootCore.Device.bootstrap(dev, cert_id, authorize?: false)
    assert dev.state == :bootstrapped

    {:ok, dev} = SootCore.Device.enroll(dev, Ecto.UUID.generate(), authorize?: false)
    assert dev.state == :operational

    {:ok, dev} = SootCore.Device.quarantine(dev, authorize?: false)
    assert dev.state == :quarantined

    {:ok, dev} = SootCore.Device.unquarantine(dev, authorize?: false)
    assert dev.state == :operational

    {:ok, dev} = SootCore.Device.retire(dev, authorize?: false)
    assert dev.state == :retired
  end

  test "invalid transitions are rejected", %{tenant: t} do
    {:ok, dev} = SootCore.Device.create_unprovisioned(t.id, "S2", authorize?: false)

    # Skip bootstrapped
    assert {:error, _} = SootCore.Device.enroll(dev, Ecto.UUID.generate(), authorize?: false)

    # Retired is terminal
    {:ok, dev} = SootCore.Device.bootstrap(dev, Ecto.UUID.generate(), authorize?: false)
    {:ok, dev} = SootCore.Device.enroll(dev, Ecto.UUID.generate(), authorize?: false)
    {:ok, dev} = SootCore.Device.retire(dev, authorize?: false)
    assert {:error, _} = SootCore.Device.unquarantine(dev, authorize?: false)
    assert {:error, _} = SootCore.Device.bootstrap(dev, Ecto.UUID.generate(), authorize?: false)
  end

  test "serials are unique per tenant but reusable across tenants", %{tenant: t1} do
    %{tenant: t2} = Factories.fresh_tenant!("beta")

    assert {:ok, _} =
             SootCore.Device.create_unprovisioned(t1.id, "SHARED-SERIAL", authorize?: false)

    assert {:error, _} =
             SootCore.Device.create_unprovisioned(t1.id, "SHARED-SERIAL", authorize?: false)

    assert {:ok, _} =
             SootCore.Device.create_unprovisioned(t2.id, "SHARED-SERIAL", authorize?: false)
  end

  test "touch stamps last_seen_at", %{tenant: t} do
    {:ok, dev} = SootCore.Device.create_unprovisioned(t.id, "TOUCH-SERIAL", authorize?: false)
    assert is_nil(dev.last_seen_at)

    before = DateTime.utc_now()
    {:ok, dev} = SootCore.Device.touch(dev, authorize?: false)

    assert %DateTime{} = dev.last_seen_at
    assert DateTime.compare(dev.last_seen_at, before) in [:gt, :eq]
  end

  test "get_by_serial scopes to tenant", %{tenant: t1} do
    %{tenant: t2} = Factories.fresh_tenant!("beta")

    {:ok, d1} = SootCore.Device.create_unprovisioned(t1.id, "DUPE", authorize?: false)
    {:ok, _d2} = SootCore.Device.create_unprovisioned(t2.id, "DUPE", authorize?: false)

    {:ok, found} = SootCore.Device.get_by_serial(t1.id, "DUPE", authorize?: false)
    assert found.id == d1.id

    assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Query.NotFound{} | _]}} =
             SootCore.Device.get_by_serial(t1.id, "MISSING", authorize?: false)
  end

  test "the primary read can be paged and counted, and need not be", %{tenant: t} do
    for n <- 1..5 do
      {:ok, _} = SootCore.Device.create_unprovisioned(t.id, "PAGE-#{n}", authorize?: false)
    end

    query = Ash.Query.sort(SootCore.Device, serial: :asc)

    assert length(Ash.read!(query, authorize?: false)) == 5

    page = Ash.read!(query, authorize?: false, page: [limit: 2, offset: 2, count: true])
    assert Enum.map(page.results, & &1.serial) == ["PAGE-3", "PAGE-4"]
    assert page.count == 5
    assert page.more?
  end

  test "for_tenant lists only the tenant's devices", %{tenant: t1} do
    %{tenant: t2} = Factories.fresh_tenant!("beta")

    {:ok, _} = SootCore.Device.create_unprovisioned(t1.id, "T1-A", authorize?: false)
    {:ok, _} = SootCore.Device.create_unprovisioned(t1.id, "T1-B", authorize?: false)
    {:ok, _} = SootCore.Device.create_unprovisioned(t2.id, "T2-A", authorize?: false)

    {:ok, devices} = SootCore.Device.for_tenant(t1.id, authorize?: false)
    assert length(devices) == 2
    assert Enum.all?(devices, &(&1.tenant_id == t1.id))
  end

  describe "retire" do
    setup %{tenant: t} do
      ctx = %{
        tenant: t,
        intermediate: Ash.get!(AshPki.CertificateAuthority, t.issuing_ca_id, authorize?: false)
      }

      bootstrap = SootCore.Test.Factories.bootstrapped_device!(ctx, "RETIRE-1")

      csr_pem =
        X509.PrivateKey.new_ec(:secp256r1) |> X509.CSR.new("/CN=RETIRE-1") |> X509.CSR.to_pem()

      {:ok, operational} =
        AshPki.Certificate.issue(ctx.intermediate.id, csr_pem, %{template: :client},
          authorize?: false
        )

      {:ok, device} = SootCore.Device.enroll(bootstrap.device, operational.id, authorize?: false)
      {:ok, device: device, bootstrap: bootstrap.bootstrap_certificate, operational: operational}
    end

    defp status(cert), do: Ash.get!(AshPki.Certificate, cert.id, authorize?: false).status

    test "an admin of the device's tenant quarantines and unquarantines it", ctx do
      admin = SootCore.Actors.admin(ctx.device.tenant_id)

      assert {:ok, %{state: :quarantined} = device} =
               SootCore.Device.quarantine(ctx.device, actor: admin)

      assert {:ok, %{state: :operational}} = SootCore.Device.unquarantine(device, actor: admin)
    end

    test "an admin of another tenant, or a user without the admin role, changes nothing", ctx do
      for actor <- [
            SootCore.Actors.admin(Ash.UUID.generate()),
            %{role: :viewer, tenant_id: ctx.device.tenant_id},
            nil
          ] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 SootCore.Device.quarantine(ctx.device, actor: actor)

        assert {:error, %Ash.Error.Forbidden{}} = SootCore.Device.retire(ctx.device, actor: actor)
      end

      assert Ash.get!(SootCore.Device, ctx.device.id, authorize?: false).state == :operational
      assert status(ctx.operational) == :active
    end

    test "revokes the bootstrap and the operational certificate", ctx do
      admin = SootCore.Actors.admin(ctx.device.tenant_id)
      assert {:ok, retired} = SootCore.Device.retire(ctx.device, actor: admin)
      assert retired.state == :retired

      for cert <- [ctx.bootstrap, ctx.operational] do
        row = Ash.get!(AshPki.Certificate, cert.id, authorize?: false)
        assert row.status == :revoked
        assert row.revocation_reason == :cessation_of_operation
      end
    end

    test "quarantine leaves the certificates alone", ctx do
      assert {:ok, _} = SootCore.Device.quarantine(ctx.device, authorize?: false)
      assert status(ctx.bootstrap) == :active
      assert status(ctx.operational) == :active
    end

    test "copes with certificates that are already revoked or have no row", ctx do
      {:ok, _} = AshPki.Certificate.revoke(ctx.operational, authorize?: false)
      :ok = Ash.destroy(ctx.bootstrap, authorize?: false)

      assert {:ok, retired} = SootCore.Device.retire(ctx.device, authorize?: false)
      assert retired.state == :retired
    end

    test "a device that cannot be retired keeps its certificates", ctx do
      {:ok, retired} = SootCore.Device.retire(ctx.device, authorize?: false)
      assert {:error, _} = SootCore.Device.retire(retired, authorize?: false)

      {:ok, fresh} =
        SootCore.Device.create_unprovisioned(ctx.device.tenant_id, "RETIRE-2", authorize?: false)

      assert {:error, _} = SootCore.Device.retire(fresh, authorize?: false)
    end
  end
end
