# Run inside the generated application by generated_app.sh, after the
# installer and the migrations. Everything here goes through the
# application's own Postgres-backed resources.
import Plug.Conn, only: [put_req_header: 3]

tenant = SootCore.tenant()
scheme = SootCore.serial_scheme()
batch = SootCore.production_batch()
device = SootCore.device()
shadow = SootCore.device_shadow()
token = SootCore.enrollment_token()
ca = AshPki.certificate_authority()
cert = AshPki.certificate()
repo = FleetHost.Repo

seed = SootCore.Actors.system(:seed)
enroller = SootCore.Actors.system(:enroller)
issuer = SootCore.Actors.system(:issuer)
pki_admin = AshPki.Actors.admin()

check = fn label, condition ->
  if condition do
    IO.puts("    ok: #{label}")
  else
    IO.puts("    FAILED: #{label}")
    System.halt(1)
  end
end

# -- what the installer generated ----------------------------------------
library = %{
  tenant => SootCore.Tenant,
  scheme => SootCore.SerialScheme,
  batch => SootCore.ProductionBatch,
  device => SootCore.Device,
  shadow => SootCore.DeviceShadow,
  token => SootCore.EnrollmentToken
}

strip = fn strip, term ->
  case term do
    %_{} = struct ->
      struct
      |> Map.from_struct()
      |> Map.drop([:__spark_metadata__, :__identifier__])
      |> Map.new(fn {k, v} -> {k, strip.(strip, v)} end)
      |> Map.put(:__struct__, struct.__struct__)

    list when is_list(list) ->
      Enum.map(list, &strip.(strip, &1))

    other ->
      other
  end
end

for {module, default} <- library do
  check.(
    "#{inspect(module)} is Postgres-backed, owned by FleetHost.Fleet, with the default policies",
    module != default and
      Ash.DataLayer.data_layer(module) == AshPostgres.DataLayer and
      Ash.Resource.Info.domain(module) == FleetHost.Fleet and
      Ash.Resource.Info.authorizers(module) == [Ash.Policy.Authorizer] and
      strip.(strip, Ash.Policy.Info.policies(module)) ==
        strip.(strip, Ash.Policy.Info.policies(default))
  )
end

check.(
  "the device token is FleetHost.DeviceEnrollmentToken",
  token == FleetHost.DeviceEnrollmentToken
)

check.(
  "token, device and certificate can share a transaction",
  Enum.all?([token, device, cert], &Ash.DataLayer.data_layer_can?(&1, :transact))
)

# -- a fleet ---------------------------------------------------------------
root = ca.create_root!("root", "/CN=fleet root", %{}, actor: pki_admin)

intermediate =
  ca.create_intermediate!("intermediate", root.id, "/CN=fleet intermediate", %{},
    actor: pki_admin
  )

doomed =
  ca.create_intermediate!("doomed", root.id, "/CN=doomed intermediate", %{}, actor: pki_admin)

acme = tenant.create!("acme", "Acme Inc", %{issuing_ca_id: intermediate.id}, actor: seed)
globex = tenant.create!("globex", "Globex", %{issuing_ca_id: doomed.id}, actor: seed)

acme_scheme = scheme.create!(acme.id, "widget", "ACME-WIDGET", actor: seed)
acme_batch = batch.create!(acme.id, acme_scheme.id, "2026-W50", actor: seed)

serials = for n <- 1..8, do: SootCore.SerialScheme.generate!(acme_scheme, 1, n)

csv =
  Enum.join(["serial,model" | Enum.map(serials, &"#{&1},widget-v2")] ++ ["not-a-serial,x"], "\n")

{:ok, imported} = SootCore.ProductionBatch.import_csv(acme_batch.id, csv)

check.(
  "import_csv inserted 8 devices and reported the bad row",
  imported.inserted == 8 and match?([{10, _}], imported.errors)
)

batch.close!(acme_batch, actor: seed)

