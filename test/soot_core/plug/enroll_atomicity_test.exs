defmodule SootCore.Plug.EnrollAtomicityTest do
  @moduledoc """
  Enrollment is single-use and all-or-nothing: under concurrency, and
  when any of its three writes fails. Runs against the library's default
  resources, against a non-transactional trio with failure injection
  (lock + compensation path) and against a transactional trio
  (transaction path).
  """

  use ExUnit.Case, async: false

  @moduletag capture_log: true

  import ExUnit.CaptureLog
  import Plug.Conn
  import Plug.Test

  alias SootCore.Test.Factories
  alias SootCore.Test.Fault
  alias SootCore.Test.MTLS, as: TestMTLS

  @sets %{
    default: %{
      token: SootCore.EnrollmentToken,
      device: SootCore.Device,
      certificate: AshPki.Certificate
    },
    plain: %{
      token: SootCore.Test.Plain.EnrollmentToken,
      device: SootCore.Test.Plain.Device,
      certificate: SootCore.Test.Plain.Certificate
    },
    tx: %{
      token: SootCore.Test.Tx.EnrollmentToken,
      device: SootCore.Test.Tx.Device,
      certificate: SootCore.Test.Tx.Certificate
    }
  }

  # The ETS transaction layer resolves lock waits slowly, so the
  # transactional run uses fewer parallel requests.
  @parallel %{default: 24, plain: 24, tx: 8}
  @rounds %{default: 6, plain: 6, tx: 2}

  setup ctx do
    set = Map.fetch!(@sets, ctx.set)

    previous = [
      {:soot_core, :enrollment_token, Application.fetch_env(:soot_core, :enrollment_token)},
      {:soot_core, :device, Application.fetch_env(:soot_core, :device)},
      {:ash_pki, :certificate, Application.fetch_env(:ash_pki, :certificate)}
    ]

    Application.put_env(:soot_core, :enrollment_token, set.token)
    Application.put_env(:soot_core, :device, set.device)
    Application.put_env(:ash_pki, :certificate, set.certificate)
    Fault.disarm_all()

    on_exit(fn ->
      Fault.disarm_all()

      for {app, key, value} <- previous do
        case value do
          {:ok, value} -> Application.put_env(app, key, value)
          :error -> Application.delete_env(app, key)
        end
      end
    end)

    Factories.reset_ets!()
    tenant_ctx = Factories.fresh_tenant!("acme")
    bootstrap = Factories.bootstrapped_device!(tenant_ctx, "ACME-EU-WIDGET-0001-000001")

    {:ok, tenant_ctx |> Map.merge(bootstrap) |> Map.put(:resources, set)}
  end

  defp csr_pem do
    X509.PrivateKey.new_ec(:secp256r1)
    |> X509.CSR.new("/CN=device-operational")
    |> X509.CSR.to_pem()
  end

  defp enroll(ctx, token \\ nil), do: ctx |> authenticated(token) |> SootCore.Plug.Enroll.call([])

  # A request that has passed mTLS and is about to reach the enroll plug.
  defp authenticated(ctx, token \\ nil) do
    body = %{"token" => token || ctx.plaintext_token, "csr_pem" => csr_pem()}
    pem = ctx.bootstrap_certificate.certificate_pem

    conn(:post, "/enroll", Jason.encode!(body))
    |> put_req_header("content-type", "application/json")
    |> TestMTLS.authenticate(pem,
      require_known_certificate: true,
      certificate: ctx.resources.certificate
    )
  end

  defp error_code(conn), do: Jason.decode!(conn.resp_body)["error"]

  defp device(ctx), do: Ash.get!(ctx.resources.device, ctx.device.id, authorize?: false)
  defp token(ctx, id), do: Ash.get!(ctx.resources.token, id, authorize?: false)
  defp certificates(ctx), do: Ash.read!(ctx.resources.certificate, authorize?: false)

  # Still-valid certificates that are not some device's bootstrap certificate.
  defp live_operational_certificates(ctx) do
    bootstrap_ids =
      ctx.resources.device
      |> Ash.read!(authorize?: false)
      |> MapSet.new(& &1.bootstrap_certificate_id)

    operational_elsewhere =
      ctx.resources.device
      |> Ash.read!(authorize?: false)
      |> Enum.reject(&(&1.id == ctx.device.id))
      |> MapSet.new(& &1.operational_certificate_id)

    Enum.filter(
      certificates(ctx),
      &(&1.status == :active and &1.id not in bootstrap_ids and
          &1.id not in operational_elsewhere)
    )
  end

  defp assert_nothing_happened(ctx) do
    assert device(ctx).state == :bootstrapped
    assert is_nil(device(ctx).operational_certificate_id)
    assert is_nil(token(ctx, ctx.enrollment_token.id).used_at)
    assert live_operational_certificates(ctx) == []
  end

  defp assert_enrolled(ctx) do
    assert [cert] = live_operational_certificates(ctx)
    assert %{state: :operational, operational_certificate_id: cert_id} = device(ctx)
    assert cert_id == cert.id
    cert
  end

  # Runs the enroll plug on all the prepared requests at the same moment:
  # every task is parked right before the plug and released together.
  defp enroll_at_once(conns) do
    tasks =
      for conn <- conns do
        Task.async(fn ->
          receive do
            :go -> SootCore.Plug.Enroll.call(conn, [])
          end
        end)
      end

    Enum.each(tasks, &send(&1.pid, :go))
    Task.await_many(tasks, 60_000)
  end

  for set <- [:default, :plain, :tx] do
    describe "#{set} resources: concurrency" do
      @describetag set: set

      test "takes the expected path", ctx do
        transactional? =
          Enum.all?(Map.values(ctx.resources), &Ash.DataLayer.data_layer_can?(&1, :transact))

        assert transactional? == (unquote(set) == :tx)
      end

      test "a single request enrolls the device", ctx do
        conn = enroll(ctx)
        assert conn.status == 200
        cert = assert_enrolled(ctx)
        assert Jason.decode!(conn.resp_body)["certificate_pem"] == cert.certificate_pem
        assert token(ctx, ctx.enrollment_token.id).used_at
        assert length(certificates(ctx)) == 2
      end

      # The race window is narrow, so it is run several times, each time
      # on a freshly bootstrapped device.
      test "of many parallel requests with one token exactly one succeeds", ctx do
        parallel = @parallel[ctx.set]

        for round <- 1..@rounds[ctx.set] do
          ctx = Map.merge(ctx, Factories.bootstrapped_device!(ctx, "RACE-DEVICE-#{round}"))
          before = length(certificates(ctx))

          conns = enroll_at_once(for _ <- 1..parallel, do: authenticated(ctx))

          assert [winner] = Enum.filter(conns, &(&1.status == 200))
          losers = conns -- [winner]
          assert length(losers) == parallel - 1

          for loser <- losers do
            assert {loser.status, error_code(loser)} in [
                     {403, "invalid_token"},
                     {409, "transition_failed"}
                   ]
          end

          cert = assert_enrolled(ctx)
          assert Jason.decode!(winner.resp_body)["certificate_pem"] == cert.certificate_pem

          # No certificate was issued for a losing request, not even a revoked one.
          assert length(certificates(ctx)) == before + 1
        end
      end

      test "of parallel requests with different tokens for one device exactly one succeeds",
           ctx do
        tokens =
          for _ <- 1..@parallel[ctx.set] do
            {:ok, et, plaintext} = Factories.mint_token(ctx.tenant.id, ctx.device.id)
            {et.id, plaintext}
          end

        conns = enroll_at_once(for {_id, plaintext} <- tokens, do: authenticated(ctx, plaintext))

        assert [_winner] = Enum.filter(conns, &(&1.status == 200))

        for loser <- Enum.reject(conns, &(&1.status == 200)) do
          assert {loser.status, error_code(loser)} == {409, "transition_failed"}
        end

        assert_enrolled(ctx)

        # Only the winning request spent its token.
        used = Enum.count(tokens, fn {id, _} -> token(ctx, id).used_at end)
        assert used == 1
      end

      test "a replay after success is refused and changes nothing", ctx do
        assert enroll(ctx).status == 200
        cert = assert_enrolled(ctx)

        replay = enroll(ctx)
        assert {replay.status, error_code(replay)} == {403, "invalid_token"}
        assert assert_enrolled(ctx).id == cert.id
        assert length(certificates(ctx)) == 2
      end
    end
  end

  for set <- [:plain, :tx] do
    describe "#{set} resources: a failing step leaves nothing behind" do
      @describetag set: set

      for fault <- [:error, :raise] do
        test "claiming the token fails (#{fault})", ctx do
          Fault.arm(:token, :consume, unquote(fault))

          conn = enroll(ctx)
          assert {conn.status, error_code(conn)} == {500, "internal_error"}
          assert_nothing_happened(ctx)
          assert length(certificates(ctx)) == 1

          Fault.disarm_all()
          assert enroll(ctx).status == 200
          assert_enrolled(ctx)
        end

        test "issuing the certificate fails (#{fault})", ctx do
          Fault.arm(:certificate, :issue, unquote(fault))

          conn = enroll(ctx)
          assert {conn.status, error_code(conn)} == {500, "issuance_failed"}
          assert_nothing_happened(ctx)
          assert length(certificates(ctx)) == 1

          Fault.disarm_all()
          assert enroll(ctx).status == 200
          assert_enrolled(ctx)
        end

        test "moving the device to :operational fails (#{fault})", ctx do
          Fault.arm(:device, :enroll, unquote(fault))

          conn = enroll(ctx)
          assert {conn.status, error_code(conn)} == {500, "internal_error"}
          assert_nothing_happened(ctx)
          assert_issued_certificate_gone(ctx, unquote(set))

          Fault.disarm_all()
          assert enroll(ctx).status == 200
          assert_enrolled(ctx)
        end
      end

      test "the device leaves :bootstrapped while its certificate is being issued", ctx do
        Fault.arm(:certificate, :issue, {:sleep, 300})

        request = Task.async(fn -> enroll(ctx) end)
        Process.sleep(100)
        {:ok, _} = ctx.resources.device.quarantine(ctx.device, authorize?: false)
        conn = Task.await(request, 30_000)

        assert {conn.status, error_code(conn)} == {409, "transition_failed"}
        assert device(ctx).state == :quarantined
        assert is_nil(device(ctx).operational_certificate_id)
        assert is_nil(token(ctx, ctx.enrollment_token.id).used_at)
        assert live_operational_certificates(ctx) == []
        assert_issued_certificate_gone(ctx, unquote(set))
      end
    end
  end

  describe "plain resources: compensation" do
    @describetag set: :plain

    test "a certificate issued for a failed enrollment is revoked", ctx do
      Fault.arm(:device, :enroll, :error)
      assert enroll(ctx).status == 500

      assert [revoked] = certificates(ctx) -- [ctx.bootstrap_certificate]
      assert revoked.id != ctx.bootstrap_certificate.id
      assert revoked.status == :revoked
      assert revoked.revocation_reason == :cessation_of_operation
      assert revoked.revoked_at
    end

    test "when undoing fails too, it says so and still leaves no live certificate behind",
         ctx do
      Fault.arm(:device, :enroll, :error)
      Fault.arm(:token, :release, :error)

      log =
        capture_log(fn ->
          conn = enroll(ctx)
          assert {conn.status, error_code(conn)} == {500, "internal_error"}
        end)

      assert log =~ "could not release enrollment token #{ctx.enrollment_token.id}"
      assert log =~ "manual cleanup"

      # The token stays spent (the safe side); the certificate is revoked.
      assert token(ctx, ctx.enrollment_token.id).used_at
      assert live_operational_certificates(ctx) == []
      assert device(ctx).state == :bootstrapped
    end

    test "a certificate that cannot be revoked is reported", ctx do
      Fault.arm(:device, :enroll, :error)
      Fault.arm(:certificate, :revoke, :raise)

      log = capture_log(fn -> assert enroll(ctx).status == 500 end)

      assert log =~ "could not revoke operational certificate"
      assert log =~ "manual cleanup"
      assert is_nil(token(ctx, ctx.enrollment_token.id).used_at)
      assert device(ctx).state == :bootstrapped
    end
  end

  # After a failure past issuance: with a transaction the certificate row
  # never existed; with compensation it exists and is revoked.
  defp assert_issued_certificate_gone(ctx, :tx), do: assert(length(certificates(ctx)) == 1)

  defp assert_issued_certificate_gone(ctx, :plain) do
    assert [revoked] = Enum.reject(certificates(ctx), &(&1.id == ctx.bootstrap_certificate.id))
    assert revoked.status == :revoked
  end
end
