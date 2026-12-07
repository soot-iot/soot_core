defmodule SootCore.DeviceShadow.Notifier do
  @moduledoc """
  Tells the application when the desired state of a device shadow has
  changed, so that it can be sent to the device.

  The `SootCore.Resource.DeviceShadow` extension attaches this notifier
  to every shadow resource. After a create or update that changed
  `desired` (and, inside a transaction, only once it has committed) it
  calls each function listed in the application environment:

      config :soot_core,
        shadow_desired_subscribers: [{MyApp.ShadowBridge, :desired_changed, []}]

  with one event map put in front of the listed arguments:

      %{
        tenant_id: "<uuid>",
        device_id: "<uuid>",
        desired: %{...},
        reported: %{...},
        version: 3
      }

  `tenant_id` and `device_id` are the two values the backend's topic
  patterns need (`tenants/:tenant_id/devices/:device_id/...`). The
  function runs in the process that made the change. Its return value
  is ignored; if it raises, that is logged and the change stands.
  Without subscribers the notifier does nothing.

  A change of `reported` alone does not notify.
  """

  use Ash.Notifier

  require Logger

  @impl true
  def notify(%Ash.Notifier.Notification{action: %{type: type}} = notification)
      when type in [:create, :update] do
    with [_ | _] = subscribers <- subscribers(),
         true <- desired_changed?(type, notification),
         {:ok, event} <- event(notification.data) do
      Enum.each(subscribers, &call(&1, event))
    end

    :ok
  end

  def notify(_notification), do: :ok

  @doc false
  def subscribers,
    do: List.wrap(Application.get_env(:soot_core, :shadow_desired_subscribers, []))

  defp desired_changed?(:create, %{data: %{desired: desired}}), do: desired not in [nil, %{}]

  defp desired_changed?(:update, %{changeset: %Ash.Changeset{} = changeset}),
    do: Ash.Changeset.changing_attribute?(changeset, :desired)

  defp desired_changed?(_type, _notification), do: false

  defp event(shadow) do
    device = Ash.Resource.Info.related(shadow.__struct__, :device)

    case Ash.get(device, shadow.device_id, actor: SootCore.Actors.system(:device_shadow_writer)) do
      {:ok, %{tenant_id: tenant_id}} ->
        {:ok,
         %{
           tenant_id: tenant_id,
           device_id: shadow.device_id,
           desired: shadow.desired || %{},
           reported: shadow.reported || %{},
           version: shadow.version
         }}

      {:error, error} ->
        Logger.error(
          "device shadow #{shadow.id}: desired changed, but its device " <>
            "#{shadow.device_id} could not be read: #{inspect(error)}"
        )

        :error
    end
  end

  defp call({module, function, args}, event) do
    apply(module, function, [event | args])
  rescue
    exception ->
      Logger.error(
        "shadow_desired_subscribers: #{inspect(module)}.#{function} raised: " <>
          Exception.format(:error, exception, __STACKTRACE__)
      )
  end
end