check.(
  "a closed batch takes no more devices",
  SootCore.ProductionBatch.import_csv(acme_batch.id, csv) == {:error, {:batch_not_open, :closed}}
)

devices = device.for_tenant!(acme.id, actor: seed) |> Enum.sort_by(& &1.serial)
check.("8 unprovisioned devices are in Postgres", length(devices) == 8)

globex_device = device.create_unprovisioned!(globex.id, "GLOBEX-1", actor: seed)

csr = fn name ->
  X509.PrivateKey.new_ec(:secp256r1) |> X509.CSR.new("/CN=#{name}") |> X509.CSR.to_pem()
end

# Bootstrap certificate, bootstrapped device, enrollment token.
bootstrap = fn dev ->
  bootstrap_cert =
    cert.issue!(intermediate.id, csr.("bootstrap #{dev.serial}"), %{template: :client},
      actor: issuer
    )

  dev = device.bootstrap!(dev, bootstrap_cert.id, actor: enroller)
  shadow.create!(dev.id, actor: seed)
  %{device: dev, bootstrap_cert: bootstrap_cert}
end

mint = fn dev ->
  valid_until = DateTime.add(DateTime.utc_now(), 600, :second)
  minted = token.mint!(dev.tenant_id, dev.id, valid_until, actor: enroller)
  {minted.id, Ash.Resource.get_metadata(minted, :plaintext_token)}
end

mtls = AshPki.Plug.MTLS.init(certificate: cert)

# A request that passed mTLS with the given certificate.
authenticated = fn method, certificate_pem, body ->
  der = certificate_pem |> X509.Certificate.from_pem!() |> X509.Certificate.to_der()

  Plug.Test.conn(method, "/", body && Jason.encode!(body))
  |> put_req_header("content-type", "application/json")
  |> Plug.Test.put_peer_data(%{address: {203, 0, 113, 9}, port: 4711, ssl_cert: der})
  |> AshPki.Plug.MTLS.call(mtls)
end

enroll_request = fn %{bootstrap_cert: bootstrap_cert}, plaintext ->
  conn =
    authenticated.(:post, bootstrap_cert.certificate_pem, %{
      "token" => plaintext,
      "csr_pem" => csr.("operational")
    })

  false = conn.halted
  conn
end

enroll = fn conn ->
  conn = SootCore.Plug.Enroll.call(conn, [])
  {conn.status, Jason.decode!(conn.resp_body)}
end

at_once = fn conns ->
  tasks =
    for conn <- conns do
      Task.async(fn ->
        receive do
          :go -> enroll.(conn)
        end
      end)
    end

  Enum.each(tasks, &send(&1.pid, :go))
  Task.await_many(tasks, 60_000)
end

certificates = fn -> Ash.count!(cert, actor: pki_admin) end
reload = fn record -> Ash.get!(record.__struct__, record.id, actor: seed) end
token_used? = fn id -> not is_nil(Ash.get!(token, id, actor: enroller).used_at) end

[d1, d2, d3, d4, d5, d6, d7, d8] = Enum.map(devices, bootstrap)
foreign = bootstrap.(globex_device)

# -- enrollment -------------------------------------------------------------
{token_id, plaintext} = mint.(d1.device)
before = certificates.()
{status, body} = enroll.(enroll_request.(d1, plaintext))

check.(
  "a device enrolls: 200, operational, token spent, one certificate issued",
  status == 200 and body["state"] == "operational" and
    reload.(d1.device).state == :operational and token_used?.(token_id) and
    certificates.() == before + 1
)

body_d1 = body
operational_pem = body["certificate_pem"]

{status, body} = enroll.(enroll_request.(d1, plaintext))
check.("a replay is refused", {status, body["error"]} == {403, "invalid_token"})

{token_id, plaintext} = mint.(d2.device)
before = certificates.()
results = at_once.(for _ <- 1..20, do: enroll_request.(d2, plaintext))
statuses = results |> Enum.map(&elem(&1, 0)) |> Enum.frequencies()

