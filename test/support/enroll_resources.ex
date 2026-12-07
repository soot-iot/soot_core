defmodule SootCore.Test.Fault do
  @moduledoc """
  Failure injection for the enrollment tests.

  The test resources below run this change on every action. A test arms
  a fault with `arm/3`; the next matching action then fails before it
  writes (`:error`), raises before it writes (`:raise`), or is delayed
  (`{:sleep, ms}`, to widen race windows).
  """

  use Ash.Resource.Change

  @key {__MODULE__, :faults}

  def arm(kind, action, fault),
    do: :persistent_term.put(@key, Map.put(faults(), {kind, action}, fault))

  def disarm_all, do: :persistent_term.put(@key, %{})
  defp faults, do: :persistent_term.get(@key, %{})

  @impl true
  def change(changeset, opts, _context) do
    case Map.get(faults(), {opts[:kind], changeset.action.name}) do
      nil ->
        changeset

      {:sleep, ms} ->
        Ash.Changeset.before_action(changeset, fn changeset ->
          Process.sleep(ms)
          changeset
        end)

      :error ->
        Ash.Changeset.before_action(changeset, fn changeset ->
          Ash.Changeset.add_error(changeset, "injected fault")
        end)

      :raise ->
        Ash.Changeset.before_action(changeset, fn _changeset ->
          raise "injected fault"
        end)
    end
  end
end

defmodule SootCore.Test.EnrollResources do
  @moduledoc """
  Defines a token / device / certificate resource trio for the
  enrollment tests: the same extensions and policies as the defaults,
  plus `SootCore.Test.Fault`, on ETS either without transactions or in
  one shared `transaction_group`.
  """

  defmacro define(prefix, ets_opts) do
    prefix = Macro.expand(prefix, __CALLER__)

    quote do
      defmodule unquote(Module.concat(prefix, EnrollmentToken)) do
        @moduledoc false
        use Ash.Resource,
          otp_app: :soot_core,
          domain: SootCore.Domain,
          data_layer: Ash.DataLayer.Ets,
          authorizers: [Ash.Policy.Authorizer],
          extensions: [SootCore.Resource.EnrollmentToken],
          fragments: [SootCore.DefaultPolicies.EnrollmentToken]

        ets do
          unquote(ets_opts)
        end

        changes do
          change {SootCore.Test.Fault, kind: :token}
        end
      end

      defmodule unquote(Module.concat(prefix, Device)) do
        @moduledoc false
        use Ash.Resource,
          otp_app: :soot_core,
          domain: SootCore.Domain,
          data_layer: Ash.DataLayer.Ets,
          authorizers: [Ash.Policy.Authorizer],
          extensions: [SootCore.Resource.Device],
          fragments: [SootCore.Device.Lifecycle, SootCore.DefaultPolicies.Device]

        ets do
          unquote(ets_opts)
        end

        changes do
          change {SootCore.Test.Fault, kind: :device}
        end
      end

      defmodule unquote(Module.concat(prefix, Certificate)) do
        @moduledoc false
        use Ash.Resource,
          otp_app: :soot_core,
          domain: AshPki.Domain,
          data_layer: Ash.DataLayer.Ets,
          authorizers: [Ash.Policy.Authorizer],
          extensions: [AshPki.Resource.Certificate]

        ets do
          unquote(ets_opts)
        end

        changes do
          change {SootCore.Test.Fault, kind: :certificate}
        end

        policies do
          policy always() do
            access_type :strict
            authorize_if actor_attribute_equals(:part, :issuer)
            authorize_if actor_attribute_equals(:part, :mtls_resolver)
          end
        end
      end
    end
  end
end

defmodule SootCore.Test.Resources do
  @moduledoc false
  require SootCore.Test.EnrollResources

  # No transactions: the plug locks and compensates.
  SootCore.Test.EnrollResources.define(SootCore.Test.Plain, private?(false))

  # One transaction group: the plug runs a transaction.
  SootCore.Test.EnrollResources.define(
    SootCore.Test.Tx,
    transaction_group(:soot_core_enroll_test)
  )
end
