defmodule SootCore.EnrollmentTokenTest do
  use ExUnit.Case, async: false

  alias SootCore.Test.Factories

  setup do
    Factories.reset_ets!()
    %{tenant: t} = Factories.fresh_tenant!("acme")
    {:ok, dev} = SootCore.Device.create_unprovisioned(t.id, "S1", authorize?: false)
    {:ok, tenant: t, device: dev}
  end

  test "mint returns plaintext via __metadata__ once", %{tenant: t, device: d} do
    {:ok, et, plaintext} = Factories.mint_token(t.id, d.id)
    assert is_binary(plaintext)
    assert String.length(plaintext) > 30
    refute et.token_hash == plaintext

    {:ok, found} = SootCore.EnrollmentToken.find_active(plaintext, authorize?: false)
    assert found.id == et.id
  end

  test "consume marks token used; replay errors", %{tenant: t, device: d} do
    {:ok, et, _plaintext} = Factories.mint_token(t.id, d.id)

    {:ok, consumed} = SootCore.EnrollmentToken.consume(et, authorize?: false)
    assert consumed.used_at

    assert {:error, _} = SootCore.EnrollmentToken.consume(consumed, authorize?: false)
  end

  test "consume refuses an expired token and leaves it untouched", %{tenant: t, device: d} do
    {:ok, et, _plaintext} = Factories.mint_token(t.id, d.id, -10)

    assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]}} =
             SootCore.EnrollmentToken.consume(et, authorize?: false)

    assert is_nil(Ash.get!(SootCore.EnrollmentToken, et.id, authorize?: false).used_at)
  end

  test "consume decides on the stored row, not on the struct it is handed",
       %{tenant: t, device: d} do
    {:ok, et, _plaintext} = Factories.mint_token(t.id, d.id)
    {:ok, _} = SootCore.EnrollmentToken.consume(et, authorize?: false)

    # `et` still says `used_at: nil`; the stored row does not.
    assert is_nil(et.used_at)

    assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]}} =
             SootCore.EnrollmentToken.consume(et, authorize?: false)
  end

  test "release undoes a claim", %{tenant: t, device: d} do
    {:ok, et, plaintext} = Factories.mint_token(t.id, d.id)
    {:ok, claimed} = SootCore.EnrollmentToken.consume(et, authorize?: false)

    {:ok, released} =
      SootCore.EnrollmentToken.release(claimed, actor: SootCore.Actors.system(:enroller))

    assert is_nil(released.used_at)
    assert {:ok, _} = SootCore.EnrollmentToken.find_active(plaintext, authorize?: false)
    assert {:ok, _} = SootCore.EnrollmentToken.consume(released, authorize?: false)
  end

  test "find_active rejects used or expired tokens", %{tenant: t, device: d} do
    {:ok, _et, plaintext} = Factories.mint_token(t.id, d.id, -10)
    assert {:error, _} = SootCore.EnrollmentToken.find_active(plaintext, authorize?: false)
  end

  test "find_active rejects an already-consumed token", %{tenant: t, device: d} do
    {:ok, et, plaintext} = Factories.mint_token(t.id, d.id)
    {:ok, _} = SootCore.EnrollmentToken.consume(et, authorize?: false)

    assert {:error, _} = SootCore.EnrollmentToken.find_active(plaintext, authorize?: false)
  end

  test "find_active with bogus plaintext yields NotFound" do
    assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Query.NotFound{} | _]}} =
             SootCore.EnrollmentToken.find_active("totally-not-a-real-token", authorize?: false)
  end
end
