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

      unprovisioned → bootstrapped → operational
                           ⇅              ⇅
                           └─ quarantined ─┘

  A `bootstrapped` or `operational` device can be quarantined.
  `quarantine` leaves the certificates valid and relies on the policies
  refusing the device. `unquarantine` returns the device to the state it
  was quarantined in: `operational` if it has enrolled (it has an
  `operational_certificate_id`), `bootstrapped` if it has not, so that
  it can still enroll. `retire` (from any of the three) revokes the
  certificates and is final.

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
  The 200 body is `certificate_pem`, `chain_pem` (leaf, then the issuing
  CA), `device_id`, `tenant_id`, `serial`, `identity_uri` and `state`.
  The certificate's subject is `/O=<tenant_id>/CN=<device_id>`; the
  CSR's subject is ignored.
* `SootCore.Plug.BrokerAuth` — `POST /broker/auth`, called by the MQTT
  broker (EMQX's HTTP authenticator) with a shared secret. Answers
  whether a client may use the MQTT client id and username it claims,
  given its certificate's subject. See "MQTT identity" below.
* `SootCore.Plug.MTLS.Resolver` — mounted after `AshPki.Plug.MTLS`.
  Resolves the verified certificate to its `Device` row and assigns it as
  `conn.assigns.actor` and `conn.assigns.soot_core_device`. A device is
  found by its operational certificate, or by its bootstrap certificate
  while it is still `:bootstrapped`. The devices of a tenant that is not
  `:active` (`Tenant.suspend`, `Tenant.archive`) do not resolve, so
  suspending a tenant cuts all of its devices off until `reactivate`.
  It also keeps the device's `last_seen_at` current: a resolved device
  whose stamp is empty or older than `:touch_after` seconds (default
  60; `false` to turn it off) is stamped with the `touch` action, so the
  attribute says when the device last presented its certificate, at the
  cost of at most one extra write per device per interval.
  When nothing resolves the plug answers 403, or with
  `require_device: :assign_only` passes the connection on unassigned;
  the installer's `:device_mtls` pipeline uses the latter because
  `/enroll` shares it.

## MQTT identity

The backend's topic patterns (`ash_mqtt`) look like
`tenants/:tenant_id/devices/:device_id/...`, and its generated broker
ACLs fill `:tenant_id` with the client's MQTT username and `:device_id`
with its MQTT client id. A device therefore connects with

| MQTT field | Value | Where the device gets it |
| --- | --- | --- |
| username | the tenant's id (UUID, lower case) | `tenant_id` in the enroll response |
| client id | the device's id (UUID, lower case) | `device_id` in the enroll response |

and presents its operational certificate. Username and client id are
whatever the client types, so the ACLs isolate devices only if the
broker refuses a client whose certificate does not belong to the ids it
claims.

### What the certificate says

Enrollment writes both names of the operational certificate itself and
takes nothing but the public key from the CSR:

* subject `/O=<tenant_id>/CN=<device_id>`
  (`SootCore.BrokerAuth.subject/2`, `parse_subject/1`);
* one URI subject alternative name,
  `urn:soot:tenant:<tenant_id>:device:<device_id>`
  (`SootCore.Plug.Enroll.identity_uri/2`, `parse_identity_uri/1`).

Bootstrap certificates come from elsewhere (a factory CA, an import) and
keep their own names. The `bootstrap` action refuses a certificate whose
subject is an `O` and a `CN` that are both UUIDs, so no bootstrap
certificate reads as an operational one.

### EMQX: bound by `SootCore.Plug.BrokerAuth`

`SootCore.Plug.BrokerAuth` is an endpoint for EMQX's HTTP authenticator.
EMQX verifies the client certificate on its TLS listener and then asks
the backend, per connection:

```
POST /broker/auth
authorization: Bearer <secret>
content-type: application/json

{"clientid": "${clientid}", "username": "${username}",
 "cert_common_name": "${cert_common_name}", "cert_subject": "${cert_subject}",
 "peerhost": "${peerhost}"}
```

| Answer (HTTP 200) | When |
| --- | --- |
| `{"result":"allow","is_superuser":false}` | the certificate subject is `O=<username>`, `CN=<clientid>`; that client id is a `Device` in state `:operational`, in that tenant; the tenant is `:active`; the device's operational certificate on file is active, unexpired and carries that subject |
| `{"result":"deny"}` | a certificate was presented and any of the above fails (also for an unreadable body) |
| `{"result":"ignore"}` | `cert_common_name` and `cert_subject` are both empty: no client certificate, so not a device; EMQX moves on to its next authenticator (backend users) |

Other statuses: 401 without the right `authorization` header, 405 for
anything but POST, 503 while no secret is configured.

```elixir
# router (mix soot_core.install writes this)
scope "/broker" do
  forward "/auth", SootCore.Plug.BrokerAuth
end

# config/runtime.exs
config :soot_core, broker_auth_secret: System.fetch_env!("SOOT_BROKER_AUTH_SECRET")
```

The secret is a string of at least 32 bytes shared with the broker and
compared in constant time. The endpoint decides nothing without it.
`SootCore.Plug.BrokerAuth.secret!/0` raises when it is missing; call it
from `Application.start/2` to refuse to boot. `ash_mqtt` generates the
matching EMQX authenticator configuration.

With this in place an enrolled device can connect only as itself: its
own client id, its own tenant as username. Quarantining or retiring a
device, or suspending its tenant, refuses its next connection.

What still has to be true on the broker:

* the device listener requires a client certificate and verifies it
  against the fleet's CAs. `ignore` means "no certificate"; on a
  listener that accepts clients without one, such a client reaches the
  next authenticator;
* `peer_cert_as_username` and `peer_cert_as_clientid` stay off, so the
  ACLs see the ids that were checked;
* no authenticator after this one lets devices in. EMQX treats a failed
  or unreachable HTTP authenticator as `ignore`; with nothing after it
  that accepts the client, the connection is refused;
* the broker reaches `/broker/auth` over a path devices cannot use, or
  over TLS.

What it does not do:

* It is asked at connect time. A session that is already open stays
  open when a device is quarantined or a tenant suspended; kick the
  client through the broker's API if it has to end now.
* It sees names, not the certificate. An older operational certificate
  of the same device passes until it expires, and a single revoked
  certificate is only refused once the device row's current certificate
  is the revoked one. Give the broker the CRL if single certificates
  must be cut off.
* Anyone who can issue certificates under the fleet's CAs by other means
  (an admin with `mix ash_pki.gen.cert`) can mint any subject.

### Mosquitto: not bound

Mosquitto has no built-in step that sees the certificate together with
the client id and the username. `use_identity_as_username` and
`use_subject_as_username` replace the username with the certificate's CN
or DN, which makes the username trustworthy but turns it into the device
id (or the whole subject) rather than the tenant id, and nothing ties the
client id to the certificate at all. So with Mosquitto and mTLS alone:

* you can rely on: only holders of an unexpired certificate from the
  fleet's CAs connect (plus revocation, if `crlfile` is kept current),
  and traffic is encrypted;
* you cannot rely on: any separation between devices or between
  tenants. Every connected device can pick any username and client id,
  and with them any other device's topics under the generated ACLs,
  including taking over its client id and its session.

Closing that gap takes a Mosquitto plugin that reads the client
certificate at authentication and asks the backend. The decision is
available as a function for exactly that:

```elixir
SootCore.BrokerAuth.decide(%{
  "clientid" => client_id,
  "username" => username,
  "cert_common_name" => cn,
  "cert_subject" => subject
})
#=> :allow | :ignore | {:deny, reason}
```

`soot_core` ships no such plugin. Until one is in place, treat a
Mosquitto deployment as a single trust zone: every enrolled device can
read and write what any other can.

Inside the backend, the HTTP side never parses names: the resolver maps
the certificate row to the device row.

## Device shadows

`DeviceShadow` holds two documents per device: `desired` (written by
the backend) and `reported` (written by the device), replaced as a
whole, with a `version` that counts the writes. `SootCore.Shadows`
addresses them by tenant id and device id, which is what a broker
bridge has in hand, and goes through the resource policies:

```elixir
# The device's side, as SootCore.Actors.system(:device_shadow_writer).
# The device must exist in that tenant and be :operational.
{:ok, %{desired: _, reported: _, version: _}} = SootCore.Shadows.fetch(tenant_id, device_id)
{:ok, state} = SootCore.Shadows.put_reported(tenant_id, device_id, %{"led" => "on"})

# The backend's side, as the acting admin of the device's tenant.
{:ok, state} = SootCore.Shadows.put_desired(device_id, %{"led" => "off"}, actor: admin)
```

`{:error, :unknown_device}` and `{:error, {:device_not_operational, state}}`
are the refusals. The row is created on first use. The two device-side
functions have the shape of `ash_mqtt`'s `AshMqtt.Shadow.Store`
callbacks (`soot_core` does not depend on `ash_mqtt`; the moduledoc
shows the adapter).

To learn that `desired` changed, by `put_desired/3` or by the
`update_desired` action directly, list functions in the application
environment:

```elixir
config :soot_core,
  shadow_desired_subscribers: [{MyApp.ShadowBridge, :desired_changed, []}]
```

Each is called after the change (after the commit, inside a
transaction) with
`%{tenant_id:, device_id:, desired:, reported:, version:}`; see
`SootCore.DeviceShadow.Notifier`.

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
  lists the parts it admits; `:mtls_resolver` reads devices and tenants,
  `:device_shadow_writer` reads devices and writes shadows. `SootCore.Actors.system/1` builds one.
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
  (`AshPki.Plug.MTLS` on the application's `Certificate` resource, then
  `SootCore.Plug.MTLS.Resolver, require_device: :assign_only`) and
  mounts `forward "/enroll", SootCore.Plug.Enroll` behind it. Plugs
  mounted in that scope find the device in
  `conn.assigns.soot_core_device` when the caller is one;
* adds `scope "/broker"` with `forward "/auth",
  SootCore.Plug.BrokerAuth`, outside `:device_mtls`, and reads
  `config :soot_core, broker_auth_secret:` from `SOOT_BROKER_AUTH_SECRET`
  in `config/runtime.exs` for `:prod`.

When it generated resources the installer runs `mix ash.codegen
install_soot_core` itself: one migration with the fleet tables and, on
a first install, the PKI tables (no `initialize`, no separate
`install_ash_pki`). Then `mix ash.setup` creates the tables. `test/integration/generated_app.sh` does all of this in a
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
