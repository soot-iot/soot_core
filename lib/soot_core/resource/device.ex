defmodule SootCore.Resource.Device do
  @moduledoc """
  `Ash.Resource` extension that injects the `SootCore` device schema
  (attributes, identities, the relationships to tenant / production batch
  / shadow, the lifecycle actions, and the standard code interface) into
  a consumer-owned resource module.

  ## Usage

      defmodule MyApp.Device do
        use Ash.Resource,
          domain: MyApp.Fleet,
          data_layer: AshPostgres.DataLayer,
          authorizers: [Ash.Policy.Authorizer],
          extensions: [SootCore.Resource.Device],
          fragments: [SootCore.Device.Lifecycle, SootCore.DefaultPolicies.Device]

        postgres do
          table "devices"
          repo MyApp.Repo
        end

        soot_core do
          tenant MyApp.Tenant
          production_batch MyApp.ProductionBatch
          device_shadow MyApp.DeviceShadow
        end
      end

  Then register the module so the rest of `soot_core` resolves through it:

      config :soot_core, device: MyApp.Device

  The lifecycle actions this extension injects (`bootstrap`, `enroll`,
  `quarantine`, `unquarantine`, `retire`) need the `AshStateMachine`
  extension and the matching transitions on the resource. The
  `SootCore.Device.Lifecycle` fragment supplies both; a resource that
  wants a different state machine lists `AshStateMachine` in
  `extensions:` and declares its own `state_machine` block instead, which
  must still allow those five transitions. `unquarantine` moves a device
  that has enrolled (it has an `operational_certificate_id`) to
  `:operational` and one that has not to `:bootstrapped`, so its
  transition needs both targets:
  `transition :unquarantine, from: :quarantined, to: [:operational, :bootstrapped]`.

  Policies are not injected either: `SootCore.DefaultPolicies.Device` is
  the default set, see `SootCore.DefaultPolicies`.

  Sibling resources default to the in-library concretes
  (`SootCore.Tenant` / `SootCore.ProductionBatch` /
  `SootCore.DeviceShadow`); override via the `soot_core` DSL section
  shown above when running with custom resources.
  """

  @soot_core %Spark.Dsl.Section{
    name: :soot_core,
    describe: """
    Sibling-resource references for this Device resource. Used at
    compile time to wire `belongs_to` / `has_one` relationships.
    """,
    schema: [
      tenant: [
        type: :atom,
        default: SootCore.Tenant,
        doc: "The `Tenant` resource module this Device belongs to."
      ],
      production_batch: [
        type: :atom,
        default: SootCore.ProductionBatch,
        doc: "The `ProductionBatch` resource module this Device belongs to."
      ],
      device_shadow: [
        type: :atom,
        default: SootCore.DeviceShadow,
        doc: "The `DeviceShadow` resource module that pairs with this Device."
      ]
    ]
  }

  use Spark.Dsl.Extension,
    sections: [@soot_core],
    transformers: [SootCore.Resource.Device.Transformers.Inject]
end
