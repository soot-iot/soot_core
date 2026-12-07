defmodule SootCore.Plug.Enroll do
  @moduledoc """
  Device enrollment endpoint.

  Mount it behind `AshPki.Plug.MTLS`. In a Phoenix router (this is what
  `mix soot_core.install` generates):

      pipeline :device_mtls do
        plug AshPki.Plug.MTLS, require_known_certificate: true
      end

      scope "/" do
        pipe_through :device_mtls
        forward "/enroll", SootCore.Plug.Enroll
      end

  or in plain Plug:

      defmodule MyApp.EnrollPipeline do
        use Plug.Builder

        plug AshPki.Plug.MTLS
        plug SootCore.Plug.Enroll
      end

  The device authenticates with its bootstrap cert (mTLS), POSTs a JSON
  body of:

      {"token": "<enrollment token plaintext>", "csr_pem": "-----BEGIN CERT REQ-----..."}

  On success the response is a 200 JSON body:

      {
        "certificate_pem": "-----BEGIN CERTIFICATE-----...",
        "chain_pem":       "<leaf>\\n<intermediate>",
        "device_id":       "<uuid>",
        "tenant_id":       "<uuid>",
        "serial":          "<device serial>",
        "identity_uri":    "urn:soot:tenant:<tenant uuid>:device:<device uuid>",
        "state":           "operational"
      }

  `certificate_pem` is the operational certificate, `chain_pem` the same
  certificate followed by the tenant's issuing CA certificate. `device_id`
  and `tenant_id` are what the device needs to fill the backend's topic
  patterns (`tenants/:tenant_id/devices/:device_id/...`).

  ## Identity in the operational certificate

  The certificate gets a URI subject alternative name,
  `urn:soot:tenant:<tenant_id>:device:<device_id>` (`identity_uri/2`,
  `parse_identity_uri/1`); the response repeats it as `identity_uri`.
  Its subject is `/O=<tenant_id>/CN=<device_id>`
  (`SootCore.BrokerAuth.subject/2`). Both are written by the backend:
  the subject and any SAN the CSR asks for are ignored, only its public
  key is used. The subject is what an MQTT broker reports to
  `SootCore.Plug.BrokerAuth`, which binds the MQTT client id and
  username to it; see the README section "MQTT identity". On the HTTP
  side `SootCore.Plug.MTLS.Resolver` identifies a device by the
  certificate row, not by parsing names.

  The device row's bootstrap_certificate_id must match the cert presented at
  the TLS layer; that link binds the token to the calling device.

  ## Atomicity

  A request is first checked without writing anything: the token must be
  active and minted for the calling device, the device `:bootstrapped`,
  its tenant active with an issuing CA, and the CSR well-formed and
  correctly self-signed. Then three writes happen as one unit:

    1. claim the token (`consume`), a conditional write that succeeds
       only while the token is unused and unexpired;
    2. issue the operational certificate;
    3. move the device to `:operational` (`enroll`), a conditional write
       that succeeds only while the device is still `:bootstrapped`.

  Either all three take effect or none does:

    * When the token, device and certificate resources all sit on a data
      layer with transactions (AshPostgres), the three run in one
      transaction and any failure rolls it back.
    * Otherwise (the ETS defaults) the plug holds a node-local lock on
      the device for the duration and undoes by hand what already
      happened: the certificate is revoked with reason `:cessation_of_operation`
      and the token claim is released. If undoing itself fails, that is
      logged as an error; what is left behind is then a spent token or a
      revoked certificate, never a live certificate without a device.

  The token is single-use. Of any number of concurrent requests carrying
  the same token, or different tokens for the same device, exactly one
  enrolls; the others get 403 `invalid_token` or 409 `transition_failed`.
  A replay after a successful enrollment yields 403 `invalid_token`. A
  request that fails does not spend the token.

  ## Responses

  | Status | `error` | When |
  | --- | --- | --- |
  | 200 | | enrolled |
  | 400 | `invalid_body`, `missing_fields`, `invalid_csr` | malformed request |
  | 401 | `mtls_required`, `unknown_cert` | no verified client certificate, or one not on file |
  | 403 | `invalid_token` | unknown, expired or already used token |
  | 403 | `token_device_mismatch` | token minted for another device |
  | 403 | `tenant_inactive` | the device's tenant is suspended or archived |
  | 405 | `method_not_allowed` | not a POST |
  | 409 | `transition_failed` | device is not (or no longer) `:bootstrapped` |
  | 413 | `body_too_large` | body over 64 KiB |
  | 500 | `tenant_misconfigured`, `issuance_failed`, `internal_error` | server side |

  The certificate and its issuing CA are resolved through
  `AshPki.certificate/0` and `AshPki.certificate_authority/0`, so a host
  application's registered PKI resources are used.
  """

  @behaviour Plug
  import Plug.Conn

  require Logger

  alias AshPki.Plug.MTLS.Actor

  @max_body_bytes 64 * 1024
  @stage {__MODULE__, :stage}

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%Plug.Conn{method: "POST"} = conn, _opts) do
    with {:ok, %Actor{} = actor} <- fetch_actor(conn),
         {:ok, body} <- read_json_body(conn),
         {:ok, token, csr_pem} <- parse_body(body),
         :ok <- check_csr(csr_pem),
         {:ok, et} <- find_token(token),
         {:ok, device} <- load_device(actor, et),
         :ok <- check_enrollable(device),
         {:ok, tenant} <- load_tenant(device),
         {:ok, device, leaf, chain} <- commit(et, device, tenant, csr_pem) do
      respond(conn, 200, %{
        certificate_pem: leaf.certificate_pem,
        chain_pem: chain,
        device_id: device.id,
        tenant_id: device.tenant_id,
        serial: device.serial,
        identity_uri: identity_uri(device.tenant_id, device.id),
        state: Atom.to_string(device.state)
      })
    else
      {:error, reason} -> error_response(conn, reason)
    end
  end

  def call(conn, _opts) do
    error_response(conn, :method_not_allowed)
  end

  @identity_prefix "urn:soot:tenant:"

  @doc """
  The URI subject alternative name an operational certificate carries:
  `urn:soot:tenant:<tenant_id>:device:<device_id>`.
  """
  @spec identity_uri(String.t(), String.t()) :: String.t()
  def identity_uri(tenant_id, device_id) when is_binary(tenant_id) and is_binary(device_id),
    do: @identity_prefix <> tenant_id <> ":device:" <> device_id

  @doc """
  The inverse of `identity_uri/2`.

      iex> SootCore.Plug.Enroll.parse_identity_uri("urn:soot:tenant:t1:device:d1")
      {:ok, %{tenant_id: "t1", device_id: "d1"}}

      iex> SootCore.Plug.Enroll.parse_identity_uri("urn:other")
      :error
  """
  @spec parse_identity_uri(String.t()) ::
          {:ok, %{tenant_id: String.t(), device_id: String.t()}} | :error
  def parse_identity_uri(@identity_prefix <> rest) do
    case String.split(rest, ":device:") do
      [tenant_id, device_id] when tenant_id != "" and device_id != "" ->
        {:ok, %{tenant_id: tenant_id, device_id: device_id}}

      _ ->
        :error
    end
  end

  def parse_identity_uri(_), do: :error

  defp fetch_actor(%Plug.Conn{assigns: %{ash_pki_actor: %Actor{} = actor}}), do: {:ok, actor}
  defp fetch_actor(_), do: {:error, :missing_mtls_actor}

  # Behind a Phoenix endpoint `Plug.Parsers` has usually read a JSON body
  # already; the parsed map is then in `conn.body_params`.
  defp read_json_body(%Plug.Conn{body_params: %{"_json" => _}}),
    do: {:error, :invalid_json_body}

  defp read_json_body(%Plug.Conn{body_params: %{} = body})
       when not is_struct(body) and map_size(body) > 0,
       do: {:ok, body}

  defp read_json_body(conn) do
    with {:ok, raw, _conn} <- Plug.Conn.read_body(conn, length: @max_body_bytes),
         {:ok, body} when is_map(body) <- Jason.decode(raw) do
      {:ok, body}
    else
      {:more, _partial, _conn} -> {:error, :body_too_large}
      _ -> {:error, :invalid_json_body}
    end
  end

  defp parse_body(%{"token" => token, "csr_pem" => csr})
       when is_binary(token) and is_binary(csr),
       do: {:ok, token, csr}

  defp parse_body(_), do: {:error, :missing_required_fields}

  defp find_token(token) do
    case SootCore.enrollment_token().find_active(token, actor: enroller()) do
      {:ok, et} -> {:ok, et}
      {:error, _} -> {:error, :invalid_or_expired_token}
    end
  end

  defp load_device(%Actor{certificate_id: nil}, _et),
    do: {:error, :bootstrap_cert_not_on_file}

  defp load_device(%Actor{certificate_id: cert_id}, et) do
    require Ash.Query

    SootCore.device()
    |> Ash.Query.filter(bootstrap_certificate_id == ^cert_id and id == ^et.device_id)
    |> Ash.read_one(actor: enroller())
    |> case do
      {:ok, nil} -> {:error, :token_device_mismatch}
      {:ok, device} -> {:ok, device}
      {:error, _} -> {:error, :device_lookup_failed}
    end
  end

  defp check_enrollable(%{state: :bootstrapped}), do: :ok

  defp check_enrollable(%{state: state}),
    do: {:error, {:device_transition_failed, {:invalid_state, state}}}

  defp load_tenant(device) do
    case Ash.get(SootCore.tenant(), device.tenant_id, actor: enroller()) do
      {:ok, %{status: :active, issuing_ca_id: ca_id} = tenant}
      when not is_nil(ca_id) ->
        {:ok, tenant}

      {:ok, %{status: status}} when status != :active ->
        {:error, {:tenant_not_active, status}}

      {:ok, %{issuing_ca_id: nil}} ->
        {:error, :tenant_has_no_issuing_ca}

      {:error, _} ->
        {:error, :tenant_lookup_failed}
    end
  end

  defp check_csr(csr_pem) do
    with {:ok, csr} <- X509.CSR.from_pem(csr_pem),
         true <- X509.CSR.valid?(csr) do
      :ok
    else
      _ -> {:error, :invalid_csr}
    end
  rescue
    _ -> {:error, :invalid_csr}
  end

  # ── the three writes, as one unit ────────────────────────────────────

  defp commit(et, device, tenant, csr_pem) do
    resources = [SootCore.enrollment_token(), SootCore.device(), AshPki.certificate()]
    steps = fn -> run_steps(et, device, tenant, csr_pem) end

    result =
      if Enum.all?(resources, &Ash.DataLayer.data_layer_can?(&1, :transact)) do
        in_transaction(resources, steps)
      else
        with_device_lock(device.id, fn -> compensating(steps) end)
      end

    with {:error, reason, _undo} <- result, do: {:error, reason}
  end

  # Returns `{:ok, device, leaf, chain}` or `{:error, reason, undo}` where
  # `undo` lists what already happened, most recent first.
  defp run_steps(et, device, tenant, csr_pem) do
    with {:ok, claimed} <-
           step(:claim, [], fn ->
             SootCore.enrollment_token().consume(et, actor: enroller())
           end),
         {:ok, {leaf, chain}} <-
           step(:issue, [release: claimed], fn ->
             issue_operational_cert(tenant, device, csr_pem)
           end),
         {:ok, device} <-
           step(:transition, [revoke: leaf, release: claimed], fn ->
             SootCore.device().enroll(device, leaf.id, actor: enroller())
           end) do
      Process.put(@stage, :commit)
      {:ok, device, leaf, chain}
    end
  end

  # Runs one step. A raise becomes an error so that what already happened
  # can still be undone. A throw is left alone: inside a transaction that
  # is how a failed action rolls the transaction back.
  defp step(stage, undo, fun) do
    Process.put(@stage, stage)

    result =
      try do
        fun.()
      rescue
        exception -> {:error, exception}
      end

    case result do
      {:ok, _} = ok -> ok
      {:error, reason} -> {:error, classify(stage, reason), undo}
    end
  end

  defp classify(:claim, reason) do
    if stale?(reason), do: :invalid_or_expired_token, else: {:token_claim_failed, reason}
  end

  defp classify(:issue, reason), do: {:cert_issuance_failed, reason}

  defp classify(:transition, reason) do
    if stale?(reason),
      do: {:device_transition_failed, :no_longer_bootstrapped},
      else: {:device_write_failed, reason}
  end

  defp classify(_stage, reason), do: {:transaction_failed, reason}

  defp in_transaction(resources, steps) do
    failure = {__MODULE__, :failure}

    outcome =
      try do
        Ash.transaction(resources, fn ->
          with {:error, _reason, _undo} = failed <- steps.() do
            # `Ash.transaction/2` wraps whatever the rollback carries into
            # an Ash error; keep the reason on the side.
            Process.put(failure, failed)
            Ash.DataLayer.rollback(resources, :enrollment_failed)
          end
        end)
      rescue
        exception -> {:error, exception}
      end

    case {outcome, Process.delete(failure), Process.delete(@stage)} do
      {{:ok, {:ok, _device, _leaf, _chain} = ok}, _, _} -> ok
      {{:error, _}, {:error, _reason, _undo} = failed, _} -> failed
      # An action that fails inside a transaction rolls it back itself;
      # the stage says which one it was.
      {{:error, error}, nil, stage} -> {:error, classify(stage, error), []}
    end
  end

  # ETS (and any data layer without transactions) checks an update's
  # condition and writes in two steps, so concurrent enrollments of one
  # device are serialised here. The lock is local to this node, as ETS is.
  defp with_device_lock(device_id, fun) do
    :global.trans({{__MODULE__, device_id}, self()}, fun, [node()])
  end

  defp compensating(steps) do
    with {:error, reason, undo} <- steps.() do
      Enum.each(undo, &undo(&1, reason))
      {:error, reason, []}
    end
  after
    Process.delete(@stage)
  end

  defp undo({:revoke, leaf}, cause) do
    fn ->
      AshPki.certificate().revoke(leaf, %{reason: :cessation_of_operation}, actor: issuer())
    end
    |> attempt()
    |> log_undo("revoke operational certificate #{leaf.id}", cause)
  end

  defp undo({:release, token}, cause) do
    fn -> SootCore.enrollment_token().release(token, actor: enroller()) end
    |> attempt()
    |> log_undo("release enrollment token #{token.id}", cause)
  end

  defp attempt(fun) do
    fun.()
  rescue
    exception -> {:error, exception}
  catch
    kind, value -> {:error, {kind, value}}
  end

  defp log_undo({:ok, _}, _what, _cause), do: :ok

  defp log_undo({:error, error}, what, cause) do
    Logger.error(
      "enroll failed (#{inspect(cause)}) and could not #{what}: #{inspect(error)}. " <>
        "It needs manual cleanup."
    )
  end

  defp issue_operational_cert(tenant, device, csr_pem) do
    ca_id = tenant.issuing_ca_id

    attrs = %{
      template: :client,
      validity_days: 90,
      subject: SootCore.BrokerAuth.subject(device.tenant_id, device.id),
      subject_alt_names: [{:uri, identity_uri(device.tenant_id, device.id)}]
    }

    with {:ok, ca} <- Ash.get(AshPki.certificate_authority(), ca_id, actor: issuer()),
         {:ok, leaf} <- AshPki.certificate().issue(ca_id, csr_pem, attrs, actor: issuer()) do
      {:ok, {leaf, leaf.certificate_pem <> ca.certificate_pem}}
    end
  end

  defp stale?(%Ash.Error.Changes.StaleRecord{}), do: true
  defp stale?(%{errors: errors}) when is_list(errors), do: Enum.any?(errors, &stale?/1)
  defp stale?(%{error: error}), do: stale?(error)
  defp stale?(_), do: false

  defp enroller, do: SootCore.Actors.system(:enroller)

  # ash_pki's policies admit the `:issuer` part for reading the CA and
  # creating the certificate.
  defp issuer, do: SootCore.Actors.system(:issuer)

  defp respond(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
    |> halt()
  end

  # A 5xx reason can carry changesets and exceptions; it goes to the log,
  # not to the device.
  defp error_response(conn, reason) do
    case status_for(reason) do
      {status, code} when status >= 500 ->
        Logger.error("enroll failed: #{inspect(reason)}")
        respond(conn, status, %{error: code})

      {status, code} ->
        Logger.info("enroll rejected: #{inspect(reason)}")
        respond(conn, status, %{error: code, reason: inspect(reason)})
    end
  end

  defp status_for(:method_not_allowed), do: {405, "method_not_allowed"}
  defp status_for(:missing_mtls_actor), do: {401, "mtls_required"}
  defp status_for(:bootstrap_cert_not_on_file), do: {401, "unknown_cert"}
  defp status_for(:invalid_json_body), do: {400, "invalid_body"}
  defp status_for(:body_too_large), do: {413, "body_too_large"}
  defp status_for(:missing_required_fields), do: {400, "missing_fields"}
  defp status_for(:invalid_csr), do: {400, "invalid_csr"}
  defp status_for(:invalid_or_expired_token), do: {403, "invalid_token"}
  defp status_for(:token_device_mismatch), do: {403, "token_device_mismatch"}
  defp status_for(:tenant_has_no_issuing_ca), do: {500, "tenant_misconfigured"}
  defp status_for({:tenant_not_active, _}), do: {403, "tenant_inactive"}
  defp status_for({:cert_issuance_failed, _}), do: {500, "issuance_failed"}
  defp status_for({:device_transition_failed, _}), do: {409, "transition_failed"}
  defp status_for({:device_write_failed, _}), do: {500, "internal_error"}
  defp status_for({:token_claim_failed, _}), do: {500, "internal_error"}
  defp status_for({:transaction_failed, _}), do: {500, "internal_error"}
  defp status_for(_), do: {500, "internal_error"}
end
