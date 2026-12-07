defmodule SootCore.BrokerAuth do
  @moduledoc """
  Decides whether an MQTT connection may use the identity it claims.

  The backend's broker ACLs (`ash_mqtt`) isolate devices by MQTT username
  (the tenant id) and MQTT client id (the device id). Both are chosen by
  the client. A device proves who it is with its operational certificate,
  whose subject the backend sets at enrollment
  (`SootCore.Plug.Enroll`) to

      /O=<tenant_id>/CN=<device_id>

  `decide/1` takes what the broker saw (the claimed client id and
  username, and the common name and subject of the verified client
  certificate) and answers `:allow` only when all of this holds:

    * the certificate's subject is exactly an `O` and a `CN`, both
      lower-case UUIDs, and the `CN` equals the certificate common name
      the broker reports;
    * the client id equals that `CN`;
    * the username equals that `O`;
    * a `Device` with that id exists, is `:operational`, and belongs to
      that tenant;
    * the tenant is `:active`;
    * the device's operational certificate is on file, `:active`, within
      its validity period, and carries that same subject.

  Anything else is `{:deny, reason}`. A request that carries no
  certificate fields at all is `:ignore`: the client did not present a
  certificate, so it is not a device, and the broker should ask its next
  authenticator (backend users with passwords).

  `SootCore.Plug.BrokerAuth` exposes this over HTTP for EMQX. A plugin
  for another broker can call `decide/1` directly, from the backend node
  or over its own transport.

  ## What it relies on

  The broker must have verified the client certificate against the
  fleet's CAs before asking, and must report the subject of that
  certificate and nothing a client can type. The decision reads names,
  so it is only as good as the rule that no certificate under those CAs
  carries the subject of a device it does not belong to:

    * `SootCore.Plug.Enroll` ignores the subject in the CSR and writes
      the subject itself;
    * a device's bootstrap certificate is refused by the `bootstrap`
      action if its subject has the operational shape (an `O` and a `CN`
      that are both UUIDs), and a bootstrap certificate of any other
      shape never passes `decide/1`;
    * whoever can issue certificates under the fleet's CAs by other
      means (an admin running `mix ash_pki.gen.cert`) can mint any
      subject. That is the trust already placed in the CA.

  The broker reports names, not the certificate, so `decide/1` cannot
  tell a current operational certificate from an older one of the same
  device that has not expired yet. Both name the same device. To cut a
  single certificate off before it expires, the broker has to check the
  CRL; retiring or quarantining the device, or suspending its tenant,
  takes effect here at the next connection attempt.
  """

  require Ash.Query

  @type input :: %{optional(atom() | String.t()) => term()}
  @type decision :: :allow | :ignore | {:deny, reason :: term()}

  @uuid ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/

  @doc """
  The subject of a device's operational certificate.

      iex> SootCore.BrokerAuth.subject("t1", "d1")
      "/O=t1/CN=d1"
  """
  @spec subject(String.t(), String.t()) :: String.t()
  def subject(tenant_id, device_id) when is_binary(tenant_id) and is_binary(device_id),
    do: "/O=" <> tenant_id <> "/CN=" <> device_id

  @doc """
  Read the tenant id and device id out of a certificate subject.

  Accepts the OpenSSL one-line form (`/O=<tenant>/CN=<device>`) and the
  comma-separated form brokers report (`CN=<device>,O=<tenant>`), in
  either order. The subject must consist of exactly one `O` and one `CN`,
  each a lower-case UUID; anything else is `:error`.

      iex> SootCore.BrokerAuth.parse_subject(
      ...>   "CN=0b6d4f0e-7d0c-4c6e-9f55-0d2a5e4a9c11,O=5f0c2a52-3c1b-4f61-8a51-6f6f0c3f8a10"
      ...> )
      {:ok,
       %{
         tenant_id: "5f0c2a52-3c1b-4f61-8a51-6f6f0c3f8a10",
         device_id: "0b6d4f0e-7d0c-4c6e-9f55-0d2a5e4a9c11"
       }}

      iex> SootCore.BrokerAuth.parse_subject("/CN=device-17")
      :error
  """
  @spec parse_subject(term()) ::
          {:ok, %{tenant_id: String.t(), device_id: String.t()}} | :error
  def parse_subject(subject) when is_binary(subject) do
    attributes =
      subject
      |> String.split(["/", ","])
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.map(&String.split(&1, "=", parts: 2))

    with [[_, _], [_, _]] <- attributes,
         %{"O" => tenant_id, "CN" => device_id} <-
           Map.new(attributes, fn [key, value] -> {String.trim(key), String.trim(value)} end),
         true <- uuid?(tenant_id) and uuid?(device_id) do
      {:ok, %{tenant_id: tenant_id, device_id: device_id}}
    else
      _ -> :error
    end
  end

  def parse_subject(_), do: :error

  @doc """
  Decide on one connection attempt.

  `input` is a map with the keys `clientid`, `username`,
  `cert_common_name` and `cert_subject` (strings or atoms as keys; this
  is the JSON body EMQX's HTTP authenticator sends). Other keys are not
  read. A certificate field that is missing, `nil`, empty or the string
  `"undefined"` counts as absent.

  Returns `:allow`, `:ignore` (no certificate fields: not a device) or
  `{:deny, reason}`. Never raises: a failing lookup is a deny.
  """
  @spec decide(input()) :: decision()
  def decide(input) when is_map(input) do
    common_name = present(field(input, :cert_common_name))
    subject = present(field(input, :cert_subject))

    if is_nil(common_name) and is_nil(subject) do
      :ignore
    else
      with_certificate(field(input, :clientid), field(input, :username), common_name, subject)
    end
  rescue
    exception -> {:deny, {:lookup_failed, exception}}
  end

  def decide(_), do: {:deny, :malformed_request}

  defp with_certificate(client_id, username, common_name, subject) do
    with :ok <- check(uuid?(client_id), :client_id_not_a_device_id),
         :ok <- check(common_name == client_id, :client_id_is_not_certificate_cn),
         {:ok, %{tenant_id: tenant_id, device_id: device_id}} <- parsed(subject),
         :ok <- check(device_id == client_id, :client_id_is_not_subject_cn),
         :ok <- check(username == tenant_id, :username_is_not_certificate_tenant),
         {:ok, device} <- load_device(client_id),
         :ok <- check(device.tenant_id == tenant_id, :device_not_in_certificate_tenant),
         :ok <- check_state(device),
         :ok <- check_tenant(device),
         :ok <- check_certificate(device) do
      :allow
    else
      {:deny, _reason} = deny -> deny
    end
  end

  defp parsed(subject) do
    with :error <- parse_subject(subject), do: {:deny, :subject_not_operational}
  end

  defp load_device(device_id) do
    SootCore.device()
    |> Ash.Query.filter(id == ^device_id)
    |> Ash.Query.load(:tenant)
    |> Ash.read_one(actor: resolver())
    |> case do
      {:ok, nil} -> {:deny, :unknown_device}
      {:ok, device} -> {:ok, device}
      {:error, error} -> {:deny, {:lookup_failed, error}}
    end
  end

  defp check_state(%{state: :operational}), do: :ok
  defp check_state(%{state: state}), do: {:deny, {:device_not_operational, state}}

  defp check_tenant(%{tenant: %{status: :active}}), do: :ok
  defp check_tenant(%{tenant: %{status: status}}), do: {:deny, {:tenant_not_active, status}}
  defp check_tenant(_), do: {:deny, :tenant_not_found}

  defp check_certificate(%{operational_certificate_id: nil}),
    do: {:deny, :no_operational_certificate}

  defp check_certificate(device) do
    expected = {:ok, %{tenant_id: device.tenant_id, device_id: device.id}}

    case Ash.get(AshPki.certificate(), device.operational_certificate_id,
           actor: resolver(),
           not_found_error?: false
         ) do
      {:ok, nil} ->
        {:deny, :no_operational_certificate}

      {:ok, %{status: status}} when status != :active ->
        {:deny, {:certificate_not_active, status}}

      {:ok, certificate} ->
        cond do
          parse_subject(certificate.subject_dn) != expected ->
            {:deny, :operational_certificate_predates_identity_subject}

          DateTime.after?(DateTime.utc_now(), certificate.not_after) ->
            {:deny, :certificate_expired}

          true ->
            :ok
        end

      {:error, error} ->
        {:deny, {:lookup_failed, error}}
    end
  end

  defp check(true, _reason), do: :ok
  defp check(_, reason), do: {:deny, reason}

  defp uuid?(value), do: is_binary(value) and Regex.match?(@uuid, value)

  defp field(input, key) do
    case input do
      %{^key => value} -> value
      _ -> Map.get(input, Atom.to_string(key))
    end
  end

  defp present(value) when value in [nil, "", "undefined"], do: nil
  defp present(value), do: value

  defp resolver, do: SootCore.Actors.system(:mtls_resolver)
end
