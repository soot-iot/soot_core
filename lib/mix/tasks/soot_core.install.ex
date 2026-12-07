defmodule Mix.Tasks.SootCore.Install.Docs do
  @moduledoc false

  def short_doc do
    "Installs soot_core: generates AshPostgres-backed resources and their domain, mounts /enroll behind :device_mtls and the broker's /broker/auth"
  end

  def example do
    "mix igniter.install soot_core"
  end

  def long_doc do
    """
    #{short_doc()}

    The library's own `SootCore.Tenant`, `SootCore.Device`, ... run on
    `Ash.DataLayer.Ets`, which is fine for tests and demos and loses
    everything on restart. An application owns its resources on
    Postgres instead, and that is what this installer sets up:

      * composes `ash_postgres.install` (Repo, `:ash_postgres` dep) and
        `ash_pki.install` (the application's CA, certificate, CRL and
        token resources, which enrollment issues from);
      * generates six AshPostgres-backed resource modules under
        `lib/<app>/`:

          * `<App>.Tenant`                 — table `tenants`
          * `<App>.SerialScheme`           — table `serial_schemes`
          * `<App>.ProductionBatch`        — table `production_batches`
          * `<App>.Device`                 — table `devices`
          * `<App>.DeviceShadow`           — table `device_shadows`
          * `<App>.DeviceEnrollmentToken`  — table `device_enrollment_tokens`

        Each applies the matching `SootCore.Resource.<Name>` extension,
        takes the default policies from its `SootCore.DefaultPolicies`
        fragment (and the device its state machine from
        `SootCore.Device.Lifecycle`), and names its siblings in a
        `soot_core do … end` block. The token is called
        `DeviceEnrollmentToken` because `ash_pki.install` generates an
        `<App>.EnrollmentToken` of its own;
      * generates the domain `<App>.Fleet` listing those six and registers
        it in `:ash_domains`, so that `mix ash.codegen` finds them and
        writes their migrations;
      * queues `mix ash.codegen install_soot_core` when it generated
        resources, which writes one migration for these tables (and for
        the PKI tables when `ash_pki.install` generated its resources in
        the same run). The `ash.codegen initialize` that
        `ash_postgres.install` queues is removed, as is the
        `install_ash_pki` it stands in for; running the installer again
        queues nothing;
      * registers the six modules under `config :soot_core, <key>:` so
        the plugs and `import_csv/3` use them;
      * sets `config :ash, default_string_length_count: :codepoints` if
        unset;
      * imports `:soot_core` in `.formatter.exs`;
      * in a Phoenix router, creates the `:device_mtls` pipeline
        (`AshPki.Plug.MTLS` on the application's `Certificate` resource,
        then `SootCore.Plug.MTLS.Resolver, require_device: :assign_only`,
        which assigns the calling device for the plugs downstream)
        and mounts `forward "/enroll", SootCore.Plug.Enroll` behind it.
        Sibling installers (`soot_telemetry`, `soot_contracts`) add their
        own forwards into the same scope;
      * in the same router, adds `scope "/broker"` with `forward "/auth",
        SootCore.Plug.BrokerAuth`: the endpoint an MQTT broker (EMQX's
        HTTP authenticator) asks whether a client may use the client id
        and username it claims. It is outside `:device_mtls` because the
        broker calls it, with a shared secret;
      * reads that secret in `config/runtime.exs` for `:prod`:
        `config :soot_core, broker_auth_secret:
        System.fetch_env!("SOOT_BROKER_AUTH_SECRET")`. Until a secret of
        at least 32 bytes is configured the endpoint answers 503.

    The generated files are yours to edit. Running the installer again
    leaves existing modules alone.

    Composed by `mix soot.install`; can also be run standalone on a
    fresh project.

    ## Example

    ```bash
    #{example()}
    ```

    ## Options

      * `--yes` — answer yes to dependency-fetching prompts.
    """
  end