check.(
  "20 parallel requests with one token: exactly one enrolls (#{inspect(statuses)})",
  statuses[200] == 1 and Map.get(statuses, 403, 0) + Map.get(statuses, 409, 0) == 19
)

check.(
  "... and exactly one certificate was issued, the one on the device row",
  certificates.() == before + 1 and token_used?.(token_id) and
    reload.(d2.device).state == :operational
)

tokens = for _ <- 1..20, do: mint.(d3.device)
before = certificates.()
results = at_once.(for {_id, plaintext} <- tokens, do: enroll_request.(d3, plaintext))
statuses = results |> Enum.map(&elem(&1, 0)) |> Enum.frequencies()

check.(
  "20 parallel requests with 20 tokens for one device: exactly one enrolls (#{inspect(statuses)})",
  statuses == %{200 => 1, 409 => 19}
)

check.(
  "... one certificate issued, one token spent",
  certificates.() == before + 1 and Enum.count(tokens, fn {id, _} -> token_used?.(id) end) == 1
)

# Issuance fails after the token was claimed: the tenant's issuing CA is
# revoked between the mTLS check and the enrollment.
{token_id, plaintext} = mint.(foreign.device)
conn = enroll_request.(foreign, plaintext)
ca.revoke!(doomed, actor: pki_admin)
before = certificates.()
{status, body} = enroll.(conn)

check.(
  "issuance fails: 500 without detail, and the token claim is rolled back",
  {status, body} == {500, %{"error" => "issuance_failed"}} and not token_used?.(token_id) and
    reload.(foreign.device).state == :bootstrapped and certificates.() == before
)

# The device write fails after the certificate was issued: a constraint
# that no row can satisfy as :operational.
repo.query!(
  "ALTER TABLE devices ADD CONSTRAINT blocks_enroll CHECK (state <> 'operational') NOT VALID"
)

{token_id, plaintext} = mint.(d4.device)
before = certificates.()
{status, body} = enroll.(enroll_request.(d4, plaintext))

check.(
  "the device write fails: 500, and neither the certificate nor the token claim survives",
  {status, body} == {500, %{"error" => "internal_error"}} and certificates.() == before and
    not token_used?.(token_id) and reload.(d4.device).state == :bootstrapped
)

repo.query!("ALTER TABLE devices DROP CONSTRAINT blocks_enroll")
{status, _body} = enroll.(enroll_request.(d4, plaintext))
check.("the same token then enrolls the device", status == 200 and token_used?.(token_id))

# -- the device as an actor ---------------------------------------------------
conn = authenticated.(:get, operational_pem, nil)
conn = SootCore.Plug.MTLS.Resolver.call(conn, SootCore.Plug.MTLS.Resolver.init([]))
actor = conn.assigns[:actor]

check.(
  "the operational certificate resolves to its device",
  not conn.halted and actor.__struct__ == device and actor.id == d1.device.id
)

conn = authenticated.(:get, d1.bootstrap_cert.certificate_pem, nil)
conn = SootCore.Plug.MTLS.Resolver.call(conn, SootCore.Plug.MTLS.Resolver.init([]))
check.("its bootstrap certificate no longer does", conn.halted and conn.status == 403)

forbidden? = &match?({:error, %Ash.Error.Forbidden{}}, &1)

check.(
  "an operational device sees its own device, tenant and shadow, and only those",
  match?({:ok, [%{id: id}]} when id == actor.id, Ash.read(device, actor: actor)) and
    match?({:ok, [%{slug: "acme"}]}, Ash.read(tenant, actor: actor)) and
    match?({:ok, [%{device_id: id}]} when id == actor.id, Ash.read(shadow, actor: actor))
)

check.(
  "... and no batch, scheme or token, and cannot write",
  forbidden?.(Ash.read(batch, actor: actor)) and forbidden?.(Ash.read(scheme, actor: actor)) and
    forbidden?.(Ash.read(token, actor: actor)) and forbidden?.(device.touch(actor, actor: actor)) and
    forbidden?.(device.retire(actor, actor: actor))
)

