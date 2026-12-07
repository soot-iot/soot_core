defmodule SootCore.ShadowsTest do
  use ExUnit.Case, async: false

  alias SootCore.Actors
  alias SootCore.Shadows
  alias SootCore.Test.Factories

  @moduletag capture_log: true

  setup do
    Factories.reset_ets!()
    %{tenant: tenant} = Factories.fresh_tenant!("acme")
    %{tenant: other} = Factories.fresh_tenant!("globex")

    device = device!(tenant, "ACME-EU-WIDGET-0001-000001", :operational)
    on_exit(fn -> Application.delete_env(:soot_core, :shadow_desired_subscribers) end)

    {:ok, tenant: tenant, other: other, device: device, admin: Actors.admin(tenant.id)}
  end

  defp device!(tenant, serial, state) do
    {:ok, device} = SootCore.Device.create_unprovisioned(tenant.id, serial, authorize?: false)
    Ash.Seed.update!(device, %{state: state})
  end

  def desired_changed(event, test_pid, tag), do: send(test_pid, {tag, event})
  def raising(_event), do: raise("subscriber failure")

  defp subscribe(extra \\ []) do
    Application.put_env(
      :soot_core,
      :shadow_desired_subscribers,
      extra ++ [{__MODULE__, :desired_changed, [self(), :desired]}]
    )
  end

  describe "fetch/2 and put_reported/3 (the device's side)" do
    test "a device without a shadow row has empty documents", ctx do
      assert Shadows.fetch(ctx.tenant.id, ctx.device.id) ==
               {:ok, %{desired: %{}, reported: %{}, version: 0}}

      assert SootCore.DeviceShadow.for_device(ctx.device.id,
               authorize?: false,
               not_found_error?: false
             ) == {:ok, nil}
    end

    test "put_reported creates the row, then replaces the document", ctx do
      assert {:ok, %{reported: %{"led" => "on"}, desired: %{}, version: 1}} =
               Shadows.put_reported(ctx.tenant.id, ctx.device.id, %{"led" => "on"})

      assert {:ok, %{reported: %{"fan" => 2}, version: 2}} =
               Shadows.put_reported(ctx.tenant.id, ctx.device.id, %{"fan" => 2})

      assert {:ok, %{reported: %{"fan" => 2}, desired: %{}, version: 2}} =
               Shadows.fetch(ctx.tenant.id, ctx.device.id)

      {:ok, row} = SootCore.DeviceShadow.for_device(ctx.device.id, authorize?: false)
      assert %DateTime{} = row.last_reported_at
    end

    test "the device must belong to the tenant named", ctx do
      assert Shadows.fetch(ctx.other.id, ctx.device.id) == {:error, :unknown_device}

      assert Shadows.put_reported(ctx.other.id, ctx.device.id, %{"a" => 1}) ==
               {:error, :unknown_device}

      assert Shadows.fetch(ctx.tenant.id, ctx.device.id) ==
               {:ok, %{desired: %{}, reported: %{}, version: 0}}
    end

    test "unknown and malformed ids are unknown devices", ctx do
      assert Shadows.fetch(ctx.tenant.id, Ash.UUID.generate()) == {:error, :unknown_device}
      assert Shadows.fetch(ctx.tenant.id, "+") == {:error, :unknown_device}
      assert Shadows.fetch("#", ctx.device.id) == {:error, :unknown_device}
      assert Shadows.put_reported(ctx.tenant.id, "d1", %{}) == {:error, :unknown_device}
    end

    test "a device that is not operational is refused", ctx do
      for {state, n} <- [bootstrapped: 2, quarantined: 3, retired: 4] do
        device = device!(ctx.tenant, "ACME-EU-WIDGET-0001-00000#{n}", state)

        assert Shadows.fetch(ctx.tenant.id, device.id) ==
                 {:error, {:device_not_operational, state}}

        assert Shadows.put_reported(ctx.tenant.id, device.id, %{"a" => 1}) ==
                 {:error, {:device_not_operational, state}}
      end
    end

    test "concurrent first reports end up in one row", ctx do
      results =
        1..8
        |> Task.async_stream(&Shadows.put_reported(ctx.tenant.id, ctx.device.id, %{"n" => &1}))
        |> Enum.map(fn {:ok, result} -> result end)

      assert Enum.all?(results, &match?({:ok, _}, &1))
      assert [_one] = Ash.read!(SootCore.DeviceShadow, authorize?: false)
    end
  end

  describe "put_desired/3 (the backend's side)" do
    test "an admin of the device's tenant sets the desired document", ctx do
      assert {:ok, %{desired: %{"led" => "off"}, reported: %{}, version: 1}} =
               Shadows.put_desired(ctx.device.id, %{"led" => "off"}, actor: ctx.admin)

      assert {:ok, %{desired: %{"led" => "on"}, version: 2}} =
               Shadows.put_desired(ctx.device.id, %{"led" => "on"}, actor: ctx.admin)

      {:ok, _} = Shadows.put_reported(ctx.tenant.id, ctx.device.id, %{"led" => "off"})

      assert {:ok, %{desired: %{"led" => "on"}, reported: %{"led" => "off"}, version: 3}} =
               Shadows.fetch(ctx.tenant.id, ctx.device.id)
    end

    test "works before the device is operational", ctx do
      device = device!(ctx.tenant, "ACME-EU-WIDGET-0001-000002", :bootstrapped)

      assert {:ok, %{desired: %{"a" => 1}}} =
               Shadows.put_desired(device.id, %{"a" => 1}, actor: ctx.admin)
    end

    test "an admin of another tenant cannot, with or without an existing row", ctx do
      stranger = Actors.admin(ctx.other.id)

      assert Shadows.put_desired(ctx.device.id, %{"led" => "on"}, actor: stranger) ==
               {:error, :unknown_device}

      assert {:error, %Ash.Error.Forbidden{}} =
               SootCore.DeviceShadow.create(ctx.device.id, actor: stranger)

      {:ok, _} = Shadows.put_desired(ctx.device.id, %{"led" => "off"}, actor: ctx.admin)

      assert Shadows.put_desired(ctx.device.id, %{"led" => "on"}, actor: stranger) ==
               {:error, :unknown_device}

      assert {:ok, %{desired: %{"led" => "off"}}} = Shadows.fetch(ctx.tenant.id, ctx.device.id)
    end

    test "the device itself and the shadow writer cannot set desired through the device's policies",
         ctx do
      {:ok, _} = Shadows.put_desired(ctx.device.id, %{"led" => "off"}, actor: ctx.admin)
      {:ok, row} = SootCore.DeviceShadow.for_device(ctx.device.id, authorize?: false)

      assert {:error, %Ash.Error.Forbidden{}} =
               SootCore.DeviceShadow.update_desired(row, %{"led" => "on"}, actor: ctx.device)

      assert {:error, %Ash.Error.Forbidden{}} =
               SootCore.DeviceShadow.update_reported(row, %{"led" => "on"}, actor: ctx.device)

      assert {:error, _} = Shadows.put_desired(ctx.device.id, %{"x" => 1}, actor: nil)
    end

    test "requires an actor", ctx do
      assert_raise KeyError, fn -> Shadows.put_desired(ctx.device.id, %{}, []) end
    end
  end

  describe "the shadow writer's reach" do
    test "it reads devices but changes none", ctx do
      writer = Actors.system(:device_shadow_writer)
      assert {:ok, _} = Ash.get(SootCore.Device, ctx.device.id, actor: writer)

      assert {:error, %Ash.Error.Forbidden{}} =
               SootCore.Device.quarantine(ctx.device, actor: writer)
    end
  end

  describe "SootCore.DeviceShadow.Notifier" do
    test "every shadow resource carries it" do
      assert SootCore.DeviceShadow.Notifier in Ash.Resource.Info.notifiers(SootCore.DeviceShadow)
    end

    test "a change of desired calls the subscribers with tenant, device and documents", ctx do
      subscribe()
      {:ok, _} = Shadows.put_reported(ctx.tenant.id, ctx.device.id, %{"led" => "off"})
      refute_received {:desired, _}

      {:ok, _} = Shadows.put_desired(ctx.device.id, %{"led" => "on"}, actor: ctx.admin)

      assert_received {:desired, event}

      assert event == %{
               tenant_id: ctx.tenant.id,
               device_id: ctx.device.id,
               desired: %{"led" => "on"},
               reported: %{"led" => "off"},
               version: 2
             }

      refute_received {:desired, _}
    end

    test "the plain update_desired action notifies too; update_reported does not", ctx do
      subscribe()
      {:ok, row} = SootCore.DeviceShadow.create(ctx.device.id, actor: ctx.admin)
      refute_received {:desired, _}

      {:ok, row} = SootCore.DeviceShadow.update_desired(row, %{"a" => 1}, actor: ctx.admin)
      assert_received {:desired, %{desired: %{"a" => 1}, version: 1}}

      {:ok, _} =
        SootCore.DeviceShadow.update_reported(row, %{"a" => 1},
          actor: Actors.system(:device_shadow_writer)
        )

      refute_received {:desired, _}
    end

    test "a shadow created with a desired document notifies", ctx do
      subscribe()

      {:ok, _} =
        SootCore.DeviceShadow.create(ctx.device.id, %{desired: %{"a" => 1}}, actor: ctx.admin)

      assert_received {:desired, %{desired: %{"a" => 1}, version: 0}}
    end

    test "a refused change does not notify", ctx do
      subscribe()

      assert {:error, :unknown_device} =
               Shadows.put_desired(ctx.device.id, %{"a" => 1}, actor: Actors.admin(ctx.other.id))

      refute_received {:desired, _}
    end

    test "a raising subscriber is logged; the change stands and the others still run", ctx do
      subscribe([{__MODULE__, :raising, []}])

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, %{desired: %{"a" => 1}}} =
                   Shadows.put_desired(ctx.device.id, %{"a" => 1}, actor: ctx.admin)
        end)

      assert log =~ "subscriber failure"
      assert_received {:desired, %{desired: %{"a" => 1}}}
    end
  end
end
