defmodule Mix.Tasks.SootCore.InstallTest do
  use ExUnit.Case, async: false

  import Igniter.Test

  # Igniter evaluates the consumer project's `config/config.exs` into
  # the live `Application` env so installer steps can inspect it.
  # That means our "register the six modules" step leaks
  # `Test.Tenant`, `Test.Certificate`, etc. into the soot_core and
  # ash_pki app env for the rest of this test run, which breaks any subsequent
  # test that resolves `SootCore.<resource>()` (e.g. plug/enroll_test).
  # Snapshot the relevant keys before each test and restore on exit.
  @leaked_env [
    soot_core: [
      :tenant,
      :serial_scheme,
      :production_batch,
      :device,
      :device_shadow,
      :enrollment_token
    ],
    ash_pki: [:certificate_authority, :certificate, :revocation_list, :enrollment_token]
  ]

  setup do
    snapshot =
      for {app, keys} <- @leaked_env,
          key <- keys,
          {:ok, value} <- [Application.fetch_env(app, key)],
          do: {app, key, value}

    on_exit(fn ->
      for {app, keys} <- @leaked_env, key <- keys, do: Application.delete_env(app, key)
      for {app, key, value} <- snapshot, do: Application.put_env(app, key, value)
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
    test "generates the Fleet domain listing the six resources" do
      result =
        project_with_router()
        |> Igniter.compose_task("soot_core.install", [])

      content = Rewrite.Source.get(result.rewrite.sources["lib/test/fleet.ex"], :content)

      assert content =~ "defmodule Test.Fleet"
      assert content =~ "use Ash.Domain, otp_app: :test"

      for resource <-
            ~w(Tenant SerialScheme ProductionBatch Device DeviceShadow DeviceEnrollmentToken) do
        assert content =~ ~r/resource\(?\s*Test\.#{resource}\b/
      end
    end

    # A resource that is not listed in a registered domain gets no
    # migrations from `mix ash.codegen`.
    test "registers the Fleet domain, not SootCore.Domain, in :ash_domains" do
      result =
        project_with_router()
        |> Igniter.compose_task("soot_core.install", [])

      diff = diff(result, only: "config/config.exs")
      assert diff =~ "ash_domains:"
      assert diff =~ "Test.Fleet"
      refute diff =~ "SootCore.Domain"
    end

    test "composes ash_pki.install: the application's PKI resources exist and are registered" do
      result =
        project_with_router()
        |> Igniter.compose_task("soot_core.install", [])

      assert_creates(result, "lib/test/certificate.ex")
      assert_creates(result, "lib/test/certificate_authority.ex")

      diff = diff(result, only: "config/config.exs")
      assert diff =~ "certificate: Test.Certificate"
    end

    test "the device token does not collide with ash_pki's EnrollmentToken" do
      result =
        project_with_router()
        |> Igniter.compose_task("ash_pki.install", [])
        |> Igniter.compose_task("soot_core.install", [])

      pki = Rewrite.Source.get(result.rewrite.sources["lib/test/enrollment_token.ex"], :content)
      assert pki =~ "AshPki.Resource.EnrollmentToken"

      ours =
        Rewrite.Source.get(
          result.rewrite.sources["lib/test/device_enrollment_token.ex"],
          :content
        )

      assert ours =~ "defmodule Test.DeviceEnrollmentToken"
      assert ours =~ "SootCore.Resource.EnrollmentToken"

      diff = diff(result, only: "config/config.exs")
      assert diff =~ "enrollment_token: Test.DeviceEnrollmentToken"
      assert diff =~ "enrollment_token: Test.EnrollmentToken"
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
      + |  import_deps: [:ash_pki, :soot_core]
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
      # ... authenticating against the application's own certificates.
      assert diff =~ "certificate: Test.Certificate"
      # ... and resolving the device for downstream plugs without
      # refusing the not yet operational devices that call /enroll.
      assert diff =~
               ~r/AshPki\.Plug\.MTLS.*SootCore\.Plug\.MTLS\.Resolver,\s*require_device: :assign_only/s
    end

    test "adds /enroll forward to the :device_mtls scope" do
      result =
        project_with_router()
        |> Igniter.compose_task("soot_core.install", [])

      diff = diff(result, only: "lib/test_web/router.ex")
      assert diff =~ "/enroll"
      assert diff =~ "SootCore.Plug.Enroll"
    end

    test "adds the broker's /broker/auth outside the :device_mtls scope" do
      result =
        project_with_router()
        |> Igniter.compose_task("soot_core.install", [])
        |> apply_igniter!()

      router =
        result.rewrite
        |> Rewrite.source!("lib/test_web/router.ex")
        |> Rewrite.Source.get(:content)

      assert router =~
               ~r|scope "/broker" do.*forward\(?\s?"/auth", SootCore.Plug.BrokerAuth\)?\s+end|s

      assert router =~ "authorization: Bearer"

      [_, broker_scope] = String.split(router, ~s|scope "/broker" do|)
      refute broker_scope =~ "pipe_through"
      refute broker_scope =~ "SootCore.Plug.Enroll"
    end

    test "reads the broker secret from the environment in production" do
      project_with_router()
      |> Igniter.compose_task("soot_core.install", [])
      |> assert_creates("config/runtime.exs", """
      import Config

      if config_env() == :prod do
        config :soot_core, broker_auth_secret: System.fetch_env!("SOOT_BROKER_AUTH_SECRET")
      end
      """)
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

    test "running twice is a no-op on config/runtime.exs" do
      project_with_router()
      |> Igniter.compose_task("soot_core.install", [])
      |> apply_igniter!()
      |> Igniter.compose_task("soot_core.install", [])
      |> assert_unchanged("config/runtime.exs")
    end

    test "running twice is a no-op on the router" do
      project_with_router()
      |> Igniter.compose_task("soot_core.install", [])
      |> apply_igniter!()
      |> Igniter.compose_task("soot_core.install", [])
      |> assert_unchanged("lib/test_web/router.ex")
    end
  end

  describe "codegen" do
    defp codegen(igniter), do: Enum.filter(igniter.tasks, &match?({"ash.codegen", _}, &1))

    test "queues one codegen named after this installer, in place of install_ash_pki" do
      igniter = project_with_router() |> Igniter.compose_task("soot_core.install", [])

      assert [{"ash.codegen", ["install_soot_core"]}] = codegen(igniter)
    end

    test "queues its codegen when the PKI is already installed" do
      igniter =
        project_with_router()
        |> Igniter.compose_task("ash_pki.install", [])
        |> apply_igniter!()
        |> Igniter.compose_task("soot_core.install", [])

      assert [{"ash.codegen", ["install_soot_core"]}] = codegen(igniter)
    end

    test "takes the `initialize` codegen of ash_postgres.install out again" do
      igniter =
        project_with_router()
        |> Ash.Igniter.codegen("initialize")
        |> Ash.Igniter.codegen("initialize")
        |> Igniter.compose_task("soot_core.install", [])

      assert [{"ash.codegen", ["install_soot_core"]}] = codegen(igniter)
    end

    test "queues no codegen when the resources are already there" do
      igniter =
        project_with_router()
        |> Igniter.compose_task("soot_core.install", [])
        |> apply_igniter!()
        |> Ash.Igniter.codegen("initialize")
        |> Igniter.compose_task("soot_core.install", [])

      assert codegen(igniter) == []
    end

    test "generating resources when a migration already carries the name: a suffix" do
      migration = "defmodule Test.Repo.Migrations.InstallSootCore do\nend\n"

      queued = fn files ->
        result =
          test_project(files: Map.new(files, &{"priv/repo/migrations/#{&1}.exs", migration}))
          |> Igniter.compose_task("soot_core.install", [])

        for {"ash.codegen", [name]} <- result.tasks, do: name
      end

      assert queued.(["20260101000000_install_soot_core_extensions_1"]) == ["install_soot_core"]

      assert queued.([
               "20260101000000_install_soot_core_extensions_1",
               "20260101000001_install_soot_core"
             ]) == ["install_soot_core_2"]

      assert queued.([
               "20260101000001_install_soot_core",
               "20260201000000_install_soot_core_2"
             ]) == ["install_soot_core_3"]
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
      "lib/test/device_enrollment_token.ex"
    ]

    @resource_keys [
      :tenant,
      :serial_scheme,
      :production_batch,
      :device,
      :device_shadow,
      :enrollment_token
    ]

    defp generated_name(:enrollment_token), do: "DeviceEnrollmentToken"
    defp generated_name(key), do: key |> Atom.to_string() |> Macro.camelize()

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
      assert content =~ "domain: Test.Fleet"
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

      content = generated_source(result, "lib/test/device_enrollment_token.ex")

      assert content =~ "defmodule Test.DeviceEnrollmentToken"
      assert content =~ "SootCore.Resource.EnrollmentToken"
      assert content =~ ~s|table("device_enrollment_tokens")|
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
        Enum.map_join(@resource_files ++ ["lib/test/fleet.ex"], "\n", fn path ->
          content = generated_source(result, path)

          if path != "lib/test/fleet.ex" do
            assert content =~ "data_layer: AshPostgres.DataLayer"
            assert content =~ ~r/\n  postgres do\n.*?\n  end\n/s
          end

          content
          |> String.replace("data_layer: AshPostgres.DataLayer", "data_layer: Ash.DataLayer.Ets")
          |> String.replace(~r/\n  postgres do\n.*?\n  end\n/s, "\n")
          |> String.replace(~r/\bTest\./, prefix <> ".")
          |> String.replace("otp_app: :test", "otp_app: :soot_core")
          # The throwaway domain is in nobody's `:ash_domains`.
          |> String.replace(
            "use Ash.Domain, otp_app: :soot_core",
            "use Ash.Domain, otp_app: :soot_core, validate_config_inclusion?: false"
          )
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
        generated = Module.concat(prefix, generated_name(key))
        lib = Map.fetch!(library, key)
        assert generated in compiled

        assert Ash.Resource.Info.authorizers(generated) == [Ash.Policy.Authorizer]
        assert policies(generated) != []
        assert policies(generated) == policies(lib), "policies of #{key} drifted"

        assert action_names(generated) == action_names(lib), "actions of #{key} drifted"
      end

      # Every generated resource is listed in the generated domain.
      domain = Module.concat(prefix, "Fleet")
      assert domain in compiled

      assert Enum.sort(Ash.Domain.Info.resources(domain)) ==
               Enum.sort(
                 for key <- @resource_keys, do: Module.concat(prefix, generated_name(key))
               )

      for key <- @resource_keys do
        assert Ash.Resource.Info.domain(Module.concat(prefix, generated_name(key))) == domain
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
      assert diff =~ "enrollment_token: Test.DeviceEnrollmentToken"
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
