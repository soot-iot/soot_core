defmodule SootCore.Resource.Device.Changes do
  @moduledoc false

  defmodule RefuseOperationalSubject do
    @moduledoc """
    Refuses a bootstrap certificate whose subject has the shape of an
    operational certificate's (`/O=<uuid>/CN=<uuid>`, see
    `SootCore.BrokerAuth`). Used by `bootstrap`.

    An MQTT broker identifies a device by the subject of its
    certificate. Bootstrap certificates are made outside enrollment (a
    factory CA, an import), so their names are not the backend's; one
    that happened to read as tenant and device id would be taken for
    that device's operational certificate.
    """
    use Ash.Resource.Change

    @impl true
    def change(changeset, _opts, _context) do
      Ash.Changeset.before_action(changeset, fn changeset ->
        case Ash.Changeset.get_attribute(changeset, :bootstrap_certificate_id) do
          nil -> changeset
          certificate_id -> check(changeset, certificate_id)
        end
      end)
    end

    defp check(changeset, certificate_id) do
      case Ash.get(AshPki.certificate(), certificate_id,
             actor: SootCore.Actors.system(:issuer),
             not_found_error?: false
           ) do
        {:ok, %{subject_dn: subject}} ->
          case SootCore.BrokerAuth.parse_subject(subject) do
            {:ok, _} ->
              Ash.Changeset.add_error(changeset,
                field: :bootstrap_certificate_id,
                message:
                  "the certificate's subject has the form of an operational certificate " <>
                    "(/O=<tenant id>/CN=<device id>) and cannot be a bootstrap certificate"
              )

            :error ->
              changeset
          end

        {:ok, nil} ->
          changeset

        {:error, error} ->
          Ash.Changeset.add_error(changeset, error)
      end
    end
  end

  defmodule ReturnFromQuarantine do
    @moduledoc """
    Moves a quarantined device back to the state it was quarantined in.
    Used by `unquarantine`.

    A device can be quarantined from `:operational` or from
    `:bootstrapped`. Which one it was is read from the row:
    `operational_certificate_id` is written only by `enroll`, in the same
    write that moves the device to `:operational`, and is never cleared.
    A device that has it has enrolled and returns to `:operational`; one
    without it has not, and returns to `:bootstrapped`, where it can
    still enroll.
    """
    use Ash.Resource.Change

    @impl true
    def change(changeset, _opts, _context) do
      AshStateMachine.transition_state(changeset, target(changeset.data))
    end

    @doc "The state `unquarantine` moves this device to."
    @spec target(Ash.Resource.Record.t()) :: :operational | :bootstrapped
    def target(%{operational_certificate_id: nil}), do: :bootstrapped
    def target(%{operational_certificate_id: _}), do: :operational
  end

  defmodule RevokeCertificates do
    @moduledoc """
    Revokes the device's bootstrap and operational certificates before
    the device row is written. Used by `retire`.

    The certificates are revoked first: if the device write then fails,
    what remains is a device with revoked certificates, not a retired
    device with live ones. Inside a transaction both roll back together.
    A certificate id without a row, or a certificate that is not
    `:active` any more, is left alone.
    """
    use Ash.Resource.Change

    @impl true
    def change(changeset, _opts, _context) do
      Ash.Changeset.before_action(changeset, fn changeset ->
        [:operational_certificate_id, :bootstrap_certificate_id]
        |> Enum.map(&Ash.Changeset.get_data(changeset, &1))
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()
        |> Enum.reduce(changeset, &revoke/2)
      end)
    end

    defp revoke(certificate_id, changeset) do
      actor = SootCore.Actors.system(:issuer)

      with {:ok, %{status: :active} = certificate} <-
             Ash.get(AshPki.certificate(), certificate_id, actor: actor, not_found_error?: false),
           {:error, error} <-
             AshPki.certificate().revoke(certificate, %{reason: :cessation_of_operation},
               actor: actor
             ) do
        Ash.Changeset.add_error(changeset, error)
      else
        {:error, error} -> Ash.Changeset.add_error(changeset, error)
        _revoked_or_absent -> changeset
      end
    end
  end
end
