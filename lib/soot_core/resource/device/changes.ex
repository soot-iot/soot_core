defmodule SootCore.Resource.Device.Changes do
  @moduledoc false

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
