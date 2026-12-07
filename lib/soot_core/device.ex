defmodule SootCore.Device do
  @moduledoc """
  Default `Device` resource shipped with `soot_core`.

  A unit in the fleet.

  States (driven by `AshStateMachine`):

      unprovisioned → bootstrapped → operational ⇄ quarantined
                                          ↓
                                       retired

  - `unprovisioned`: row exists, no cert.
  - `bootstrapped`: bootstrap cert attached; the device may only call
    `/enroll`.
  - `operational`: operational cert in hand. As an actor the device may
    read its own row, tenant and shadow (`SootCore.DefaultPolicies`).
  - `quarantined`: a fast kill switch. The certificates stay valid, but
    the policies refuse the device as an actor.
  - `retired`: end-of-life. `retire` revokes the device's bootstrap and
    operational certificates (reason `:cessation_of_operation`); the row
    is retained for audit. Publishing a CRL is `ash_pki`'s business.

  The state machine itself is `SootCore.Device.Lifecycle`.

  The schema (attributes, identities, relationships, lifecycle actions) is
  provided by the `SootCore.Resource.Device` extension. This default uses
  `Ash.DataLayer.Ets` so the library's own tests, demos, and smoke tasks
  run without a Postgres dependency. Production deployments declare their
  own resource module backed by `AshPostgres.DataLayer` and register it
  via `config :soot_core, device: MyApp.Device` — see
  `SootCore.Resource.Device` for the full pattern.
  """

  use Ash.Resource,
    otp_app: :soot_core,
    domain: SootCore.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [SootCore.Resource.Device],
    fragments: [SootCore.Device.Lifecycle, SootCore.DefaultPolicies.Device]

  ets do
    private? false
  end
end