end

if Code.ensure_loaded?(Igniter) do
  defmodule Mix.Tasks.SootCore.Install do
    @shortdoc "#{__MODULE__.Docs.short_doc()}"
    @moduledoc __MODULE__.Docs.long_doc()

    use Igniter.Mix.Task

    @resource_keys [
      :tenant,
      :serial_scheme,
      :production_batch,
      :device,
      :device_shadow,
      :enrollment_token
    ]

    @impl Igniter.Mix.Task
    def info(_argv, _composing_task) do
      %Igniter.Mix.Task.Info{
        group: :soot,
        example: __MODULE__.Docs.example(),
        only: nil,
        composes: ["ash_postgres.install", "ash_pki.install"],
        schema: [yes: :boolean],
        defaults: [yes: false],
        aliases: [y: :yes]
      }
    end

    @codegen_name "install_soot_core"

    @impl Igniter.Mix.Task
    def igniter(igniter) do
      {igniter, generated?} = any_resource_missing?(igniter)

      igniter
      |> Igniter.Project.Formatter.import_dep(:soot_core)
      |> configure_ash()
      |> compose_ash_postgres()
      |> compose_ash_pki()
      |> name_codegen(generated?)
      |> generate_consumer_resources()
      |> generate_domain()
      |> register_domain()
      |> register_consumer_resources()
      |> mount_enroll_route()
      |> configure_broker_auth_secret()
      |> note_next_steps()
    end

    # The application's own domain. `SootCore.Domain` tolerates resources
    # that name it without being listed in it, but such resources are
    # invisible to everything that walks `:ash_domains`, `mix ash.codegen`
    # first of all, so they would never get tables.
    defp generate_domain(igniter) do
      domain = domain_module_name(igniter)
      {exists?, igniter} = Igniter.Project.Module.module_exists(igniter, domain)

      if exists? do
        igniter
      else
        resources =
          Enum.map_join(@resource_keys, "\n", fn key ->
            "  resource #{inspect(consumer_module_name(igniter, key))}"
          end)

        Igniter.Project.Module.create_module(igniter, domain, """
        @moduledoc \"\"\"
        The device fleet: tenants, serial schemes, production batches,
        devices, their shadows and their enrollment tokens. Generated by
        `mix soot_core.install`.
        \"\"\"

        use Ash.Domain, otp_app: :#{otp_app(igniter)}

        resources do
        #{resources}
        end
        """)
      end
    end

    defp register_domain(igniter) do
      app = Igniter.Project.Application.app_name(igniter)
      domain = domain_module_name(igniter)

      Igniter.Project.Config.configure(
        igniter,
        "config.exs",
        app,
        [:ash_domains],
        [domain],
        updater: fn list ->
          Igniter.Code.List.prepend_new_to_list(list, domain)
        end
      )
    end

    defp domain_module_name(igniter), do: Igniter.Project.Module.module_name(igniter, "Fleet")

    # Ash >= 3.39 refuses to compile resources unless the host picks how
    # string length is counted. Leaves an existing choice alone.
    defp configure_ash(igniter) do
      Igniter.Project.Config.configure_new(
        igniter,
        "config.exs",
        :ash,
        [:default_string_length_count],
        :codepoints
      )
    end

    # `ash_postgres.install` handles the `:ash_postgres` dep, the Repo
    # module, the `:ecto_repos` config, and dev/test/runtime DB URLs.
    # Threading `--yes` through keeps the install non-interactive when
    # the parent installer is running with `-y`. The third-arg fallback
    # is a no-op so the installer's own test suite (which runs without
    # ash_postgres in deps) can still exercise the rest of the
    # pipeline; in real consumer projects `ash_postgres.install` is
    # available because the parent `mix igniter.install` resolves it.
    defp compose_ash_postgres(igniter) do
      argv = if igniter.args.options[:yes], do: ["--yes"], else: []
      Igniter.compose_task(igniter, "ash_postgres.install", argv, & &1)
    end

    # Enrollment issues certificates from the application's PKI, and the
    # `:device_mtls` pipeline authenticates against it. Idempotent, so it
    # does not matter whether `mix soot.install` already ran it.
    defp compose_ash_pki(igniter) do
      argv = if igniter.args.options[:yes], do: ["--yes"], else: []
      Igniter.compose_task(igniter, "ash_pki.install", argv)
    end

    defp any_resource_missing?(igniter) do
      Enum.reduce(@resource_keys, {igniter, false}, fn key, {igniter, missing?} ->
        {exists?, igniter} =
          Igniter.Project.Module.module_exists(igniter, consumer_module_name(igniter, key))

        {igniter, missing? or not exists?}
      end)
    end

    # `ash_postgres.install` queues `mix ash.codegen initialize` every
    # time it is composed, and two migrations called `initialize` do not
    # run. `ash_pki.install` takes that one out again, but queues a
    # codegen only for its own resources: run on an application that has
    # the PKI already, nothing would write the migration for the tables
    # generated here.
    #
    # `Ash.Igniter.codegen/2` chains the names it is given with `_and_`,
    # which is undone here. One `ash.codegen` run writes one migration
    # holding every pending table, so one name is queued: this
    # installer's when it generated resources (it then stands in for
    # `install_ash_pki`), otherwise the names that were queued are left
    # as they are. ash_pki and soot_telemetry follow the same rule.
    defp name_codegen(igniter, generated?) do
      {codegen, others} = Enum.split_with(igniter.tasks, &match?({"ash.codegen", [_ | _]}, &1))

      queued =
        codegen
        |> Enum.flat_map(fn {_task, [name | _]} -> String.split(name, "_and_") end)
        |> Enum.reject(&(&1 == "initialize"))
        |> Enum.uniq()

      names = if generated?, do: [unique_codegen_name(igniter, @codegen_name)], else: queued

      case names do
        [] ->
          %{igniter | tasks: others}

        names ->
          Igniter.add_task(%{igniter | tasks: others}, "ash.codegen", [Enum.join(names, "_and_")])
      end
    end

    # Ecto refuses to run two migrations with one name, and a re-run
    # after some of the generated resources were deleted generates them
    # again. `base` when no migration of the project carries it yet,
    # otherwise the first of `base_2`, `base_3`, ... that is free.
    defp unique_codegen_name(igniter, base) do
      taken = migration_names(igniter)

      1
      |> Stream.iterate(&(&1 + 1))
      |> Stream.map(fn
        1 -> base
        n -> "#{base}_#{n}"
      end)
      |> Enum.find(&(&1 not in taken))
    end

    # The names (file name without timestamp and extension) of the
    # migrations in `priv/<repo>/migrations`. Migrations are written by
    # `mix ash.codegen`, not through Igniter, so outside of Igniter's
    # test mode (where the project is a map of files) they are read
    # from disk.
    defp migration_names(igniter) do
      paths =
        if igniter.assigns[:test_mode?] do
          Map.keys(igniter.assigns[:test_files] || %{})
        else
          Path.wildcard("priv/*/migrations/*.exs")
        end

      for path <- paths,
          [_, name] <- [Regex.run(~r{(?:^|/)priv/[^/]+/migrations/\d+_(.+)\.exs$}, path)],
          do: name
    end

    defp generate_consumer_resources(igniter) do
      Enum.reduce(@resource_keys, igniter, fn key, acc ->
        generate_resource_module(acc, key)
      end)
    end

    defp generate_resource_module(igniter, key) do
      module = consumer_module_name(igniter, key)
      {exists?, igniter} = Igniter.Project.Module.module_exists(igniter, module)

      if exists? do
        igniter
      else
        repo = Igniter.Project.Module.module_name(igniter, "Repo")
        body = consumer_module_body(igniter, key, repo)
        Igniter.Project.Module.create_module(igniter, module, body)
      end
    end

    defp register_consumer_resources(igniter) do
      Enum.reduce(@resource_keys, igniter, fn key, acc ->
        module = consumer_module_name(acc, key)

        Igniter.Project.Config.configure(
          acc,
          "config.exs",
          :soot_core,
          [key],
          module
        )
      end)
    end

    # `ash_pki.install` generates `<App>.EnrollmentToken` (the PKI's own
    # token, a different resource), so the device token gets another name.
    defp consumer_module_name(igniter, :enrollment_token),
      do: Igniter.Project.Module.module_name(igniter, "DeviceEnrollmentToken")

    defp consumer_module_name(igniter, key) do
      Igniter.Project.Module.module_name(igniter, camelize(key))
    end

    defp camelize(key), do: key |> Atom.to_string() |> Macro.camelize()

    defp consumer_module_body(igniter, :tenant, repo) do
      module = consumer_module_name(igniter, :tenant)

      """
      @moduledoc \"\"\"
      AshPostgres-backed `Tenant` resource generated by
      `mix soot_core.install`. Operators own this file — edit the
      `postgres do … end` block, add domain-specific actions, etc. as
      needed. The schema (attributes, identities, lifecycle actions)
      comes from the `SootCore.Resource.Tenant` extension and stays in
      sync with the rest of soot_core when this module is registered
      via `config :soot_core, tenant: #{inspect(module)}`.
      \"\"\"

      use Ash.Resource,
        otp_app: :#{otp_app(igniter)},
        domain: #{inspect(domain_module_name(igniter))},
        data_layer: AshPostgres.DataLayer,
        authorizers: [Ash.Policy.Authorizer],
        extensions: [SootCore.Resource.Tenant],
        fragments: [#{inspect(SootCore.DefaultPolicies.fragment(:tenant))}]

      # The default policies come from the fragment above; see
      # `SootCore.DefaultPolicies` for what they grant and how to replace them.

      postgres do
        table "tenants"
        repo #{inspect(repo)}
      end
      """
    end

    defp consumer_module_body(igniter, :serial_scheme, repo) do
      module = consumer_module_name(igniter, :serial_scheme)
      tenant = consumer_module_name(igniter, :tenant)

      """
      @moduledoc \"\"\"
      AshPostgres-backed `SerialScheme` resource generated by
      `mix soot_core.install`. Operators own this file. Schema comes
      from the `SootCore.Resource.SerialScheme` extension; sibling
      relationships are wired via the `soot_core do … end` block.
      Registered via `config :soot_core, serial_scheme: #{inspect(module)}`.
      \"\"\"

      use Ash.Resource,
        otp_app: :#{otp_app(igniter)},
        domain: #{inspect(domain_module_name(igniter))},
        data_layer: AshPostgres.DataLayer,
        authorizers: [Ash.Policy.Authorizer],
        extensions: [SootCore.Resource.SerialScheme],
        fragments: [#{inspect(SootCore.DefaultPolicies.fragment(:serial_scheme))}]

      # The default policies come from the fragment above; see
      # `SootCore.DefaultPolicies` for what they grant and how to replace them.

      postgres do
        table "serial_schemes"
        repo #{inspect(repo)}
      end

      soot_core do
        tenant #{inspect(tenant)}
      end
      """
    end

    defp consumer_module_body(igniter, :production_batch, repo) do
      module = consumer_module_name(igniter, :production_batch)
      tenant = consumer_module_name(igniter, :tenant)
      serial_scheme = consumer_module_name(igniter, :serial_scheme)
      device = consumer_module_name(igniter, :device)

      """
      @moduledoc \"\"\"
      AshPostgres-backed `ProductionBatch` resource generated by
      `mix soot_core.install`. Operators own this file. Schema comes
      from the `SootCore.Resource.ProductionBatch` extension; sibling
      relationships are wired via the `soot_core do … end` block.
      Registered via `config :soot_core, production_batch: #{inspect(module)}`.
      \"\"\"

      use Ash.Resource,
        otp_app: :#{otp_app(igniter)},
        domain: #{inspect(domain_module_name(igniter))},
        data_layer: AshPostgres.DataLayer,
        authorizers: [Ash.Policy.Authorizer],
        extensions: [SootCore.Resource.ProductionBatch],
        fragments: [#{inspect(SootCore.DefaultPolicies.fragment(:production_batch))}]

      # The default policies come from the fragment above; see
      # `SootCore.DefaultPolicies` for what they grant and how to replace them.

      postgres do
        table "production_batches"
        repo #{inspect(repo)}
      end

      soot_core do
        tenant #{inspect(tenant)}
        serial_scheme #{inspect(serial_scheme)}
        device #{inspect(device)}
      end
      """
    end

    defp consumer_module_body(igniter, :device, repo) do
      module = consumer_module_name(igniter, :device)
      tenant = consumer_module_name(igniter, :tenant)
      production_batch = consumer_module_name(igniter, :production_batch)
      device_shadow = consumer_module_name(igniter, :device_shadow)

      """
      @moduledoc \"\"\"
      AshPostgres-backed `Device` resource generated by
      `mix soot_core.install`. Operators own this file. Schema comes
      from the `SootCore.Resource.Device` extension; sibling
      relationships are wired via the `soot_core do … end` block.
      Registered via
      `config :soot_core, device: #{inspect(module)}`.
      \"\"\"

      use Ash.Resource,
        otp_app: :#{otp_app(igniter)},
        domain: #{inspect(domain_module_name(igniter))},
        data_layer: AshPostgres.DataLayer,
        authorizers: [Ash.Policy.Authorizer],
        extensions: [SootCore.Resource.Device],
        fragments: [SootCore.Device.Lifecycle, #{inspect(SootCore.DefaultPolicies.fragment(:device))}]

      # The state machine comes from `SootCore.Device.Lifecycle` and the
      # default policies from `SootCore.DefaultPolicies.Device`; see
      # `SootCore.DefaultPolicies` for what they grant and how to replace them.

      postgres do
        table "devices"
        repo #{inspect(repo)}
      end

      soot_core do
        tenant #{inspect(tenant)}
        production_batch #{inspect(production_batch)}
        device_shadow #{inspect(device_shadow)}
      end
      """
    end

    defp consumer_module_body(igniter, :device_shadow, repo) do
      module = consumer_module_name(igniter, :device_shadow)
      device = consumer_module_name(igniter, :device)

      """
      @moduledoc \"\"\"
      AshPostgres-backed `DeviceShadow` resource generated by
      `mix soot_core.install`. Operators own this file. Schema comes
      from the `SootCore.Resource.DeviceShadow` extension; sibling
      relationships are wired via the `soot_core do … end` block.
      Registered via `config :soot_core, device_shadow: #{inspect(module)}`.
      \"\"\"

      use Ash.Resource,
        otp_app: :#{otp_app(igniter)},
        domain: #{inspect(domain_module_name(igniter))},
        data_layer: AshPostgres.DataLayer,
        authorizers: [Ash.Policy.Authorizer],
        extensions: [SootCore.Resource.DeviceShadow],
        fragments: [#{inspect(SootCore.DefaultPolicies.fragment(:device_shadow))}]

      # The default policies come from the fragment above; see
      # `SootCore.DefaultPolicies` for what they grant and how to replace them.

      postgres do
        table "device_shadows"
        repo #{inspect(repo)}
      end

      soot_core do
        device #{inspect(device)}
      end
      """
    end

    defp consumer_module_body(igniter, :enrollment_token, repo) do
      module = consumer_module_name(igniter, :enrollment_token)

      """
      @moduledoc \"\"\"
      AshPostgres-backed device enrollment token generated by
      `mix soot_core.install`. Operators own this file. Schema comes
      from the `SootCore.Resource.EnrollmentToken` extension.
      Registered via `config :soot_core, enrollment_token: #{inspect(module)}`.
      \"\"\"

      use Ash.Resource,
        otp_app: :#{otp_app(igniter)},
        domain: #{inspect(domain_module_name(igniter))},
        data_layer: AshPostgres.DataLayer,
        authorizers: [Ash.Policy.Authorizer],
        extensions: [SootCore.Resource.EnrollmentToken],
        fragments: [#{inspect(SootCore.DefaultPolicies.fragment(:enrollment_token))}]

      # The default policies come from the fragment above; see
      # `SootCore.DefaultPolicies` for what they grant and how to replace them.

      postgres do
        table "device_enrollment_tokens"
        repo #{inspect(repo)}
      end
      """
    end

    defp otp_app(igniter), do: Igniter.Project.Application.app_name(igniter)

    # Adds a `:device_mtls` pipeline (if missing) and a `forward
    # "/enroll", SootCore.Plug.Enroll` inside that scope. Idempotent:
    # detects an existing forward to SootCore.Plug.Enroll and leaves
    # the router alone if found.
    defp mount_enroll_route(igniter) do
      {igniter, router} =
        Igniter.Libs.Phoenix.select_router(
          igniter,
          "Which Phoenix router should the /enroll endpoint be mounted in?"
        )

      if router == nil do
        Igniter.add_warning(igniter, """
        No Phoenix router found. The /enroll device-facing endpoint
        was not mounted. After your router is set up, re-run
        `mix igniter.install soot_core`.
        """)
      else
        igniter
        |> ensure_device_mtls_pipeline(router)
        |> maybe_add_enroll_forward(router)
        |> maybe_add_broker_auth_scope(router)
      end
    end

    defp ensure_device_mtls_pipeline(igniter, router) do
      case Igniter.Libs.Phoenix.has_pipeline(igniter, router, :device_mtls) do
        {igniter, true} ->
          igniter

        {igniter, false} ->
          Igniter.Libs.Phoenix.add_pipeline(
            igniter,
            :device_mtls,
            """
            plug AshPki.Plug.MTLS, certificate: #{inspect(pki_certificate_module(igniter))}
            # Assigns the calling device as `conn.assigns.actor` and
            # `conn.assigns.soot_core_device`. `:assign_only` because /enroll
            # shares this pipeline and works from the bootstrap certificate.
            plug SootCore.Plug.MTLS.Resolver, require_device: :assign_only
            """,
            router: router
          )
      end
    end

    # The application's `Certificate` resource as generated by
    # `ash_pki.install`. The plug's own default is the ETS-backed
    # `AshPki.Certificate`, which knows none of the application's certs.
    defp pki_certificate_module(igniter),
      do: Igniter.Project.Module.module_name(igniter, "Certificate")

    defp maybe_add_enroll_forward(igniter, router) do
      if enroll_route_present?(igniter, router) do
        igniter
      else
        Igniter.Libs.Phoenix.append_to_scope(
          igniter,
          "/",
          ~s|forward "/enroll", SootCore.Plug.Enroll|,
          router: router,
          with_pipelines: [:device_mtls]
        )
      end
    end

    defp enroll_route_present?(igniter, router),
      do: forward_present?(igniter, router, SootCore.Plug.Enroll)

    # The broker's authentication endpoint gets a scope of its own: it is
    # called by the MQTT broker with a shared secret, not by devices with
    # a certificate, so it must stay out of `:device_mtls`.
    defp maybe_add_broker_auth_scope(igniter, router) do
      if forward_present?(igniter, router, SootCore.Plug.BrokerAuth) do
        igniter
      else
        Igniter.Libs.Phoenix.add_scope(
          igniter,
          "/broker",
          """
          # Called by the MQTT broker (EMQX HTTP authenticator), not by devices:
          # POST /broker/auth with `authorization: Bearer <secret>`, where the
          # secret is `config :soot_core, :broker_auth_secret`.
          forward "/auth", SootCore.Plug.BrokerAuth
          """,
          router: router,
          placement: :after
        )
      end
    end

    defp forward_present?(igniter, router, plug) do
      {_, _source, zipper} = Igniter.Project.Module.find_module!(igniter, router)

      case Igniter.Code.Common.move_to(zipper, fn z ->
             Igniter.Code.Function.function_call?(z, :forward, 2) and
               Igniter.Code.Function.argument_equals?(z, 1, plug)
           end) do
        {:ok, _} -> true
        :error -> false
      end
    end

    # `SootCore.Plug.BrokerAuth` refuses to serve without a secret. In
    # production it comes from the environment, and a missing variable
    # stops the boot.
    defp configure_broker_auth_secret(igniter) do
      Igniter.Project.Config.configure_runtime_env(
        igniter,
        :prod,
        :soot_core,
        [:broker_auth_secret],
        {:code, Sourceror.parse_string!(~s|System.fetch_env!("SOOT_BROKER_AUTH_SECRET")|)},
        updater: &{:ok, &1}
      )
    end

    defp note_next_steps(igniter) do
      Igniter.add_notice(igniter, """
      soot_core installed.

      Six AshPostgres-backed resources were generated under `lib/<app>/`
      (Tenant, SerialScheme, ProductionBatch, Device, DeviceShadow,
      DeviceEnrollmentToken), listed in the new `Fleet` domain (registered
      in `:ash_domains`) and registered in `config/config.exs` under
      their `:soot_core, <key>:` keys. The Repo, the `:ash_postgres` dep
      and the application's PKI resources come from the composed
      `ash_postgres.install` and `ash_pki.install`.

      The generated files are yours to edit. Their default policies come
      from the `SootCore.DefaultPolicies` fragments.

      The device-facing enrollment endpoint `/enroll` is mounted
      behind a new `:device_mtls` Phoenix pipeline: mTLS via
      `AshPki.Plug.MTLS`, then `SootCore.Plug.MTLS.Resolver` in
      `:assign_only` mode, which puts the calling device in
      `conn.assigns.soot_core_device`. Sibling Soot installers add
      their own forwards into the same scope.

      `scope "/broker"` forwards `/auth` to `SootCore.Plug.BrokerAuth`,
      the endpoint an MQTT broker (EMQX's HTTP authenticator) calls to
      bind a client's MQTT client id and username to its certificate.
      It needs a shared secret of at least 32 bytes and answers 503
      without one. `config/runtime.exs` reads it from
      SOOT_BROKER_AUTH_SECRET in :prod; for development set
      `config :soot_core, broker_auth_secret: "..."` in config/dev.exs
      (`mix phx.gen.secret`). Give the broker the same value, and keep
      the route off the device-facing listener if you can. See "MQTT
      identity" in the soot_core README.

      When it generated resources the installer runs
      `mix ash.codegen #{@codegen_name}`, which writes one migration
      for the fleet tables and, if `ash_pki.install` generated its
      resources in the same run, the PKI tables.

      Next steps:

        mix ash.setup
      """)
    end
  end
else
  defmodule Mix.Tasks.SootCore.Install do
    @shortdoc "#{__MODULE__.Docs.short_doc()} | Install `igniter` to use"
    @moduledoc __MODULE__.Docs.long_doc()

    use Mix.Task

    def run(_argv) do
      Mix.shell().error("""
      The task `soot_core.install` requires igniter. Add
      `{:igniter, "~> 0.9"}` to your project deps and try again, or
      invoke via:

          mix igniter.install soot_core

      For more information, see https://hexdocs.pm/igniter
      """)

      exit({:shutdown, 1})
    end
  end
end
