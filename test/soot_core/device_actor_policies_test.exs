defmodule SootCore.DeviceActorPoliciesTest do
  @moduledoc """
  What a `Device` actor (as assigned by `SootCore.Plug.MTLS.Resolver`)
  may and may not do under the default policies.
  """

  use SootCore.PolicyCase

  alias SootCore.Test.Factories

  defp device!(tenant_id, serial, state, attrs \\ %{}) do
    {:ok, device} =
      SootCore.Device.create_unprovisioned(tenant_id, serial, attrs, authorize?: false)

    {:ok, shadow} = SootCore.DeviceShadow.create(device.id, authorize?: false)
    {advance!(device, state), shadow}
  end

  defp advance!(device, :unprovisioned), do: device

  defp advance!(device, :bootstrapped) do
    {:ok, device} = SootCore.Device.bootstrap(device, Ash.UUID.generate(), authorize?: false)
    device
  end

  defp advance!(device, :operational) do
    device = advance!(device, :bootstrapped)
    {:ok, device} = SootCore.Device.enroll(device, Ash.UUID.generate(), authorize?: false)
    device
  end

  defp advance!(device, :quarantined) do
    device = advance!(device, :operational)
    {:ok, device} = SootCore.Device.quarantine(device, authorize?: false)
    device
  end

  defp advance!(device, :retired) do
    device = advance!(device, :operational)
    {:ok, device} = SootCore.Device.retire(device, authorize?: false)
    device
  end

  setup do
    Factories.reset_ets!()
    %{tenant: tenant} = Factories.fresh_tenant!("acme")
    %{tenant: other_tenant} = Factories.fresh_tenant!("globex")

    scheme = Factories.fresh_scheme!(tenant.id)
    batch = Factories.fresh_batch!(tenant.id, scheme.id)

    {device, shadow} = device!(tenant.id, "DEV-1", :operational, %{batch_id: batch.id})
    {sibling, sibling_shadow} = device!(tenant.id, "DEV-2", :operational)
    {foreign, foreign_shadow} = device!(other_tenant.id, "DEV-1", :operational)

    {:ok, token, _plaintext} = Factories.mint_token(tenant.id, device.id)

    {:ok,
     %{
       tenant: tenant,
       other_tenant: other_tenant,
       scheme: scheme,
       batch: batch,
       device: device,
       shadow: shadow,
       sibling: sibling,
       sibling_shadow: sibling_shadow,
       foreign: foreign,
       foreign_shadow: foreign_shadow,
       token: token
     }}
  end

  defp not_found?(result) do
    match?({:error, %Ash.Error.Invalid{errors: [%Ash.Error.Query.NotFound{}]}}, result)
  end

  describe "an operational device may read" do
    test "its own Device row", ctx do
      assert {:ok, device} = Ash.get(SootCore.Device, ctx.device.id, actor: ctx.device)
      assert device.id == ctx.device.id
    end

    test "only its own row when listing devices", ctx do
      assert {:ok, [only]} = Ash.read(SootCore.Device, actor: ctx.device)
      assert only.id == ctx.device.id

      assert {:ok, [only]} = SootCore.Device.for_tenant(ctx.tenant.id, actor: ctx.device)
      assert only.id == ctx.device.id
    end

    test "its own Tenant row", ctx do
      assert {:ok, tenant} = Ash.get(SootCore.Tenant, ctx.tenant.id, actor: ctx.device)
      assert tenant.slug == "acme"

      assert {:ok, [only]} = Ash.read(SootCore.Tenant, actor: ctx.device)
      assert only.id == ctx.tenant.id
    end

    test "its own DeviceShadow", ctx do
      assert {:ok, shadow} = SootCore.DeviceShadow.for_device(ctx.device.id, actor: ctx.device)
      assert shadow.id == ctx.shadow.id

      assert {:ok, [only]} = Ash.read(SootCore.DeviceShadow, actor: ctx.device)
      assert only.id == ctx.shadow.id
    end

    test "its tenant and shadow through its relationships", ctx do
      assert {:ok, loaded} = Ash.load(ctx.device, [:tenant, :shadow], actor: ctx.device)
      assert loaded.tenant.id == ctx.tenant.id
      assert loaded.shadow.id == ctx.shadow.id
    end
  end

  describe "an operational device may not read" do
    test "another device of its own tenant", ctx do
      assert not_found?(Ash.get(SootCore.Device, ctx.sibling.id, actor: ctx.device))

      assert {:ok, nil} =
               SootCore.Device.get_by_serial(ctx.tenant.id, "DEV-2",
                 actor: ctx.device,
                 not_found_error?: false
               )
    end

    test "a device of another tenant", ctx do
      assert not_found?(Ash.get(SootCore.Device, ctx.foreign.id, actor: ctx.device))
    end

    test "another tenant", ctx do
      assert not_found?(Ash.get(SootCore.Tenant, ctx.other_tenant.id, actor: ctx.device))
    end

    test "another device's shadow", ctx do
      assert not_found?(Ash.get(SootCore.DeviceShadow, ctx.sibling_shadow.id, actor: ctx.device))

      assert not_found?(Ash.get(SootCore.DeviceShadow, ctx.foreign_shadow.id, actor: ctx.device))
    end

    test "its production batch, directly or through the relationship", ctx do
      assert_forbidden(fn ->
        Ash.get(SootCore.ProductionBatch, ctx.batch.id, actor: ctx.device)
      end)

      assert_forbidden(fn -> Ash.load(ctx.device, :batch, actor: ctx.device) end)
    end

    test "serial schemes", ctx do
      assert_forbidden(fn -> Ash.get(SootCore.SerialScheme, ctx.scheme.id, actor: ctx.device) end)
      assert_forbidden(fn -> Ash.read(SootCore.SerialScheme, actor: ctx.device) end)
    end

    test "enrollment tokens, not even its own", ctx do
      assert_forbidden(fn ->
        Ash.get(SootCore.EnrollmentToken, ctx.token.id, actor: ctx.device)
      end)

      assert_forbidden(fn -> Ash.read(SootCore.EnrollmentToken, actor: ctx.device) end)
    end
  end

  describe "an operational device may not write" do
    test "its own Device row", ctx do
      assert_forbidden(fn -> SootCore.Device.touch(ctx.device, actor: ctx.device) end)
      assert_forbidden(fn -> SootCore.Device.retire(ctx.device, actor: ctx.device) end)
      assert_forbidden(fn -> SootCore.Device.quarantine(ctx.device, actor: ctx.device) end)
      assert_forbidden(fn -> Ash.destroy(ctx.device, actor: ctx.device) end)

      {:ok, unchanged} = Ash.get(SootCore.Device, ctx.device.id, authorize?: false)
      assert unchanged.state == :operational
      assert is_nil(unchanged.last_seen_at)
    end

    test "another device, or a new one", ctx do
      assert_forbidden(fn -> SootCore.Device.retire(ctx.sibling, actor: ctx.device) end)

      assert_forbidden(fn ->
        SootCore.Device.create_unprovisioned(ctx.tenant.id, "DEV-NEW", actor: ctx.device)
      end)
    end

    test "its own shadow", ctx do
      assert_forbidden(fn ->
        SootCore.DeviceShadow.update_reported(ctx.shadow, %{"led" => "on"}, actor: ctx.device)
      end)

      assert_forbidden(fn ->
        SootCore.DeviceShadow.update_desired(ctx.shadow, %{"led" => "on"}, actor: ctx.device)
      end)

      assert_forbidden(fn -> Ash.destroy(ctx.shadow, actor: ctx.device) end)
      assert_forbidden(fn -> SootCore.DeviceShadow.create(ctx.device.id, actor: ctx.device) end)
    end

    test "its tenant", ctx do
      assert_forbidden(fn -> SootCore.Tenant.suspend(ctx.tenant, actor: ctx.device) end)
      assert_forbidden(fn -> SootCore.Tenant.archive(ctx.tenant, actor: ctx.device) end)
      assert_forbidden(fn -> SootCore.Tenant.create("evil", "Evil", actor: ctx.device) end)
    end

    test "tokens", ctx do
      valid_until = DateTime.add(DateTime.utc_now(), 60, :second)

      assert_forbidden(fn ->
        SootCore.EnrollmentToken.mint(ctx.tenant.id, ctx.device.id, valid_until,
          actor: ctx.device
        )
      end)

      assert_forbidden(fn -> SootCore.EnrollmentToken.consume(ctx.token, actor: ctx.device) end)
    end
  end

  describe "a device that is not operational gets nothing" do
    for state <- [:unprovisioned, :bootstrapped, :quarantined, :retired] do
      test "#{state}", ctx do
        {device, shadow} = device!(ctx.tenant.id, "DEV-STATE", unquote(state))
        assert device.state == unquote(state)

        assert_forbidden(fn -> Ash.get(SootCore.Device, device.id, actor: device) end)
        assert_forbidden(fn -> Ash.get(SootCore.Tenant, ctx.tenant.id, actor: device) end)
        assert_forbidden(fn -> Ash.get(SootCore.DeviceShadow, shadow.id, actor: device) end)
      end
    end
  end

  describe "SootCore.Policies.OperationalDevice" do
    alias SootCore.Policies.OperationalDevice

    test "matches only structs of a resource applying SootCore.Resource.Device", ctx do
      assert OperationalDevice.match?(ctx.device, %{}, [])

      # Looks like a device, is not one.
      lookalike = %{id: ctx.device.id, tenant_id: ctx.tenant.id, state: :operational}
      refute OperationalDevice.match?(lookalike, %{}, [])
      refute OperationalDevice.match?(%{ctx.shadow | id: ctx.device.id}, %{}, [])
      refute OperationalDevice.match?(nil, %{}, [])
      refute OperationalDevice.match?(SootCore.Actors.system(:enroller), %{}, [])

      assert_forbidden(fn -> Ash.get(SootCore.Device, ctx.device.id, actor: lookalike) end)
    end

    test "device_resource?/1" do
      assert OperationalDevice.device_resource?(SootCore.Device)
      refute OperationalDevice.device_resource?(SootCore.Tenant)
      refute OperationalDevice.device_resource?(String)
    end
  end
end
