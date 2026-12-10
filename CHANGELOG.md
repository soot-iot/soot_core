# Changelog

All notable changes to `soot_core` are documented here. The format
follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and
the project adheres to semantic versioning.

## [Unreleased]

### Changed
- The primary `:read` action of `Device` supports offset pagination
  (countable, not required): a caller that passes `page:` gets a
  page and can ask for the count, everyone else gets every row as
  before. A table over the resource (`soot_admin`) now reads one page
  instead of the whole fleet.

### Fixed
- `unquarantine` always moved a device to `:operational`. A device
  quarantined before it had enrolled (`:bootstrapped`) came back as
  `:operational` without an operational certificate and could no longer
  enroll. It now returns to the state it was quarantined in:
  `:operational` if the device has an `operational_certificate_id`
  (written only by `enroll`), `:bootstrapped` otherwise. The transition
  in `SootCore.Device.Lifecycle` is `from: :quarantined, to:
  [:operational, :bootstrapped]`; an app generated earlier takes the
  fragment from the library and needs no change or migration. A resource
  with its own `state_machine` block has to allow both targets.
- `Device.last_seen_at` was never written: the `touch` action existed
  and nothing called it, so the attribute (and anything sorted by it,
  such as the admin device table) stayed empty for a device that was
  uploading. `SootCore.Plug.MTLS.Resolver` now stamps a resolved device
  whose `last_seen_at` is empty or older than `:touch_after` seconds
  (default 60, `false` to disable), as the `:mtls_resolver` system
  actor. A failed stamp is logged and does not fail the request.

### Tests
- An admin of the device's tenant can quarantine and unquarantine it;
  another tenant's admin and non-admins are refused every lifecycle
  action.

### Dependencies
- `ash ~> 3.40` (3.40.1 fixes CVE-2026-118894 and CVE-2026-141127, which
  affect 3.39). The generated-app CI job runs on Postgres 19 with
  `ash_postgres ~> 2.16`.

