defmodule SootCore.Policies.SameTenantTest do
  use ExUnit.Case, async: false

  alias SootCore.Test.Factories

  setup do
    Factories.reset_ets!()
    %{tenant: a} = Factories.fresh_tenant!("alpha")
    %{tenant: b} = Factories.fresh_tenant!("beta")
    {:ok, da} = SootCore.Device.create_unprovisioned(a.id, "ALPHA-DEV-1", authorize?: false)
    {:ok, db} = SootCore.Device.create_unprovisioned(b.id, "BETA-DEV-1", authorize?: false)
    {:ok, alpha: a, beta: b, alpha_device: da, beta_device: db}
  end

  test "an admin only reads rows of their own tenant", %{
    alpha: a,
    alpha_device: da,
    beta_device: db
  } do
    {:ok, results} = Ash.read(SootCore.Device, actor: SootCore.Actors.admin(a.id))

    ids = Enum.map(results, & &1.id)
    assert da.id in ids
    refute db.id in ids
  end

  test "an admin cannot update a row of another tenant", %{alpha: a, beta_device: db} do
    assert {:error, %Ash.Error.Forbidden{}} =
             SootCore.Device.touch(db, actor: SootCore.Actors.admin(a.id))
  end

  test "describe/1 returns a non-empty human-readable string" do
    assert is_binary(SootCore.Policies.SameTenant.describe([]))
    assert String.length(SootCore.Policies.SameTenant.describe([])) > 0
  end
end