check.(
  "a bootstrapped device sees nothing",
  forbidden?.(Ash.read(device, actor: reload.(d5.device)))
)

quarantined = device.quarantine!(reload.(d2.device), actor: SootCore.Actors.admin(acme.id))
check.("a quarantined device sees nothing", forbidden?.(Ash.read(device, actor: quarantined)))

check.(
  "an admin of another tenant cannot quarantine it back",
  match?({:error, _}, device.unquarantine(quarantined, actor: SootCore.Actors.admin(globex.id)))
)

# A device quarantined before it enrolled goes back to :bootstrapped (it
# has no operational certificate and must still be able to enroll); one
# that had enrolled goes back to :operational.
acme_admin = SootCore.Actors.admin(acme.id)
d5_quarantined = device.quarantine!(reload.(d5.device), actor: acme_admin)
d5_released = device.unquarantine!(d5_quarantined, actor: acme_admin)

check.(
  "unquarantine returns a device that never enrolled to :bootstrapped",
  d5_quarantined.state == :quarantined and d5_released.state == :bootstrapped and
    is_nil(d5_released.operational_certificate_id)
)

d3_quarantined = device.quarantine!(reload.(d3.device), actor: acme_admin)
d3_released = device.unquarantine!(d3_quarantined, actor: acme_admin)

check.(
  "unquarantine returns an enrolled device to :operational",
  d3_quarantined.state == :quarantined and d3_released.state == :operational and
    d3_released.operational_certificate_id == d3_quarantined.operational_certificate_id
)

# -- what the enroll response and the certificate say -------------------------
{:ok, enrolled_leaf} = X509.Certificate.from_pem(body_d1["certificate_pem"])
identity_uri = "urn:soot:tenant:#{acme.id}:device:#{d1.device.id}"

check.(
  "the enroll response names device, tenant and serial, and the chain starts with the leaf",
  body_d1["device_id"] == d1.device.id and body_d1["tenant_id"] == acme.id and
    body_d1["serial"] == d1.device.serial and body_d1["identity_uri"] == identity_uri and
    String.starts_with?(body_d1["chain_pem"], body_d1["certificate_pem"])
)

check.(
  "the operational certificate carries the identity URI as its SAN",
  AshPki.PKI.subject_alt_names(enrolled_leaf) ==
    [{:uniformResourceIdentifier, to_charlist(identity_uri)}]
)

check.(
  "the operational certificate's subject is /O=<tenant id>/CN=<device id>, and so is the row's",
  X509.RDNSequence.to_string(X509.Certificate.subject(enrolled_leaf)) ==
    "/O=#{acme.id}/CN=#{d1.device.id}" and
    Ash.get!(cert, reload.(d1.device).operational_certificate_id, actor: issuer).subject_dn ==
      SootCore.BrokerAuth.subject(acme.id, d1.device.id)
)

# -- the broker authentication endpoint ---------------------------------------
# What EMQX's HTTP authenticator sends for a client that presented `leaf`.
broker_secret = Application.fetch_env!(:soot_core, :broker_auth_secret)

broker_body = fn tenant_id, device_id ->
  %{
    "clientid" => device_id,
    "username" => tenant_id,
    "cert_common_name" => device_id,
    "cert_subject" => "CN=#{device_id},O=#{tenant_id}",
    "peerhost" => "203.0.113.9"
  }
end

broker_auth = fn body, authorization ->
  conn =
    Plug.Test.conn(:post, "/broker/auth", Jason.encode!(body))
    |> put_req_header("content-type", "application/json")
    |> put_req_header("authorization", authorization)
    |> SootCore.Plug.BrokerAuth.call(SootCore.Plug.BrokerAuth.init([]))

  {conn.status, Jason.decode!(conn.resp_body)}
end

bearer = "Bearer " <> broker_secret
d1_body = broker_body.(acme.id, d1.device.id)

check.(
  "broker auth: an operational device claiming its own ids is allowed",
  broker_auth.(d1_body, bearer) == {200, %{"result" => "allow", "is_superuser" => false}}
)

