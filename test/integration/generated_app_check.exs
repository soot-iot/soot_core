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

_ = {d6, d7, d8}
