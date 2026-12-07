defmodule SootCore.Domain do
  @moduledoc """
  Ash domain of the ETS-backed default resources shipped with
  `soot_core` (`SootCore.Tenant`, `SootCore.Device`, ...).

  An application that owns its resources gives them a domain of its own
  that lists them; `mix soot_core.install` generates one. This domain
  sets `allow_unregistered? true`, so a resource elsewhere may name it
  and still compile, but a resource that is not listed in its domain is
  not found by anything that walks `:ash_domains`. In particular
  `mix ash.codegen` writes no migrations for it.
  """
  use Ash.Domain, otp_app: :soot_core, validate_config_inclusion?: false

  resources do
    allow_unregistered? true

    resource SootCore.Tenant
    resource SootCore.SerialScheme
    resource SootCore.ProductionBatch
    resource SootCore.Device
    resource SootCore.DeviceShadow
    resource SootCore.EnrollmentToken
  end
end
