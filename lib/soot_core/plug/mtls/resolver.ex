defmodule SootCore.Plug.MTLS.Resolver do
  @moduledoc """
  Resolves the verified mTLS certificate to the matching `Device` row
  and assigns it as the request actor.

  Mount immediately after `AshPki.Plug.MTLS` on any pipeline that
  serves device-initiated requests (telemetry ingest, shadow updates,
  command acknowledgements, etc.):

      pipeline :device_mtls do
        plug AshPki.Plug.MTLS
        plug SootCore.Plug.MTLS.Resolver
      end

  On success the resolver assigns:

    * `conn.assigns.actor` — the `Device` struct, ready to pass to
      Ash actions (`actor: conn.assigns.actor`). This is what
      resource policies pattern-match on.

    * `conn.assigns.soot_core_device` — alias of the same value, for
      callers that prefer an explicit name.

  The cert-derived `AshPki.Plug.MTLS.Actor` stays in
  `conn.assigns.ash_pki_actor`. `SootCore.Plug.Enroll` works from that
  and does not need this resolver.

  ## Options

    * `:device` — the Device resource module to look up in.
      Defaults to whatever `SootCore.device/0` returns, which is the
      operator-overridable canonical Device.

    * `:require_device` — `:halt_with_403` (default), `:assign_only`,
      or `{:halt_with, fn conn, reason -> conn end}`. What to do when
      no device is resolved: answer 403 `device_actor_unresolved`,
      pass the connection on without `:actor` and `:soot_core_device`,
      or call the function. Use `:assign_only` on a pipeline that also
      serves `/enroll` or other routes that work without a device
      actor; each downstream plug then decides for itself.

    * `:touch_after` — seconds (default 60), or `false`. A resolved
      device whose `last_seen_at` is empty or older than this is
      stamped with the current time (the Device `touch` action, as
      `SootCore.Actors.system(:mtls_resolver)`), so `last_seen_at`
      says when the device last presented its certificate, to within
      this many seconds, at the cost of at most one extra write per
      device per interval. `false` never writes. A failed write is
      logged and does not fail the request.

  ## Lookup

  The certificate must be on file (`AshPki.Plug.MTLS` with
  `require_known_certificate: true`, its default). The resolver matches
  its id against `operational_certificate_id`, or against
  `bootstrap_certificate_id` while the device is still `:bootstrapped`.
  Once a device has enrolled, its bootstrap certificate no longer
  resolves to it. The lookup runs as
  `SootCore.Actors.system(:mtls_resolver)`.

  The device's tenant must be `:active`. The devices of a `:suspended`
  or `:archived` tenant do not resolve (reason
  `{:tenant_not_active, status}`), so suspending a tenant cuts off all
  of its devices at once, and `reactivate` brings them back. The
  assigned struct has its `:tenant` loaded.

  ## What the actor may do

  The resolver identifies the device; it does not judge its state. A
  `:quarantined` or `:retired` device is still assigned, and the
  policies then refuse it: the default policies
  (`SootCore.DefaultPolicies`) admit a device actor only in state
  `:operational`, and then only to read its own `Device`, `Tenant` and
  `DeviceShadow` rows. The struct is the row as loaded for this request.
  """

  @behaviour Plug
  import Plug.Conn
  require Ash.Query

  require Logger

  alias AshPki.Plug.MTLS.Actor

  @touch_after 60

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, opts) do
    require_mode = Keyword.get(opts, :require_device, :halt_with_403)
    device_module = Keyword.get(opts, :device, SootCore.device())

    with {:ok, %Actor{certificate_id: cert_id}} <- fetch_actor(conn),
         true <- is_binary(cert_id) || {:error, :unknown_certificate},
         {:ok, device} <- load_device(device_module, cert_id) do
      device = touch(device, Keyword.get(opts, :touch_after, @touch_after))

      conn
      |> assign(:actor, device)
      |> assign(:soot_core_device, device)
    else
      {:error, reason} -> handle_failure(conn, reason, require_mode)
    end
  end

  defp fetch_actor(%Plug.Conn{assigns: %{ash_pki_actor: %Actor{} = actor}}), do: {:ok, actor}
  defp fetch_actor(_), do: {:error, :missing_mtls_actor}

  defp load_device(device_module, cert_id) do
    device_module
    |> Ash.Query.filter(
      operational_certificate_id == ^cert_id or
        (bootstrap_certificate_id == ^cert_id and state == :bootstrapped)
    )
    |> Ash.Query.load(:tenant)
    |> Ash.read_one(actor: SootCore.Actors.system(:mtls_resolver))
    |> case do
      {:ok, nil} -> {:error, :no_matching_device}
      {:ok, %{tenant: %{status: :active}} = device} -> {:ok, device}
      {:ok, %{tenant: %{status: status}}} -> {:error, {:tenant_not_active, status}}
      {:ok, _device} -> {:error, :tenant_not_found}
      {:error, _} = err -> err
    end
  end

  # Keep `last_seen_at` current without writing on every request.
  defp touch(device, seconds) when is_integer(seconds) and seconds >= 0 do
    now = DateTime.utc_now()

    if is_nil(device.last_seen_at) or DateTime.diff(now, device.last_seen_at) >= seconds do
      device
      |> Ash.Changeset.for_update(:touch, %{}, actor: SootCore.Actors.system(:mtls_resolver))
      |> Ash.update()
      |> case do
        {:ok, touched} ->
          %{device | last_seen_at: touched.last_seen_at}

        {:error, error} ->
          Logger.warning(
            "soot_core: could not stamp last_seen_at of device #{device.id}: " <>
              Exception.message(error)
          )

          device
      end
    else
      device
    end
  end

  defp touch(device, _disabled), do: device

  defp handle_failure(conn, _reason, :assign_only), do: conn

  defp handle_failure(conn, reason, :halt_with_403) do
    body = Jason.encode!(%{error: "device_actor_unresolved", reason: inspect(reason)})

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(403, body)
    |> halt()
  end

  defp handle_failure(conn, reason, {:halt_with, fun}) when is_function(fun, 2) do
    fun.(conn, reason)
  end
end
