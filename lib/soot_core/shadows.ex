defmodule SootCore.Shadows do
  @moduledoc """
  Device shadow state by tenant id and device id: what a bridge between
  a message broker and `SootCore.device_shadow/0` needs.

  A device's shadow is two documents (maps): `desired`, written by the
  backend, and `reported`, written by the device. This module works on
  the configured shadow and device resources and always goes through
  their policies:

    * `fetch/2` and `put_reported/3` are the device's side. They act as
      `SootCore.Actors.system(:device_shadow_writer)`, which the default
      policies let read devices and write shadows. The caller vouches
      that the request really comes from that device of that tenant
      (for MQTT: the broker's ACL on the topic). Both check that the
      device exists, belongs to the tenant and is `:operational`.
    * `put_desired/3` is the backend's side and takes the actor of the
      person or process making the change; the default policies admit
      an admin of the device's tenant.

  The shadow row is created on first use. Documents are replaced as a
  whole. To hear about changes of `desired`, see
  `SootCore.DeviceShadow.Notifier`.

  ## As an `AshMqtt.Shadow.Store`

  `soot_core` does not depend on `ash_mqtt`; the two callbacks of its
  store behaviour map directly:

      @behaviour AshMqtt.Shadow.Store

      def fetch(_resource, %{tenant_id: tenant_id, device_id: device_id}),
        do: SootCore.Shadows.fetch(tenant_id, device_id)

      def put_reported(_resource, %{tenant_id: tenant_id, device_id: device_id}, reported),
        do: SootCore.Shadows.put_reported(tenant_id, device_id, reported)
  """

  @type state :: %{desired: map(), reported: map(), version: non_neg_integer()}
  @type device_error :: :unknown_device | {:device_not_operational, atom()}

  @doc """
  The stored documents of one device's shadow.

  A device without a shadow row yet has two empty documents and version
  0. `{:error, :unknown_device}` when there is no such device in that
  tenant (or either id is not a UUID).
  """
  @spec fetch(String.t(), String.t()) :: {:ok, state()} | {:error, device_error() | term()}
  def fetch(tenant_id, device_id) do
    with {:ok, device} <- operational_device(tenant_id, device_id),
         {:ok, shadow} <- read(device.id, writer()) do
      {:ok, state(shadow)}
    end
  end

  @doc """
  Replace the reported document of one device's shadow and return the
  state afterwards. Creates the shadow row if the device has none.
  """
  @spec put_reported(String.t(), String.t(), map()) ::
          {:ok, state()} | {:error, device_error() | term()}
  def put_reported(tenant_id, device_id, reported) when is_map(reported) do
    with {:ok, device} <- operational_device(tenant_id, device_id),
         {:ok, shadow} <- ensure(device.id, writer()),
         {:ok, shadow} <- shadow_resource().update_reported(shadow, reported, actor: writer()) do
      {:ok, state(shadow)}
    end
  end

  @doc """
  Replace the desired document of one device's shadow and return the
  state afterwards. Creates the shadow row if the device has none.

  `opts[:actor]` is required and decides whether the change is allowed:
  the device must be readable by it (`{:error, :unknown_device}`
  otherwise) and the shadow writable. The device may be in any state,
  so that desired state can be prepared before a device enrolls.
  """
  @spec put_desired(String.t(), map(), keyword()) :: {:ok, state()} | {:error, term()}
  def put_desired(device_id, desired, opts) when is_map(desired) do
    actor = Keyword.fetch!(opts, :actor)

    with {:ok, device} <- device(device_id, actor),
         {:ok, shadow} <- ensure(device.id, actor),
         {:ok, shadow} <- shadow_resource().update_desired(shadow, desired, actor: actor) do
      {:ok, state(shadow)}
    end
  end

  defp operational_device(tenant_id, device_id) do
    case device(device_id, writer()) do
      {:ok, %{tenant_id: ^tenant_id, state: :operational} = device} -> {:ok, device}
      {:ok, %{tenant_id: ^tenant_id, state: state}} -> {:error, {:device_not_operational, state}}
      _ -> {:error, :unknown_device}
    end
  end

  defp device(device_id, actor) do
    with true <- is_binary(device_id),
         {:ok, _} <- Ash.Type.cast_input(Ash.Type.UUID, device_id, []),
         {:ok, %{} = device} <-
           Ash.get(SootCore.device(), device_id, actor: actor, not_found_error?: false) do
      {:ok, device}
    else
      _ -> {:error, :unknown_device}
    end
  end

  defp read(device_id, actor),
    do: shadow_resource().for_device(device_id, actor: actor, not_found_error?: false)

  # Two first reports arriving at once both try to create the row. On a
  # data layer with a real unique index the loser reads what the winner
  # created; ETS checks the identity and inserts in two steps, so there
  # the creation is serialised per device on this node (as ETS is local).
  defp ensure(device_id, actor) do
    with {:ok, nil} <- read(device_id, actor) do
      :global.trans({{__MODULE__, device_id}, self()}, fn -> create(device_id, actor) end, [
        node()
      ])
    end
  end

  defp create(device_id, actor) do
    with {:ok, nil} <- read(device_id, actor),
         {:error, error} <- shadow_resource().create(device_id, %{}, actor: actor) do
      case read(device_id, actor) do
        {:ok, nil} -> {:error, error}
        other -> other
      end
    end
  end

  defp state(nil), do: %{desired: %{}, reported: %{}, version: 0}

  defp state(shadow),
    do: %{
      desired: shadow.desired || %{},
      reported: shadow.reported || %{},
      version: shadow.version
    }

  defp shadow_resource, do: SootCore.device_shadow()
  defp writer, do: SootCore.Actors.system(:device_shadow_writer)
end
