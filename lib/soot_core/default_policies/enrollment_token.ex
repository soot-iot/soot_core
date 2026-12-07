defmodule SootCore.DefaultPolicies.EnrollmentToken do
  @moduledoc """
  Default policies of an `EnrollmentToken` resource.

  * an admin: anything within its own tenant;
  * system parts `:enroller`, `:batch_provisioner` and `:seed`:
    anything;
  * a device: nothing. Enrollment itself runs as the `:enroller` part.

  See `SootCore.DefaultPolicies` for how to use or replace it.
  """

  use Spark.Dsl.Fragment,
    of: Ash.Resource,
    authorizers: [Ash.Policy.Authorizer]

  policies do
    bypass actor_attribute_equals(:role, :admin) do
      authorize_if SootCore.Policies.SameTenant
    end

    policy always() do
      access_type :strict
      authorize_if actor_attribute_equals(:part, :enroller)
      authorize_if actor_attribute_equals(:part, :batch_provisioner)
      authorize_if actor_attribute_equals(:part, :seed)
    end
  end
end
