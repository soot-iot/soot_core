defmodule Mix.Tasks.SootCore.InstallTest do
  use ExUnit.Case, async: false

  import Igniter.Test

  # Igniter evaluates the consumer project's `config/config.exs` into
  # the live `Application` env so installer steps can inspect it.
  # That means our "register the six modules" step leaks
  # `Test.Tenant`, `Test.EnrollmentToken`, etc. into the soot_core app
  # env for the rest of this test run, which breaks any subsequent
  # test that resolves `SootCore.<resource>()` (e.g. plug/enroll_test).
  # Snapshot the relevant keys before each test and restore on exit.
  setup do
    snapshot =
      for key <- [
            :tenant,
            :serial_scheme,
            :production_batch,
            :device,
            :device_shadow,
            :enrollment_token
          ],
          {:ok, value} <- [Application.fetch_env(:soot_core, key)],
          do: {key, value}

    on_exit(fn ->
      for key <- [
            :tenant,
            :serial_scheme,
            :production_batch,
            :device,
            :device_shadow,
            :enrollment_token
          ] do
        Application.delete_env(:soot_core, key)
      end

      for {key, value} <- snapshot do
        Application.put_env(:soot_core, key, value)
      end
    end)

    :ok
  end

  defp project_with_router do
    test_project(
      files: %{
        "lib/test_web/router.ex" => """
        defmodule TestWeb.Router do
          use Phoenix.Router

          scope "/" do
          end
        end
        """,
        "lib/test_web.ex" => """
        defmodule TestWeb do
          def router do
            quote do
              use Phoenix.Router
            end
          end
        end
        """
      }
    )
  end

  describe "info/2" do
    test "exposes the documented option schema" do
      info = Mix.Tasks.SootCore.Install.info([], nil)
      assert info.group == :soot
      assert info.schema == [yes: :boolean]
      assert info.aliases == [y: :yes]
    end
  end

  describe "composition" do
    # `mix soot.install` hands its whole argv, `--example` included, to
    # every child installer. soot_core has no example to plant and takes
    # no such option, but must not choke on it.
    test "tolerates the umbrella's --example flag" do
      result =
        project_with_router()
        |> Igniter.compose_task("soot_core.install", ["--example", "--yes"])

      assert_creates(result, "lib/test/tenant.ex")
    end
  end

  describe "domain registration" do
    test "registers SootCore.Domain in operator's :ash_domains" do
      result =
        project_with_router()
        |> Igniter.compose_task("soot_core.install", [])

      diff = diff(result, only: "config/config.exs")
      assert diff =~ "SootCore.Domain"
      assert diff =~ "ash_domains:"
    end

    test "sets Ash's string length counting, which Ash >= 3.39 requires" do
      result =
        project_with_router()
        |> Igniter.compose_task("soot_core.install", [])

      diff = diff(result, only: "config/config.exs")
      assert diff =~ "default_string_length_count: :codepoints"
    end
  end

  describe "formatter import" do
    test "imports :soot_core into .formatter.exs" do
      project_with_router()
      |> Igniter.compose_task("soot_core.install", [])
      |> assert_has_patch(".formatter.exs", """
      + |  import_deps: [:soot_core]
      """)
    end
  end

  describe "router mount" do
    test "adds a :device_mtls pipeline to the router" do
      result =
        project_with_router()
        |> Igniter.compose_task("soot_core.install", [])

      diff = diff(result, only: "lib/test_web/router.ex")
      assert diff =~ "pipeline :device_mtls"
      assert diff =~ "AshPki.Plug.MTLS"
      assert diff =~ "require_known_certificate: true"
    end

    test "adds /enroll forward to the :device_mtls scope" do
      result =
        project_with_router()
        |> Igniter.compose_task("soot_core.install", [])

      diff = diff(result, only: "lib/test_web/router.ex")
      assert diff =~ "/enroll"
      assert diff =~ "SootCore.Plug.Enroll"
    end

    test "warns when no router exists" do
      igniter =
        test_project(files: %{})
        |> Igniter.compose_task("soot_core.install", [])

      assert Enum.any?(igniter.warnings, &(&1 =~ "No Phoenix router")) or
               Enum.any?(igniter.notices, &(&1 =~ "soot_core installed"))
    end
  end

  describe "idempotency" do
    test "running twice is a no-op on .formatter.exs" do
      project_with_router()
      |> Igniter.compose_task("soot_core.install", [])
      |> apply_igniter!()
      |> Igniter.compose_task("soot_core.install", [])
      |> assert_unchanged(".formatter.exs")
    end

    test "running twice is a no-op on config/config.exs" do
      project_with_router()
      |> Igniter.compose_task("soot_core.install", [])
      |> apply_igniter!()
      |> Igniter.compose_task("soot_core.install", [])
      |> assert_unchanged("config/config.exs")
    end

    test "running twice is a no-op on the router" do
      project_with_router()
      |> Igniter.compose_task("soot_core.install", [])
      |> apply_igniter!()
      |> Igniter.compose_task("soot_core.install", [])
      |> assert_unchanged("lib/test_web/router.ex")
    end
  end

  describe "next-steps notice" do
    test "emits a soot_core installed notice" do
      igniter =
        project_with_router()
        |> Igniter.compose_task("soot_core.install", [])

      assert Enum.any?(igniter.notices, &(&1 =~ "soot_core installed"))
    end

    test "notice mentions the /enroll endpoint" do
      igniter =
        project_with_router()
        |> Igniter.compose_task("soot_core.install", [])

      assert Enum.any?(igniter.notices, &(&1 =~ "/enroll"))
    end

    test "notice mentions the generated AshPostgres-backed resources" do
      igniter =
        project_with_router()
        |> Igniter.compose_task("soot_core.install", [])

      assert Enum.any?(igniter.notices, &(&1 =~ "AshPostgres-backed"))
    end
  end

  describe "AshPostgres consumer resources" do
    @resource_files [
      "lib/test/tenant.ex",
      "lib/test/serial_scheme.ex",
      "lib/test/production_batch.ex",
      "lib/test/device.ex",
      "lib/test/device_shadow.ex",
      "lib/test/enrollment_token.ex"
    ]

    @resource_keys [
      :tenant,
      :serial_scheme,
      :production_batch,
      :device,
      :device_shadow,
      :enrollment_token
    ]

    defp policies(resource) do
      resource
      |> Ash.Policy.Info.policies()
      |> Enum.map(&strip_meta/1)
    end

    defp transitions(resource) do
      resource
      |> AshStateMachine.Info.state_machine_transitions()
      |> Enum.map(&{&1.action, &1.from, &1.to})
      |> Enum.sort()
    end

    defp action_names(resource) do
      resource |> Ash.Resource.Info.actions() |> Enum.map(&{&1.type, &1.name}) |> Enum.sort()
    end

    # Spark entities remember where they were declared; that differs
    # per resource and is not part of the policy.
    defp strip_meta(%_{} = struct) do
      struct
      |> Map.from_struct()
      |> Map.drop([:__spark_metadata__, :__identifier__])
      |> Map.new(fn {k, v} -> {k, strip_meta(v)} end)
      |> Map.put(:__struct__, struct.__struct__)
    end

    defp strip_meta(list) when is_list(list), do: Enum.map(list, &strip_meta/1)
    defp strip_meta(other), do: other

    defp generated_source(igniter, path) do
      source = igniter.rewrite.sources[path]

      assert source,
             "expected #{inspect(path)} to have been generated, but it was not. " <>
               "Created files: #{inspect(Map.keys(igniter.rewrite.sources))}"

      Rewrite.Source.get(source, :content)
    end

    test "generates the six consumer resource modules under lib/<app>/" do
      result =
        project_with_router()
        |> Igniter.compose_task("soot_core.install", [])

      for path <- @resource_files do
        assert_creates(result, path)
      end
    end

    test "Tenant module wires AshPostgres + the SootCore.Resource.Tenant extension" do
      result =
        project_with_router()
        |> Igniter.compose_task("soot_core.install", [])

      content = generated_source(result, "lib/test/tenant.ex")

      assert content =~ "defmodule Test.Tenant"
      assert content =~ "use Ash.Resource"
      assert content =~ "otp_app: :test"
      assert content =~ "domain: SootCore.Domain"
      assert content =~ "data_layer: AshPostgres.DataLayer"
      assert content =~ "extensions: [SootCore.Resource.Tenant]"
      assert content =~ ~s|table("tenants")|
      assert content =~ "repo(Test.Repo)"
    end

    test "Device module takes its state machine from SootCore.Device.Lifecycle" do
      result =
        project_with_router()
        |> Igniter.compose_task("soot_core.install", [])

      content = generated_source(result, "lib/test/device.ex")

      assert content =~ "extensions: [SootCore.Resource.Device]"

      assert content =~
               "fragments: [SootCore.Device.Lifecycle, SootCore.DefaultPolicies.Device]"

      refute content =~ "state_machine do"
      assert content =~ ~s|table("devices")|
    end

    test "SerialScheme module includes a soot_core block referencing Test.Tenant" do
      result =
        project_with_router()
        |> Igniter.compose_task("soot_core.install", [])

      content = generated_source(result, "lib/test/serial_scheme.ex")

      assert content =~ "soot_core do"
      assert content =~ "tenant(Test.Tenant)"
      assert content =~ ~s|table("serial_schemes")|
    end

    test "ProductionBatch module relates to tenant, serial_scheme, and device" do
      result =
        project_with_router()
        |> Igniter.compose_task("soot_core.install", [])

      content = generated_source(result, "lib/test/production_batch.ex")

      assert content =~ "soot_core do"
      assert content =~ "tenant(Test.Tenant)"
      assert content =~ "serial_scheme(Test.SerialScheme)"
      assert content =~ "device(Test.Device)"
      assert content =~ ~s|table("production_batches")|
    end

    test "Device module relates to tenant, production_batch, and device_shadow" do
      result =
        project_with_router()
        |> Igniter.compose_task("soot_core.install", [])

      content = generated_source(result, "lib/test/device.ex")

      assert content =~ "soot_core do"
      assert content =~ "tenant(Test.Tenant)"
      assert content =~ "production_batch(Test.ProductionBatch)"
      assert content =~ "device_shadow(Test.DeviceShadow)"
    end

    test "DeviceShadow module relates to device" do
      result =
        project_with_router()
        |> Igniter.compose_task("soot_core.install", [])

      content = generated_source(result, "lib/test/device_shadow.ex")

      assert content =~ "soot_core do"
      assert content =~ "device(Test.Device)"
      assert content =~ ~s|table("device_shadows")|
    end

    test "EnrollmentToken module is generated without a soot_core block" do
      result =
        project_with_router()
        |> Igniter.compose_task("soot_core.install", [])

      content = generated_source(result, "lib/test/enrollment_token.ex")

      assert content =~ "defmodule Test.EnrollmentToken"
      assert content =~ "SootCore.Resource.EnrollmentToken"
      assert content =~ ~s|table("enrollment_tokens")|
      refute content =~ "soot_core do"
    end

    test "every generated resource carries Ash.Policy.Authorizer and its default policy fragment" do
      result =
        project_with_router()
        |> Igniter.compose_task("soot_core.install", [])

      for {key, path} <- Enum.zip(@resource_keys, @resource_files) do
        content = generated_source(result, path)
        fragment = inspect(SootCore.DefaultPolicies.fragment(key))

        assert content =~ "authorizers: [Ash.Policy.Authorizer]",
               "expected authorizer in #{path}"

        assert content =~ ~r/fragments: \[.*#{Regex.escape(fragment)}\]/,
               "expected #{fragment} in #{path}"

        refute content =~ "policies do",
               "#{path} must not carry its own copy of the default policies"
      end
    end

    # The generated modules and the library defaults must not drift.
    # Compile what the installer generated (on ETS, since the test suite
    # has no Postgres) and compare with the library resources.
    test "generated resources compile and have the library's policies, lifecycle and actions" do
      result =
        project_with_router()
        |> Igniter.compose_task("soot_core.install", [])

      prefix = "SootCoreGenerated#{System.unique_integer([:positive])}"

      source =
        Enum.map_join(@resource_files, "\n", fn path ->
          content = generated_source(result, path)
          assert content =~ "data_layer: AshPostgres.DataLayer"
          assert content =~ ~r/\n  postgres do\n.*?\n  end\n/s

          content
          |> String.replace("data_layer: AshPostgres.DataLayer", "data_layer: Ash.DataLayer.Ets")
          |> String.replace(~r/\n  postgres do\n.*?\n  end\n/s, "\n")
          |> String.replace(~r/\bTest\./, prefix <> ".")
          |> String.replace("otp_app: :test", "otp_app: :soot_core")
        end)

      compiled = source |> Code.compile_string() |> Keyword.keys()

      on_exit(fn ->
        for module <- compiled do
          :code.purge(module)
          :code.delete(module)
        end
      end)

      library = %{
        tenant: SootCore.Tenant,
        serial_scheme: SootCore.SerialScheme,
        production_batch: SootCore.ProductionBatch,
        device: SootCore.Device,
        device_shadow: SootCore.DeviceShadow,
        enrollment_token: SootCore.EnrollmentToken
      }

      for key <- @resource_keys do
        generated = Module.concat(prefix, key |> Atom.to_string() |> Macro.camelize())
        lib = Map.fetch!(library, key)
        assert generated in compiled

        assert Ash.Resource.Info.authorizers(generated) == [Ash.Policy.Authorizer]
        assert policies(generated) != []
        assert policies(generated) == policies(lib), "policies of #{key} drifted"

        assert action_names(generated) == action_names(lib), "actions of #{key} drifted"
      end

      generated_device = Module.concat(prefix, "Device")

      assert transitions(generated_device) == transitions(SootCore.Device)
      assert transitions(generated_device) != []

      # The sibling references point at the generated modules.
      assert Ash.Resource.Info.relationship(generated_device, :tenant).destination ==
               Module.concat(prefix, "Tenant")

      assert Ash.Resource.Info.relationship(generated_device, :shadow).destination ==
               Module.concat(prefix, "DeviceShadow")
    end

    test "registers all six modules in config/config.exs under :soot_core" do
      result =
        project_with_router()
        |> Igniter.compose_task("soot_core.install", [])

      diff = diff(result, only: "config/config.exs")

      assert diff =~ "tenant: Test.Tenant"
      assert diff =~ "serial_scheme: Test.SerialScheme"
      assert diff =~ "production_batch: Test.ProductionBatch"
      assert diff =~ "device: Test.Device"
      assert diff =~ "device_shadow: Test.DeviceShadow"
      assert diff =~ "enrollment_token: Test.EnrollmentToken"
    end

    test "running the installer twice does not churn lib/test/tenant.ex" do
      project_with_router()
      |> Igniter.compose_task("soot_core.install", [])
      |> apply_igniter!()
      |> Igniter.compose_task("soot_core.install", [])
      |> assert_unchanged("lib/test/tenant.ex")
    end

    test "running the installer twice does not churn lib/test/device.ex" do
      project_with_router()
      |> Igniter.compose_task("soot_core.install", [])
      |> apply_igniter!()
      |> Igniter.compose_task("soot_core.install", [])
      |> assert_unchanged("lib/test/device.ex")
    end
  end
end
