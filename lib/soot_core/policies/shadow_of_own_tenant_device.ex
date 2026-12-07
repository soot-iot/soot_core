defmodule SootCore.Policies.ShadowOfOwnTenantDevice do
  @moduledoc """
  Simple check for creating a `DeviceShadow`: the device named by the
  new row's `device_id` belongs to the actor's tenant.

  A shadow has no `tenant_id` of its own; its tenant is its device's.
  For reads, updates and destroys that is a filter
  (`expr(device.tenant_id == ^actor(:tenant_id))`). A row that is about
  to be created cannot be filtered on a relationship, so this check
  looks the device up instead.

      policies do
        bypass [actor_attribute_equals(:role, :admin), action_type(:create)] do
          authorize_if SootCore.Policies.ShadowOfOwnTenantDevice
        end
      end
  """

  use Ash.Policy.SimpleCheck

  @impl true
  def describe(_opts), do: "the shadow's device belongs to the actor's tenant"

  @impl true
  def match?(%{tenant_id: tenant_id}, %{changeset: %Ash.Changeset{} = changeset}, _opts)
      when is_binary(tenant_id) do
    device = Ash.Resource.Info.related(changeset.resource, :device)

    with device_id when is_binary(device_id) <-
           Ash.Changeset.get_attribute(changeset, :device_id),
         {:ok, %{tenant_id: ^tenant_id}} <-
           Ash.get(device, device_id,
             actor: SootCore.Actors.system(:device_shadow_writer),
             not_found_error?: false
           ) do
      true
    else
      _ -> false
    end
  end

  def match?(_actor, _context, _opts), do: false
end
