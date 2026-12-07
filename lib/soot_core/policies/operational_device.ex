defmodule SootCore.Policies.OperationalDevice do
  @moduledoc """
  Simple check: the actor is a `Device` row in state `:operational`.

  "A `Device` row" means a struct of a resource that applies the
  `SootCore.Resource.Device` extension, so it holds for `SootCore.Device`
  and for a host application's own device module alike. That is the
  actor `SootCore.Plug.MTLS.Resolver` assigns.

  Only `:operational` devices pass. A `:bootstrapped` device may only
  enroll (which does not go through its own actor), and `:quarantined`
  and `:retired` devices are refused, which is what makes quarantine a
  kill switch. The state is read from the actor struct, i.e. as of the
  moment the resolver loaded it for the request.

      policies do
        bypass [action_type(:read), SootCore.Policies.OperationalDevice] do
          authorize_if expr(device_id == ^actor(:id))
        end
      end
  """

  use Ash.Policy.SimpleCheck

  @impl true
  def describe(_opts), do: "actor is an operational device"

  @impl true
  def match?(%module{state: :operational}, _context, _opts), do: device_resource?(module)
  def match?(_actor, _context, _opts), do: false

  @doc "Whether `module` is a resource applying `SootCore.Resource.Device`."
  @spec device_resource?(module()) :: boolean()
  def device_resource?(module) when is_atom(module) do
    Ash.Resource.Info.resource?(module) and
      SootCore.Resource.Device in Ash.Resource.Info.extensions(module)
  end
end
