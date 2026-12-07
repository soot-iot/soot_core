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
  fail validation and reporting them with line numbers.
* `SootCore.Device` — the unit. Drives the state machine:

      unprovisioned → bootstrapped → operational ⇄ quarantined
                                          ↓
                                       retired

* `SootCore.DeviceShadow` — durable backing for the device shadow
  (`desired` / `reported` maps; version counter; `last_reported_at`).
  Updates replace the whole map. The MQTT wire format is defined in
  `ash_mqtt`.
* `SootCore.EnrollmentToken` — single-use bootstrap credential. Plaintext
  is exposed once via `record.__metadata__[:plaintext_token]`; the stored
  row only holds the SHA-256 hash. A consumed or expired token no longer
  resolves.

### Using your own resource modules

A host application declares its own modules (typically on
`AshPostgres.DataLayer`), applies the matching `SootCore.Resource.*`
extension, and registers them:

```elixir
config :soot_core,
  tenant: MyApp.Tenant,
  serial_scheme: MyApp.SerialScheme,
  production_batch: MyApp.ProductionBatch,
  device: MyApp.Device,
  device_shadow: MyApp.DeviceShadow,
  enrollment_token: MyApp.EnrollmentToken
```

The plugs and `import_csv/3` resolve the modules through
`SootCore.tenant/0`, `SootCore.device/0` and friends. Policies are not
injected by the extensions: each module carries its own `policies` block.

## Plugs

* `SootCore.Plug.Enroll` — `POST /enroll`. Reads the bootstrap mTLS
  identity from `conn.assigns.ash_pki_actor` (set by `AshPki.Plug.MTLS`),
  looks up the `EnrollmentToken`, signs the CSR with the tenant's issuing
  CA, transitions the device to `:operational`, consumes the token and
  returns the operational certificate and chain. A replayed, expired or
  unknown token yields `403 invalid_token`; a token minted for another
  device yields `403 token_device_mismatch`; a device that is not in
  `:bootstrapped` state yields `409`.
* `SootCore.Plug.MTLS.Resolver` — mounted after `AshPki.Plug.MTLS`.
  Resolves the verified certificate to its `Device` row and assigns it as
  `conn.assigns.actor`.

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
* The default policies grant nothing to a `Device` actor. Resources that
  devices act on directly have to add their own policy for it.

## Installer

`mix igniter.install soot_core` registers `SootCore.Domain`, composes
`ash_postgres.install`, generates the six AshPostgres-backed resource
modules under `lib/<app>/` with the default policies, registers them under
`config :soot_core`, sets `config :ash, default_string_length_count:
:codepoints` if unset, and mounts `forward "/enroll", SootCore.Plug.Enroll`
behind a `:device_mtls` pipeline in the Phoenix router.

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

The tests run on the ETS-backed default resources and need no services.

## Out of scope

* Device groups beyond tenant (these live in `soot_segments`).
* Device-to-device relationships and fleet-wide actions.
* Merging shadow updates per key; an update replaces the whole map.

## License

MIT. See [LICENSE](LICENSE).
