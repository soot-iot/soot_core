defmodule SootCore.DeviceShadow do
  @moduledoc """
  Default `DeviceShadow` resource shipped with `soot_core`.

  Server-side representation of a device's shadow state.

  Holds two maps — `desired` (what the backend wants the device to be) and
  `reported` (what the device last said it is). The wire format used over
  MQTT is defined in `ash_mqtt`'s shadow DSL; this resource is the
  durable backing store.

  `update_desired` and `update_reported` replace the whole map and bump
  `version`; there is no per-key or nested merge.

  The schema is provided by the `SootCore.Resource.DeviceShadow` extension.
  This default uses `Ash.DataLayer.Ets`; production deployments override
  with their own resource module backed by `AshPostgres.DataLayer` and
  register it via `config :soot_core, device_shadow: MyApp.DeviceShadow`.
  """

  use Ash.Resource,
    otp_app: :soot_core,
    domain: SootCore.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [SootCore.Resource.DeviceShadow]

  ets do
    private? false
  end

  # Default policies (POLICY-SPEC §4.1).
  policies do
    bypass actor_attribute_equals(:role, :admin) do
      authorize_if expr(device.tenant_id == ^actor(:tenant_id))
    end

    policy always() do
      access_type :strict
      authorize_if actor_attribute_equals(:part, :device_shadow_writer)
      authorize_if actor_attribute_equals(:part, :seed)
    end
  end
end
