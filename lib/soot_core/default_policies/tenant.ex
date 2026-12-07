defmodule SootCore.DefaultPolicies.Tenant do
  @moduledoc """
  Default policies of a `Tenant` resource.

  * an admin: anything on its own tenant row;
  * an operational device: read its own tenant row;
  * system part `:mtls_resolver`: read (the resolver refuses the devices
    of a tenant that is not active);
  * system parts `:enroller` and `:seed`: anything.

  See `SootCore.DefaultPolicies` for how to use or replace it.
  """

  use Spark.Dsl.Fragment,
    of: Ash.Resource,
    authorizers: [Ash.Policy.Authorizer]

  policies do
    bypass actor_attribute_equals(:role, :admin) do
      authorize_if SootCore.Policies.OwnTenant
    end

    bypass [action_type(:read), SootCore.Policies.OperationalDevice] do
      authorize_if SootCore.Policies.OwnTenant
    end

    bypass [action_type(:read), actor_attribute_equals(:part, :mtls_resolver)] do
      authorize_if always()
    end

    policy always() do
      access_type :strict
      authorize_if actor_attribute_equals(:part, :enroller)
      authorize_if actor_attribute_equals(:part, :seed)
    end
  end
end
