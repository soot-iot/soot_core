defmodule SootCore.DefaultPolicies do
  @moduledoc """
  The default policies of the six `soot_core` resources, one
  `Spark.Dsl.Fragment` per resource:

    * `SootCore.DefaultPolicies.Tenant`
    * `SootCore.DefaultPolicies.SerialScheme`
    * `SootCore.DefaultPolicies.ProductionBatch`
    * `SootCore.DefaultPolicies.Device`
    * `SootCore.DefaultPolicies.DeviceShadow`
    * `SootCore.DefaultPolicies.EnrollmentToken`

  The library's own resources (`SootCore.Tenant`, ...) and the modules
  `mix soot_core.install` generates both pull their policies from these
  fragments, so there is exactly one definition:

      use Ash.Resource,
        domain: MyApp.Fleet,
        data_layer: AshPostgres.DataLayer,
        authorizers: [Ash.Policy.Authorizer],
        extensions: [SootCore.Resource.Tenant],
        fragments: [SootCore.DefaultPolicies.Tenant]

  A `policies` block in the resource itself adds to the fragment's
  policies. To replace the defaults, drop the fragment from `fragments:`
  and write the whole `policies` block in the resource. Keep
  `authorizers: [Ash.Policy.Authorizer]`: a resource without an
  authorizer is not protected at all.

  ## Who may do what

  A call without an actor is forbidden everywhere.

  | Actor | Access |
  | --- | --- |
  | Admin (`role: :admin` plus a `tenant_id`) | Every action, on rows of its own tenant only. |
  | `SootCore.Actors.System` | Every action on the resources that list its `:part` (see each fragment). Two parts also have read-only access: `:mtls_resolver` to `Tenant`, `:device_shadow_writer` to `Device`. |
  | Device in state `:operational` | Read its own `Device` row, its own `Tenant` row and its own `DeviceShadow`. Nothing else, and no writes. |
  | Device in any other state | Nothing. |

  A device actor is the `Device` row `SootCore.Plug.MTLS.Resolver` puts
  in `conn.assigns.actor`; see `SootCore.Policies.OperationalDevice`.
  """

  @fragments %{
    tenant: SootCore.DefaultPolicies.Tenant,
    serial_scheme: SootCore.DefaultPolicies.SerialScheme,
    production_batch: SootCore.DefaultPolicies.ProductionBatch,
    device: SootCore.DefaultPolicies.Device,
    device_shadow: SootCore.DefaultPolicies.DeviceShadow,
    enrollment_token: SootCore.DefaultPolicies.EnrollmentToken
  }

  @type resource_key ::
          :tenant
          | :serial_scheme
          | :production_batch
          | :device
          | :device_shadow
          | :enrollment_token

  @doc """
  The fragment module holding the default policies for a resource,
  keyed like the `config :soot_core` entries.

      iex> SootCore.DefaultPolicies.fragment(:device)
      SootCore.DefaultPolicies.Device
  """
  @spec fragment(resource_key()) :: module()
  def fragment(key), do: Map.fetch!(@fragments, key)

  @doc "All default policy fragments, keyed by resource."
  @spec fragments() :: %{resource_key() => module()}
  def fragments, do: @fragments
end
