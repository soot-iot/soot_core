# `soot_core`

Tenants, devices, batches, enrollment tokens, the device state machine, and
the multi-tenancy primitive used throughout the Soot framework.

Depends on [`ash_pki`](https://github.com/soot-iot/ash_pki) for
certificates and mTLS, and on `ash_state_machine` for the device lifecycle.

## Installation

```elixir
{:soot_core, github: "soot-iot/soot_core", branch: "main"}
```

Requires Elixir `~> 1.18`. Ash 3.39 and later refuse to compile resources
unless the host application picks how string length is counted, so the
host's `config/config.exs` needs:

```elixir
config :ash, default_string_length_count: :codepoints
```

`mix igniter.install soot_core` (or `mix soot_core.install`) does this for
you; see [Installer](#installer).

## Resources

Each resource ships as an `Ash.Resource` extension (`SootCore.Resource.*`)
that injects the attributes, identities, relationships, actions and code
interface, plus a default module (`SootCore.*`) that applies the extension
on `Ash.DataLayer.Ets` with a default set of policies.

* `SootCore.Tenant` — top-level isolation boundary. Owns an
  `issuing_ca_id` pointing at an `AshPki.CertificateAuthority`. Slug is
  unique and matches `~r/^[a-z][a-z0-9-]{1,62}$/`.
* `SootCore.SerialScheme` — describes how device serials are formatted:
  `prefix-batch-sequence[-luhn_check]`, with zero-padded batch and
  sequence components of fixed width. Plain-function helpers
  (`generate/3`, `parse/2`, `validate/2`) so callers don't need Ash to
  validate a serial during CSV import.
* `SootCore.ProductionBatch` — manufacturing batch. `import_csv/3`
  bulk-creates `Device` rows in `:unprovisioned` state, skipping rows that
  fail validation and reporting them with line numbers. Only an `:open`
  batch takes devices.
* `SootCore.Device` — the unit. Drives the state machine:

      unprovisioned → bootstrapped → operational ⇄ quarantined
                                          ↓
                                       retired

  `quarantine` leaves the certificates valid and relies on the policies
  refusing the device; `retire` revokes them.

* `SootCore.DeviceShadow` — durable backing for the device shadow
  (`desired` / `reported` maps; version counter; `last_reported_at`).
  Updates replace the whole map. The MQTT wire format is defined in
  `ash_mqtt`.
* `SootCore.EnrollmentToken` — single-use bootstrap credential. Plaintext
  is exposed once via `record.__metadata__[:plaintext_token]`; the stored
  row only holds the SHA-256 hash. A consumed or expired token no longer
  resolves. `consume` is a conditional write (unused and unexpired, as
  stored), so on a database concurrent claims cannot both succeed.

### Using your own resource modules

A host application declares its own modules (typically on
`AshPostgres.DataLayer`), applies the matching `SootCore.Resource.*`
extension, lists them in a domain of its own, and registers them. The
installer generates all of this.

```elixir
config :soot_core,
  tenant: MyApp.Tenant,
  serial_scheme: MyApp.SerialScheme,
  production_batch: MyApp.ProductionBatch,
  device: MyApp.Device,
  device_shadow: MyApp.DeviceShadow,
  enrollment_token: MyApp.DeviceEnrollmentToken
```

The plugs and `import_csv/3` resolve the modules through
`SootCore.tenant/0`, `SootCore.device/0` and friends. Give the modules
a domain that lists them: `SootCore.Domain` accepts unlisted resources,
but `mix ash.codegen` only writes migrations for resources it finds
through a registered domain.

The extensions inject the schema only. Two things come from
`Spark.Dsl.Fragment`s that the library's own resources and the
installer-generated ones share, so there is one definition of each:

* `SootCore.DefaultPolicies.<Resource>` holds the default policies.
* `SootCore.Device.Lifecycle` holds the device state machine (and brings
  in `AshStateMachine`).

```elixir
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
```

A `policies` block in the resource adds to the fragment's policies; to
replace them, drop the fragment and write the whole block yourself.
`import_deps: [:soot_core]` in `.formatter.exs` keeps the `soot_core do
... end` options free of parentheses.

## Plugs

* `SootCore.Plug.Enroll` — `POST /enroll`. Reads the bootstrap mTLS
  identity from `conn.assigns.ash_pki_actor` (set by `AshPki.Plug.MTLS`),
  checks the `EnrollmentToken`, the device and the CSR, then claims the
  token, signs the CSR with the tenant's issuing CA and moves the device
  to `:operational`, and returns the operational certificate and chain.
  Those three writes are all-or-nothing: one transaction where the data
  layer has them (AshPostgres), otherwise a per-device lock plus explicit
  undo (the certificate is revoked, the token claim released). The token
  is single-use, also under concurrency: of parallel requests with one
  token, or with several tokens for one device, exactly one enrolls. A
  replayed, expired or unknown token yields `403 invalid_token`; a token
  minted for another device yields `403 token_device_mismatch`; a device
  that is not in `:bootstrapped` state yields `409`; a malformed CSR
  yields `400 invalid_csr`. The moduledoc lists every response.
* `SootCore.Plug.MTLS.Resolver` — mounted after `AshPki.Plug.MTLS`.
  Resolves the verified certificate to its `Device` row and assigns it as
  `conn.assigns.actor`. A device is found by its operational certificate,
  or by its bootstrap certificate while it is still `:bootstrapped`.

## Actors and policies

Every default resource uses `Ash.Policy.Authorizer`. A call without an
actor is forbidden.

* An admin actor (any struct or map with `role: :admin` and a
  `tenant_id`) may do anything within its own tenant. The scoping is done
  by the filter checks `SootCore.Policies.SameTenant` (rows with a
  `tenant_id`) and `SootCore.Policies.OwnTenant` (the `Tenant` row itself).
* Library code acts as a `SootCore.Actors.System` actor whose `:part`
  names the subsystem (`:enroller`, `:batch_provisioner`,
  `:mtls_resolver`, `:device_shadow_writer`, `:seed`, ...). Each resource
  lists the parts it admits. `SootCore.Actors.system/1` builds one.
* A device actor is the `Device` row that `SootCore.Plug.MTLS.Resolver`
  assigns. While its state is `:operational` it may read its own
  `Device` row, its own `Tenant` row and its own `DeviceShadow`; it may
  not write anything and sees no other row. A device in any other state
  (`:bootstrapped`, `:quarantined`, `:retired`, ...) is refused
  everywhere, which is what makes quarantine a kill switch. Resources
  that devices write to have to add their own policy for it.

`SootCore.DefaultPolicies` documents the full matrix.

## Installer

`mix igniter.install soot_core` (or `mix soot_core.install`) sets an
application up on Postgres:

* composes `ash_postgres.install` and `ash_pki.install`;
* generates six AshPostgres-backed resource modules under `lib/<app>/`
  (`Tenant`, `SerialScheme`, `ProductionBatch`, `Device`, `DeviceShadow`,
  `DeviceEnrollmentToken`), each pulling in its `SootCore.DefaultPolicies`
  fragment, and the domain `<App>.Fleet` that lists them;
* registers the domain in `:ash_domains` and the modules under
  `config :soot_core`;
* sets `config :ash, default_string_length_count: :codepoints` if unset
  and imports `:soot_core` in `.formatter.exs`;
* in a Phoenix router, creates a `:device_mtls` pipeline
  (`AshPki.Plug.MTLS` on the application's `Certificate` resource) and
  mounts `forward "/enroll", SootCore.Plug.Enroll` behind it.

Then `mix ash.codegen install_soot_core && mix ash.setup` creates the
tables. `test/integration/generated_app.sh` does all of this in a
throwaway application and exercises the result on Postgres; CI runs it.

## Demo

```elixir
pki_admin = AshPki.Actors.admin()
seed = SootCore.Actors.system(:seed)

{:ok, root} =
  AshPki.CertificateAuthority.create_root("root", "/CN=acme root", %{}, actor: pki_admin)

{:ok, ca} =
  AshPki.CertificateAuthority.create_intermediate("acme-int", root.id, "/CN=acme int", %{},
    actor: pki_admin
  )

{:ok, tenant} = SootCore.Tenant.create("acme", "Acme Inc", %{issuing_ca_id: ca.id}, actor: seed)

{:ok, scheme} =
  SootCore.SerialScheme.create(tenant.id, "widget-v2", "ACME-EU-WIDGET", actor: seed)

{:ok, batch} = SootCore.ProductionBatch.create(tenant.id, scheme.id, "2026-W17-A", actor: seed)

csv = """
serial,model
ACME-EU-WIDGET-0001-000001,widget-v2
ACME-EU-WIDGET-0001-000002,widget-v2
"""

{:ok, %{inserted: 2, errors: []}} = SootCore.ProductionBatch.import_csv(batch.id, csv)
```

## Development

```sh
mix test
mix credo --strict
mix dialyzer
```

`mix test` runs on ETS-backed resources and needs no services. The
end-to-end mTLS test starts an HTTPS server (Bandit, a test-only
dependency) on a loopback port.

The installer and the Postgres code paths (transactions, SQL policy
filters) are covered by a script that needs a Postgres server it may
create a database on:

```sh
DATABASE_URL=ecto://postgres:postgres@127.0.0.1:5432/soot_core_generated_app \
  test/integration/generated_app.sh
```

## Out of scope

* Device groups beyond tenant (these live in `soot_segments`).
* Device-to-device relationships and fleet-wide actions.
* Merging shadow updates per key; an update replaces the whole map.

## License

MIT. See [LICENSE](LICENSE).
