defmodule SootCore.Actors do
  @moduledoc """
  Actor factory for `soot_core`.

  Three kinds of actor flow into Ash policy evaluation:

    * `Device` — the `SootCore.Device` (or operator override) row of a
      connected, enrolled fleet member. Cert verification produces
      this actor; policies that scope by device ownership pattern-match
      on the Device struct.

    * `System` — an internal subsystem with no end-user, scoped by a
      `:part` atom describing what it is doing (`:enroller`,
      `:registry_sync`, `:crl_publisher`, ...). Library code that
      previously passed `authorize?: false` now passes a `System`
      actor so policies can reason about it.

    * `User` — admin actors produced by `ash_authentication`. Pass
      through as-is; this module is the conventional entry point so
      operator code reads uniformly.

  Library code in `soot_core` always builds its system actors through
  this module; there is no configuration hook to swap it. Operator
  apps that generate their own `MyApp.Actors` (via `mix soot.install`)
  use that module in their own code only.

  `SootCore.DefaultPolicies` documents what each kind of actor may do
  on the `soot_core` resources. The actor contract shared by the Soot
  libraries is in
  [POLICY-SPEC](https://github.com/soot-iot/soot/blob/main/docs/POLICY-SPEC.md)
  in the `soot` repository.
  """

  alias SootCore.Actors.System

  @type system_part :: System.part()
  @type t :: System.t() | struct()

  @doc """
  Build a `System` actor for an internal subsystem.

  `part` enumerates which subsystem; pass `tenant_id` when the
  subsystem operates against a specific tenant (e.g. an enrollment
  flow scoped to one tenant's CA).
  """
  @spec system(system_part()) :: System.t()
  def system(part) when is_atom(part), do: %System{part: part}

  @spec system(system_part(), keyword() | binary() | nil) :: System.t()
  def system(part, tenant_id) when is_atom(part) and is_binary(tenant_id),
    do: %System{part: part, tenant_id: tenant_id}

  def system(part, nil) when is_atom(part), do: %System{part: part}

  def system(part, opts) when is_atom(part) and is_list(opts),
    do: %System{part: part, tenant_id: Keyword.get(opts, :tenant_id)}

  @doc """
  Pass-through for a Device-as-actor.

  Identity; it exists so call sites read uniformly across actor kinds.
  """
  @spec device(struct()) :: struct()
  def device(%_{} = device), do: device

  @doc """
  Pass-through for a User actor (typically an `ash_authentication`
  resource row). Identity.
  """
  @spec user(struct()) :: struct()
  def user(%_{} = user), do: user

  @doc """
  Build a stand-in admin actor for tests.

  In a generated app the admin actor is a `MyApp.Accounts.User` row
  with `role: :admin` and the user's `tenant_id`. Library tests don't
  have that resource, so this helper fabricates a plain struct with
  the same shape — `Ash.Policy.Authorizer` only reads `:role` and
  `:tenant_id` off the actor, so the struct module doesn't matter.
  """
  @spec admin(binary()) :: %{role: :admin, tenant_id: binary()}
  def admin(tenant_id) when is_binary(tenant_id),
    do: %{role: :admin, tenant_id: tenant_id}
end