check.(
  "broker auth: its certificate with another device's client id is denied",
  broker_auth.(%{d1_body | "clientid" => d3.device.id}, bearer) == {200, %{"result" => "deny"}}
)

check.(
  "broker auth: its certificate with another tenant's username is denied",
  broker_auth.(%{d1_body | "username" => globex.id}, bearer) == {200, %{"result" => "deny"}}
)

check.(
  "broker auth: a quarantined device and a bootstrapped device are denied",
  broker_auth.(broker_body.(acme.id, d2.device.id), bearer) == {200, %{"result" => "deny"}} and
    broker_auth.(broker_body.(acme.id, d5.device.id), bearer) == {200, %{"result" => "deny"}}
)

check.(
  "broker auth: no certificate fields is ignore (the broker's next authenticator decides)",
  broker_auth.(%{"clientid" => "ingest-1", "username" => "backend"}, bearer) ==
    {200, %{"result" => "ignore"}}
)

check.(
  "broker auth: without the shared secret nothing is decided",
  broker_auth.(d1_body, "Bearer wrong") == {401, %{"error" => "unauthorized"}}
)

check.(
  "broker auth: a suspended tenant's device is denied, and allowed again after reactivate",
  (
    suspended = tenant.suspend!(Ash.get!(tenant, acme.id, actor: seed), actor: seed)
    denied = broker_auth.(d1_body, bearer)
    tenant.reactivate!(suspended, actor: seed)

    denied == {200, %{"result" => "deny"}} and
      broker_auth.(d1_body, bearer) == {200, %{"result" => "allow", "is_superuser" => false}}
  )
)

# -- the :device_mtls pipeline as the installer writes it ---------------------
# AshPki.Plug.MTLS, then the resolver in :assign_only mode.
assign_only = SootCore.Plug.MTLS.Resolver.init(require_device: :assign_only)

pipeline = fn pem ->
  SootCore.Plug.MTLS.Resolver.call(authenticated.(:get, pem, nil), assign_only)
end

conn = pipeline.(operational_pem)

check.(
  "pipeline: an operational device is assigned as :actor and :soot_core_device",
  not conn.halted and conn.assigns.soot_core_device.id == d1.device.id and
    conn.assigns.soot_core_device.tenant_id == acme.id and
    conn.assigns.soot_core_device.state == :operational and
    conn.assigns.actor == conn.assigns.soot_core_device
)

conn = pipeline.(d5.bootstrap_cert.certificate_pem)

check.(
  "pipeline: a device still to enroll passes through, assigned as :bootstrapped",
  not conn.halted and conn.assigns.soot_core_device.state == :bootstrapped and
    match?(%AshPki.Plug.MTLS.Actor{}, conn.assigns.ash_pki_actor)
)

conn = pipeline.(d1.bootstrap_cert.certificate_pem)

check.(
  "pipeline: a certificate that is no device's passes through unassigned",
  not conn.halted and not Map.has_key?(conn.assigns, :soot_core_device) and
    not Map.has_key?(conn.assigns, :actor)
)

# -- tenant suspension ----------------------------------------------------------
suspended = tenant.suspend!(acme, actor: SootCore.Actors.admin(acme.id))
conn = pipeline.(operational_pem)
strict = SootCore.Plug.MTLS.Resolver.call(authenticated.(:get, operational_pem, nil), [])

check.(
  "a suspended tenant's devices do not resolve (unassigned, or 403 in the default mode)",
  not conn.halted and not Map.has_key?(conn.assigns, :soot_core_device) and
    strict.halted and strict.status == 403 and strict.resp_body =~ "tenant_not_active"
)

{_id, plaintext} = mint.(d7.device)
{status, body} = enroll.(enroll_request.(d7, plaintext))
check.("... and cannot enroll", {status, body["error"]} == {403, "tenant_inactive"})

tenant.reactivate!(suspended, actor: SootCore.Actors.admin(acme.id))

