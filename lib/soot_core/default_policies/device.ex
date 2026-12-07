defmodule SootCore.DefaultPolicies.Device do
  @moduledoc """
  Default policies of a `Device` resource.

  * an admin: anything within its own tenant;
  * an operational device: read its own row;
  * system part `:device_shadow_writer`: read (it checks that a device
    reporting its shadow exists, belongs to the tenant and is operational);
  * system parts `:enroller`, `:batch_provisioner`, `:mtls_resolver`
    and `:seed`: anything.

  See `SootCore.DefaultPolicies` for how to use or replace it.
  """

  use Spark.Dsl.Fragment,
    of: Ash.Resource,
    authorizers: [Ash.Policy.Authorizer]

  policies do
    bypass actor_attribute_equals(:role, :admin) do
      authorize_if SootCore.Policies.SameTenant
    end

    bypass [action_type(:read), SootCore.Policies.OperationalDevice] do
      authorize_if expr(id == ^actor(:id))
    end

    bypass [action_type(:read), actor_attribute_equals(:part, :device_shadow_writer)] do
      authorize_if always()
    end

    policy always() do
      access_type :strict
      authorize_if actor_attribute_equals(:part, :enroller)
      authorize_if actor_attribute_equals(:part, :batch_provisioner)
      authorize_if actor_attribute_equals(:part, :mtls_resolver)
      authorize_if actor_attribute_equals(:part, :seed)
    end
  end
end