### Security
- MQTT identity is bound to the certificate. The broker ACLs isolate
  devices by MQTT username (tenant id) and client id (device id), both
  chosen by the client, and nothing tied them to the client
  certificate, whose subject was whatever the device wrote in its CSR:
  any enrolled device could connect as any other.
  - `SootCore.Plug.Enroll` issues the operational certificate with
    subject `/O=<tenant_id>/CN=<device_id>` and ignores the CSR's
    subject (needs ash_pki's `issue` `:subject` argument). Devices
    enrolled before this carry the old subject and are denied by the
    broker endpoint until they enroll again.
  - New `SootCore.Plug.BrokerAuth` (`POST /broker/auth`), an endpoint
    for EMQX's HTTP authenticator, and `SootCore.BrokerAuth.decide/1`,
    the decision as a function: allow only when the certificate's CN is
    the client id, its O is the username, and they name an
    `:operational` device of an `:active` tenant whose operational
    certificate on file is active and carries that subject; `ignore`
    when no certificate was presented. The endpoint requires
    `authorization: Bearer <config :soot_core, :broker_auth_secret>`
    (at least 32 bytes) and answers 503 without a configured secret.
  - `Device.bootstrap` refuses a certificate whose subject has the
    operational form.
  - The installer mounts the endpoint under `scope "/broker"` and reads
    the secret from `SOOT_BROKER_AUTH_SECRET` in `config/runtime.exs`
    (`:prod`).
  - README "MQTT identity" describes the binding for EMQX and states
    that Mosquitto without a plugin does not enforce per-device
    isolation.

### Fixed
- `mix soot_core.install` run again after a generated resource was
  deleted generates it again, and queued a second
  `ash.codegen install_soot_core`: two migrations of one name, which Ecto
  refuses to run. The name now gets a numeric suffix
  (`install_soot_core_2`, `_3`, ...) when a migration carrying it exists
  in `priv/<repo>/migrations`.
- `mix soot_core.install` queued no codegen of its own: its tables got
  a migration only because the composed `ash_pki.install` queued one,
  and none on an application that already had the PKI. It now queues
  `mix ash.codegen install_soot_core` when it generated resources. That
  one migration holds the fleet tables and, on a first install, the PKI
  tables; the `initialize` of `ash_postgres.install` and the
  `install_ash_pki` it stands in for are removed, and a second run
  queues nothing.
- `SootCore.Plug.Enroll` behind an endpoint whose `Plug.Parsers` parses
  JSON: the body had already been read, so the request was `400
  invalid_body`. The plug now uses `conn.body_params` when the body was
  parsed.

### Changed
- `SootCore.Plug.MTLS.Resolver` does not resolve the devices of a tenant
  that is `:suspended` or `:archived` (403, reason
  `{:tenant_not_active, status}`), and loads `:tenant` on the assigned
  device.
- The installer's `:device_mtls` pipeline also runs
  `SootCore.Plug.MTLS.Resolver, require_device: :assign_only`.
- Default policies: `:mtls_resolver` may read tenants and
  `:device_shadow_writer` may read devices.
- `SootCore.Plug.Enroll` is atomic and single-use. It claims the token
  first, then issues the certificate, then transitions the device, as
  one unit: a transaction when the token, device and certificate
  resources all support one, otherwise a node-local per-device lock with
  explicit undo (revoke the certificate, release the token). It used to
  issue, transition and only then consume, without any of that, so a
  late failure left an orphaned certificate and concurrent requests with
  one token could both enroll.
- `EnrollmentToken.consume` is a conditional write: it succeeds only
  while the stored row is unused and unexpired, and fails with
  `Ash.Error.Changes.StaleRecord` otherwise (it used to look only at the
  struct it was handed, and did not check expiry). It uses the same
  change as `AshPki.EnrollmentToken` (`AshPki.Changes.ConsumeEnrollmentToken`).
  New action `release` undoes a claim.
- `Device.enroll` is a conditional write on `state == :bootstrapped`.
- `SootCore.Plug.Enroll` responses: a malformed or badly signed CSR is
  `400 invalid_csr` (was `500 issuance_failed`); a failed token claim is
  `403 invalid_token`, `409 token_already_used` is gone; 5xx bodies
  carry only `error`, the reason is logged instead of sent to the device.
- The default policies live in one place: the `Spark.Dsl.Fragment`s
  `SootCore.DefaultPolicies.{Tenant,SerialScheme,ProductionBatch,Device,DeviceShadow,EnrollmentToken}`.
  The library resources and the modules `mix soot_core.install`
  generates both use `fragments: [...]` instead of carrying a copy of
  the `policies` block.
- The device state machine lives in the fragment
  `SootCore.Device.Lifecycle`, which also brings in `AshStateMachine`.
  `SootCore.Device` and the generated device module use it instead of
  each declaring the `state_machine` block.
- An `:operational` `Device` actor may now read its own `Device` row,
  its own `Tenant` row and its own `DeviceShadow` (check:
  `SootCore.Policies.OperationalDevice`). Before, no default policy
  admitted a device actor at all. Devices in any other state, and all
  writes by devices, stay forbidden.
- `.formatter.exs` exports `locals_without_parens` for the options of
  the `soot_core do ... end` section, so `import_deps: [:soot_core]`
  (which the installer adds) has an effect.
- Targets Elixir 1.20 / OTP 29 (`elixir: "~> 1.18"`). Dependency lines
  raised to ash `~> 3.39`, ash_state_machine `~> 0.3`, plug `~> 1.20`,
  igniter `~> 0.9`.
- `SootCore.SerialScheme.parse/2` and `validate/2` require the batch and
  sequence components to be digits of exactly the scheme's widths
  (`{:error, :wrong_component_width}` otherwise). Unpadded or signed
  components used to be accepted.
- `SootCore.ProductionBatch.import_csv/3` reports a row whose `metadata`
  column is not a JSON object as `{line, :invalid_metadata}` instead of
  raising, and returns `{:error, :empty_csv}` for an empty blob.
- `SootCore.Plug.Enroll` rejects a device that is not `:bootstrapped`
  with 409 before issuing a certificate, and answers 413 to a body over
  64 KiB instead of crashing.
- `mix soot_core.install` sets `config :ash, default_string_length_count:
  :codepoints` in the host application when it is unset.

### Fixed
- An admin creating a `DeviceShadow` raised on data layers without
  transactions (the tenant check was a filter on the `device`
  relationship, which cannot be applied to a row that does not exist
  yet). Creation is now checked against the device row.
- `mix soot_core.install` generated resources that named
  `SootCore.Domain` without being listed in it, so `mix ash.codegen`
  never saw them and an installed application got no tables. It now
  generates the domain `<App>.Fleet` listing the six resources and
  registers that in `:ash_domains` (instead of `SootCore.Domain`).
- `mix soot_core.install` after `mix ash_pki.install` found
  `<App>.EnrollmentToken` already there (the PKI's own token), skipped
  its own, and registered the wrong resource under
  `config :soot_core, enrollment_token:`. The device token is now
  generated as `<App>.DeviceEnrollmentToken`, table
  `device_enrollment_tokens`.
- The generated `:device_mtls` pipeline authenticated against the
  ETS-backed `AshPki.Certificate`, which holds none of the application's
  certificates. It now passes `certificate: <App>.Certificate`, and the
  installer composes `ash_pki.install` so that module exists.
- `Device.retire` revokes the device's bootstrap and operational
  certificates, as the `SootCore.Device` documentation always said it
  did. It used to change the state only.
- `SootCore.Plug.MTLS.Resolver` no longer resolves an enrolled device
  from its bootstrap certificate; only a `:bootstrapped` device is found
  by it.
- `ProductionBatch.import_csv/3` refuses a batch that is not `:open`
  with `{:error, {:batch_not_open, status}}`. A closed batch used to
  keep accepting devices.
- The mount example in `SootCore.Plug.Enroll`'s documentation called
  `Plug.Builder.compile/1`, which does not exist.
- `SootCore.Plug.Enroll` issued certificates without an actor, which
  ash_pki's policies forbid, so every enrollment answered 500. It now
  acts as the `:issuer` system actor, resolves the certificate resources
  through `AshPki.certificate/0` and `AshPki.certificate_authority/0`,
  and always returns the issuing CA in `chain_pem`.

### Removed
- `priv/credo/checks/no_authorize_false.ex` (`SootCore.Credo.NoAuthorizeFalse`).
  `.credo.exs` now uses `AshPki.Credo.NoAuthorizeFalse`, which ships
  compiled with `ash_pki`.
- `mix soot_core.install --example` / `-e`. The flag did nothing.
  `mix soot.install` may still pass `--example` through; it is ignored.
- `SootCore.Application` and its empty supervisor. `soot_core` no longer
  starts an application callback module.

### Added
- `SootCore.Plug.Enroll` responds with `tenant_id`, `serial` and
  `identity_uri` next to `device_id`, and the operational certificate
  carries the URI SAN `urn:soot:tenant:<tenant_id>:device:<device_id>`
  (`identity_uri/2`, `parse_identity_uri/1`). The README section "MQTT
  identity" says what a broker can and cannot take from the certificate.
- `SootCore.Shadows`: `fetch/2`, `put_reported/3` (as the
  `:device_shadow_writer` system actor, for an operational device of the
  named tenant) and `put_desired/3` (as the given actor).
- `SootCore.DeviceShadow.Notifier`, attached by the `DeviceShadow`
  extension: calls `config :soot_core, shadow_desired_subscribers:
  [{mod, fun, args}]` when a shadow's `desired` changes.
- `SootCore.Policies.ShadowOfOwnTenantDevice`.
- `test/integration/generated_app.sh`: runs the installer in a generated
  application, creates the tables and checks enrollment (single,
  concurrent, failing mid-way), the device actor policies, retire and
  CSV import on Postgres. CI runs it as the `generated-app` job.
- `mix soot_core.install` now generates AshPostgres-backed consumer
  resource modules for all six soot_core resources (`Tenant`,
  `SerialScheme`, `ProductionBatch`, `Device`, `DeviceShadow`,
  `EnrollmentToken`) under `lib/<app>/` and registers them in
  `config/config.exs` under `:soot_core, <key>:`. The installer
  composes `ash_postgres.install` to wire the consumer's Repo and the
  `:ash_postgres` dep. The library's own concrete defaults stay on
  `Ash.DataLayer.Ets` for the soot_core test suite; consumer projects
  always boot against AshPostgres, which is mandatory in the soot
  stack.