check.(
  "reactivating the tenant brings them back",
  pipeline.(operational_pem).assigns.soot_core_device.id == d1.device.id
)

# -- shadows by tenant and device id ---------------------------------------------
defmodule ShadowProbe do
  def desired_changed(event, pid), do: send(pid, {:desired_changed, event})
end

Application.put_env(:soot_core, :shadow_desired_subscribers, [
  {ShadowProbe, :desired_changed, [self()]}
])

{_id, plaintext} = mint.(d6.device)
{200, _} = enroll.(enroll_request.(d6, plaintext))
Ash.destroy!(shadow.for_device!(d6.device.id, actor: seed), actor: seed)
acme_admin = SootCore.Actors.admin(acme.id)
empty = %{desired: %{}, reported: %{}, version: 0}

check.(
  "Shadows.fetch: empty documents for an operational device without a shadow row",
  SootCore.Shadows.fetch(acme.id, d6.device.id) == {:ok, empty}
)

reports =
  1..8
  |> Task.async_stream(&SootCore.Shadows.put_reported(acme.id, d6.device.id, %{"n" => &1}))
  |> Enum.map(fn {:ok, result} -> result end)

check.(
  "Shadows.put_reported: 8 first reports at once all succeed and leave one row",
  Enum.all?(reports, &match?({:ok, _}, &1)) and
    match?({:ok, [_]}, Ash.read(shadow, actor: reload.(d6.device)))
)

check.(
  "Shadows refuses a device named under the wrong tenant, and one that is not operational",
  SootCore.Shadows.put_reported(globex.id, d6.device.id, %{}) == {:error, :unknown_device} and
    SootCore.Shadows.fetch(acme.id, d5.device.id) ==
      {:error, {:device_not_operational, :bootstrapped}}
)

check.(
  "Shadows.put_desired: an admin of another tenant is refused and nobody is notified",
  SootCore.Shadows.put_desired(d6.device.id, %{"led" => "on"},
    actor: SootCore.Actors.admin(globex.id)
  ) == {:error, :unknown_device} and
    not receive do
      {:desired_changed, _} -> true
    after
      0 -> false
    end
)

{:ok, state} = SootCore.Shadows.put_desired(d6.device.id, %{"led" => "on"}, actor: acme_admin)

event =
  receive do
    {:desired_changed, event} -> event
  after
    0 -> nil
  end

check.(
  "Shadows.put_desired: the tenant's admin sets it and the subscriber is told, with the tenant",
  state.desired == %{"led" => "on"} and
    match?(
      %{tenant_id: t, device_id: d, desired: %{"led" => "on"}, reported: %{"n" => _}}
      when t == acme.id and d == d6.device.id,
      event
    )
)

# An admin may also create a shadow row directly (checked after the insert,
# inside the transaction, on Postgres).
Ash.destroy!(shadow.for_device!(d6.device.id, actor: seed), actor: seed)

check.(
  "an admin creates a shadow for a device of its tenant, not for another tenant's",
  match?({:ok, _}, shadow.create(d6.device.id, actor: acme_admin)) and
    match?(
      {:error, %Ash.Error.Forbidden{}},
      shadow.create(d8.device.id, actor: SootCore.Actors.admin(globex.id))
    )
)

Application.delete_env(:soot_core, :shadow_desired_subscribers)

# -- retire -------------------------------------------------------------------
retired = device.retire!(reload.(d1.device), actor: SootCore.Actors.admin(acme.id))

statuses =
  for id <- [retired.bootstrap_certificate_id, retired.operational_certificate_id] do
    Ash.get!(cert, id, actor: pki_admin).status
  end

check.(
  "retire revokes both certificates of the device",
  retired.state == :retired and statuses == [:revoked, :revoked]
)

check.(
  "... after which the operational certificate is refused at mTLS",
  authenticated.(:get, operational_pem, nil).halted
)

check.(
  "... and the broker is told to deny the device",
  broker_auth.(d1_body, bearer) == {200, %{"result" => "deny"}}
)
