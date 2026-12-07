defmodule SootCore.EnrollmentToken do
  @moduledoc """
  Default `EnrollmentToken` resource shipped with `soot_core`.

  Single-use bootstrap credential, scoped to a single device.

  The token plaintext is shown exactly once at mint time via
  `Ash.Resource.get_metadata(record, :plaintext_token)`. The DB stores
  only the SHA-256 hash.

  `consume/1` claims the token. The condition (unused, unexpired) is part
  of the write, so of several concurrent claims exactly one succeeds; the
  rest fail with `Ash.Error.Changes.StaleRecord`. On a database that is
  one `UPDATE ... WHERE`; on `Ash.DataLayer.Ets`, which checks and writes
  in two steps, the action also takes a per-token lock. The
  implementation is `ash_pki`'s, shared with `AshPki.EnrollmentToken`.
  `release/1` undoes a claim and exists for `SootCore.Plug.Enroll`'s
  failure handling.

  `ash_pki` has its own `AshPki.EnrollmentToken` for bootstrap
  certificates, scoped by serial or batch. This one is bound to a device
  row and a tenant.

  The schema is provided by the `SootCore.Resource.EnrollmentToken`
  extension. This default uses `Ash.DataLayer.Ets`; production deployments
  override with their own resource module backed by `AshPostgres.DataLayer`
  and register it via `config :soot_core, enrollment_token:
  MyApp.EnrollmentToken`.
  """

  use Ash.Resource,
    otp_app: :soot_core,
    domain: SootCore.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [SootCore.Resource.EnrollmentToken],
    fragments: [SootCore.DefaultPolicies.EnrollmentToken]

  ets do
    private? false
  end
end
