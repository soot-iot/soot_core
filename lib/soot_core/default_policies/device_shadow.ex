defmodule SootCore.DefaultPolicies.DeviceShadow do
  @moduledoc """
  Default policies of a `DeviceShadow` resource.

  * an admin: anything on the shadows of its own tenant's devices
    (creation is checked with `SootCore.Policies.ShadowOfOwnTenantDevice`);
  * an operational device: read its own shadow;
  * system parts `:device_shadow_writer` and `:seed`: anything.

  See `SootCore.DefaultPolicies` for how to use or replace it.
  """

  use Spark.Dsl.Fragment,
    of: Ash.Resource,
    authorizers: [Ash.Policy.Authorizer]

  policies do
    bypass [actor_attribute_equals(:role, :admin), action_type(:create)] do
      authorize_if SootCore.Policies.ShadowOfOwnTenantDevice
    end

    bypass [actor_attribute_equals(:role, :admin), action_type([:read, :update, :destroy])] do
      authorize_if expr(device.tenant_id == ^actor(:tenant_id))
    end

    bypass [action_type(:read), SootCore.Policies.OperationalDevice] do
      authorize_if expr(device_id == ^actor(:id))
    end

    policy always() do
      access_type :strict
      authorize_if actor_attribute_equals(:part, :device_shadow_writer)
      authorize_if actor_attribute_equals(:part, :seed)
    end
  end
end
