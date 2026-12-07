# Options of the `soot_core do ... end` section that the
# `SootCore.Resource.*` extensions add to a resource.
spark_locals_without_parens = [
  device: 1,
  device_shadow: 1,
  production_batch: 1,
  serial_scheme: 1,
  tenant: 1
]

[
  import_deps: [:ash, :ash_state_machine],
  inputs: ["{mix,.formatter}.exs", "{config,lib,test}/**/*.{ex,exs}"],
  locals_without_parens: spark_locals_without_parens,
  export: [
    locals_without_parens: spark_locals_without_parens
  ]
]
