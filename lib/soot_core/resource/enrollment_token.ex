defmodule SootCore.Resource.EnrollmentToken do
  @moduledoc """
  `Ash.Resource` extension that injects the `SootCore` enrollment-token
  schema (attributes, identity, mint / consume / release / find_active actions, and
  the standard code interface) into a consumer-owned resource module.

  Tokens are stored hashed; the plaintext is returned exactly once on
  the result of `mint/3` via Ash resource metadata. `consume/1` stamps
  `used_at` with the condition "unused and unexpired" as part of the
  write, and `release/1` clears it again; see `SootCore.EnrollmentToken`.

  Usage and override semantics mirror `SootCore.Resource.Tenant`. Register
  via `config :soot_core, enrollment_token: MyApp.EnrollmentToken`.
  """

  use Spark.Dsl.Extension,
    transformers: [SootCore.Resource.EnrollmentToken.Transformers.Inject]
end
