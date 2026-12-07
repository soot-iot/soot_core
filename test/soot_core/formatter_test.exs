defmodule SootCore.FormatterTest do
  use ExUnit.Case, async: true

  @extensions [
    SootCore.Resource.Tenant,
    SootCore.Resource.SerialScheme,
    SootCore.Resource.ProductionBatch,
    SootCore.Resource.Device,
    SootCore.Resource.DeviceShadow,
    SootCore.Resource.EnrollmentToken
  ]

  test ".formatter.exs exports every option of the soot_core DSL section" do
    {config, _} = Code.eval_file(".formatter.exs")

    declared =
      for extension <- @extensions,
          section <- extension.sections(),
          {option, _} <- section.schema,
          uniq: true,
          do: {option, 1}

    assert declared != []
    assert Enum.sort(config[:locals_without_parens]) == Enum.sort(declared)
    assert Enum.sort(config[:export][:locals_without_parens]) == Enum.sort(declared)
  end

  test "a project importing :soot_core formats the DSL without parentheses" do
    {config, _} = Code.eval_file(".formatter.exs")

    source = """
    soot_core do
      tenant MyApp.Tenant
      production_batch MyApp.ProductionBatch
      device_shadow MyApp.DeviceShadow
      serial_scheme MyApp.SerialScheme
      device MyApp.Device
    end
    """

    formatted =
      source
      |> Code.format_string!(locals_without_parens: config[:export][:locals_without_parens])
      |> IO.iodata_to_binary()

    assert formatted <> "\n" == source
  end
end
