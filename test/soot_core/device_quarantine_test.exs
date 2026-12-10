defmodule SootCore.DeviceQuarantineTest do
  @moduledoc """
  `unquarantine` returns a device to the state it was quarantined in:
  one that has not enrolled goes back to `:bootstrapped` and can still
  enroll, one that has goes back to `:operational` and is admitted
  again.
  """
  use ExUnit.Case, async: false

  @moduletag capture_log: true
  import Plug.Test
  import Plug.Conn

  alias SootCore.Plug.MTLS.Resolver
  alias SootCore.Test.Factories
  alias SootCore.Test.MTLS, as: TestMTLS

  setup do
    Factories.reset_ets!()
    ctx = Factories.fresh_tenant!("acme")
    bootstrap = Factories.bootstrapped_device!(ctx, "ACME-EU-WIDGET-0001-000001")
    {:ok, ctx |> Map.merge(bootstrap) |> Map.put(:admin, SootCore.Actors.admin(ctx.tenant.id))}
  end

  defp enroll(ctx) do
    csr_pem =
      X509.PrivateKey.new_ec(:secp256r1)
      |> X509.CSR.new("/CN=device-operational")
      |> X509.CSR.to_pem()

    conn(:post, "/enroll", Jason.encode!(%{"token" => ctx.plaintext_token, "csr_pem" => csr_pem}))
    |> put_req_header("content-type", "application/json")
    |> TestMTLS.authenticate(ctx.bootstrap_certificate.certificate_pem,
      require_known_certificate: true
    )
    |> SootCore.Plug.Enroll.call([])
  end

  defp resolve(certificate_pem) do
    conn(:get, "/")
    |> TestMTLS.authenticate(certificate_pem, require_known_certificate: true)
    |> Resolver.call(Resolver.init([]))
  end

  defp device(ctx), do: Ash.get!(SootCore.Device, ctx.device.id, authorize?: false)

  describe "a device that has not enrolled" do
    test "returns to :bootstrapped and can still enroll", ctx do
      assert {:ok, %{state: :quarantined} = quarantined} =
               SootCore.Device.quarantine(ctx.device, actor: ctx.admin)

      # Quarantined, it cannot enroll and its bootstrap certificate
      # resolves to nothing.
      refused = enroll(ctx)
      assert refused.status == 409
      assert resolve(ctx.bootstrap_certificate.certificate_pem).status == 403

      assert {:ok, %{state: :bootstrapped, operational_certificate_id: nil}} =
               SootCore.Device.unquarantine(quarantined, actor: ctx.admin)

      enrolled = enroll(ctx)
      assert enrolled.status == 200
      body = Jason.decode!(enrolled.resp_body)
      assert body["state"] == "operational"

      assert %{state: :operational, operational_certificate_id: certificate_id} = device(ctx)
      assert is_binary(certificate_id)

      resolved = resolve(body["certificate_pem"])
      refute resolved.halted
      assert resolved.assigns.soot_core_device.id == ctx.device.id
    end

    test "can be quarantined and released more than once", ctx do
      {:ok, device} = SootCore.Device.quarantine(ctx.device, actor: ctx.admin)
      {:ok, device} = SootCore.Device.unquarantine(device, actor: ctx.admin)
      {:ok, device} = SootCore.Device.quarantine(device, actor: ctx.admin)

      assert {:ok, %{state: :bootstrapped}} =
               SootCore.Device.unquarantine(device, actor: ctx.admin)
    end
  end

  describe "a device that has enrolled" do
    setup ctx do
      conn = enroll(ctx)
      assert conn.status == 200
      {:ok, operational_pem: Jason.decode!(conn.resp_body)["certificate_pem"]}
    end

    test "returns to :operational and is admitted again", ctx do
      own_rows = fn actor -> Ash.read(SootCore.Device, actor: actor) end

      assert {:ok, [%{id: id}]} = own_rows.(device(ctx))
      assert id == ctx.device.id

      assert {:ok, %{state: :quarantined} = quarantined} =
               SootCore.Device.quarantine(device(ctx), actor: ctx.admin)

      # The resolver still identifies it; the policies refuse it.
      assert %{state: :quarantined} =
               resolve(ctx.operational_pem).assigns.soot_core_device

      assert {:error, %Ash.Error.Forbidden{}} = own_rows.(quarantined)

      assert {:ok, %{state: :operational} = released} =
               SootCore.Device.unquarantine(quarantined, actor: ctx.admin)

      assert released.operational_certificate_id == quarantined.operational_certificate_id

      resolved = resolve(ctx.operational_pem)
      refute resolved.halted
      assert %{state: :operational} = actor = resolved.assigns.soot_core_device
      assert {:ok, [%{id: ^id}]} = own_rows.(actor)

      # Having enrolled, it does not go back to enrolling.
      assert enroll(ctx).status in [403, 409]
    end
  end

  test "a device that is not quarantined is refused", ctx do
    assert {:error, _} = SootCore.Device.unquarantine(ctx.device, actor: ctx.admin)
    assert device(ctx).state == :bootstrapped
  end
end
