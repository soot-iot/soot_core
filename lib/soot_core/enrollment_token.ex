defmodule SootCore.EnrollmentToken do
  @moduledoc """
  Default `EnrollmentToken` resource shipped with `soot_core`.

  Single-use bootstrap credential, scoped to a single device.

  The token plaintext is shown exactly once at mint time via
  `Ash.Resource.get_metadata(record, :plaintext_token)`. The DB stores
  only the SHA-256 hash.

  `consume/1` claims the token. The condition (unused, unexpired) is part
  of the write, so on a database it is one `UPDATE ... WHERE`, and of
  several concurrent claims exactly one succeeds; the rest fail with
  `Ash.Error.Changes.StaleRecord`. `Ash.DataLayer.Ets`, which this
  default module uses, checks and writes in two steps, so there
  concurrent callers have to be serialised by the caller;
  `SootCore.Plug.Enroll` does that. `release/1` undoes a claim and exists
  for that plug's failure handling.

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
