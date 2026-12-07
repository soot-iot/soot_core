defmodule SootCore.BrokerAuthTest do
  use ExUnit.Case, async: false

  @moduletag capture_log: true

  alias SootCore.BrokerAuth
  alias SootCore.Test.Factories

  doctest SootCore.BrokerAuth

  setup do
    Factories.reset_ets!()
    ctx = Factories.fresh_tenant!("acme")
    bootstrapped = Factories.bootstrapped_device!(ctx, "ACME-EU-WIDGET-0001-000001")
    {device, _key, enrolled} = Factories.enroll!(bootstrapped)
    leaf = X509.Certificate.from_pem!(enrolled["certificate_pem"])

    {:ok,
     Map.merge(ctx, %{
       device: device,
       bootstrap_certificate: bootstrapped.bootstrap_certificate,
       leaf: leaf,
       input: input(device.tenant_id, device.id)
     })}
  end

  # What a broker reports for a certificate with the operational subject.
  defp input(tenant_id, device_id) do
    %{
      "clientid" => device_id,
      "username" => tenant_id,
      "cert_common_name" => device_id,
      "cert_subject" => "CN=#{device_id},O=#{tenant_id}",
      "peerhost" => "203.0.113.9"
    }
  end

  defp second_device!(ctx, serial \\ "ACME-EU-WIDGET-0001-000002") do
    {device, _key, _body} = ctx |> Factories.bootstrapped_device!(serial) |> Factories.enroll!()
    device
  end

  describe "allow" do
    test "an operational device claiming its own ids", ctx do
      assert BrokerAuth.decide(ctx.input) == :allow
    end

    test "the subject as the certificate really carries it, in either notation", ctx do
      subject = ctx.leaf |> X509.Certificate.subject() |> X509.RDNSequence.to_string()
      assert subject == "/O=#{ctx.tenant.id}/CN=#{ctx.device.id}"

      for notation <- [
            subject,
            "O=#{ctx.tenant.id},CN=#{ctx.device.id}",
            "CN=#{ctx.device.id}, O=#{ctx.tenant.id}",
            "O = #{ctx.tenant.id}, CN = #{ctx.device.id}"
          ] do
        assert BrokerAuth.decide(%{ctx.input | "cert_subject" => notation}) == :allow
      end
    end

    test "atom keys work too", ctx do
      input = Map.new(ctx.input, fn {key, value} -> {String.to_atom(key), value} end)
      assert BrokerAuth.decide(input) == :allow
    end
  end

  describe "ignore" do
    test "no certificate fields: absent, nil, empty or \"undefined\"", ctx do
      base = Map.drop(ctx.input, ["cert_common_name", "cert_subject"])
      assert BrokerAuth.decide(base) == :ignore

      for blank <- [nil, "", "undefined"] do
        input = Map.merge(base, %{"cert_common_name" => blank, "cert_subject" => blank})
        assert BrokerAuth.decide(input) == :ignore
      end

      assert BrokerAuth.decide(%{}) == :ignore
      assert BrokerAuth.decide(%{"clientid" => "backend-1", "username" => "ingest"}) == :ignore
    end
  end

  describe "deny" do
    test "one certificate field without the other", ctx do
      assert {:deny, :client_id_is_not_certificate_cn} =
               BrokerAuth.decide(Map.delete(ctx.input, "cert_common_name"))

      assert {:deny, :subject_not_operational} =
               BrokerAuth.decide(Map.put(ctx.input, "cert_subject", ""))
    end

    test "another device's client id (same tenant)", ctx do
      victim = second_device!(ctx)

      assert {:deny, :client_id_is_not_certificate_cn} =
               BrokerAuth.decide(%{ctx.input | "clientid" => victim.id})
    end

    test "another tenant's username", ctx do
      other = Factories.fresh_tenant!("globex")

      assert {:deny, :username_is_not_certificate_tenant} =
               BrokerAuth.decide(%{ctx.input | "username" => other.tenant.id})
    end

    test "missing, empty or non-string client id and username", ctx do
      for bad <- [nil, "", "undefined", 7, String.upcase(ctx.device.id)] do
        assert {:deny, :client_id_not_a_device_id} =
                 BrokerAuth.decide(%{ctx.input | "clientid" => bad})
      end

      assert {:deny, :client_id_not_a_device_id} =
               BrokerAuth.decide(Map.delete(ctx.input, "clientid"))

      for bad <- [nil, "", "undefined", 7, String.upcase(ctx.tenant.id)] do
        assert {:deny, :username_is_not_certificate_tenant} =
                 BrokerAuth.decide(%{ctx.input | "username" => bad})
      end

      assert {:deny, :username_is_not_certificate_tenant} =
               BrokerAuth.decide(Map.delete(ctx.input, "username"))
    end

    test "the common name and the subject disagree", ctx do
      victim = second_device!(ctx)

      input = %{
        ctx.input
        | "clientid" => victim.id,
          "cert_common_name" => victim.id
      }

      assert {:deny, :client_id_is_not_subject_cn} = BrokerAuth.decide(input)
    end

    test "a subject that is not exactly O and CN, both UUIDs", ctx do
      t = ctx.tenant.id
      d = ctx.device.id

      for subject <- [
            "CN=#{d}",
            "O=#{t}",
            "CN=#{d},O=#{t},OU=extra",
            "CN=#{d},O=#{t},O=#{t}",
            "CN=#{d},CN=#{d}",
            "CN=#{d},OU=#{t}",
            "CN=#{d},O=acme",
            "CN=#{d},O=#{String.upcase(t)}",
            "garbage",
            7
          ] do
        assert {:deny, :subject_not_operational} =
                 BrokerAuth.decide(%{ctx.input | "cert_subject" => subject}),
               "expected a deny for #{inspect(subject)}"
      end
    end

    test "a well-formed identity with no device behind it", ctx do
      ghost = Ash.UUID.generate()
      assert {:deny, :unknown_device} = BrokerAuth.decide(input(ctx.tenant.id, ghost))
    end

    test "a device named under a tenant it does not belong to", ctx do
      other = Factories.fresh_tenant!("globex")

      assert {:deny, :device_not_in_certificate_tenant} =
               BrokerAuth.decide(input(other.tenant.id, ctx.device.id))
    end

    test "a device that is not operational: bootstrapped, quarantined, retired", ctx do
      bootstrapped = Factories.bootstrapped_device!(ctx, "ACME-EU-WIDGET-0001-000003")

      assert {:deny, {:device_not_operational, :bootstrapped}} =
               BrokerAuth.decide(input(ctx.tenant.id, bootstrapped.device.id))

      {:ok, _} = SootCore.Device.quarantine(ctx.device, authorize?: false)
      assert {:deny, {:device_not_operational, :quarantined}} = BrokerAuth.decide(ctx.input)

      {:ok, device} = Ash.get(SootCore.Device, ctx.device.id, authorize?: false)
      {:ok, _} = SootCore.Device.retire(device, authorize?: false)
      assert {:deny, {:device_not_operational, :retired}} = BrokerAuth.decide(ctx.input)
    end

    test "a tenant that is not active", ctx do
      {:ok, tenant} = SootCore.Tenant.suspend(ctx.tenant, authorize?: false)
      assert {:deny, {:tenant_not_active, :suspended}} = BrokerAuth.decide(ctx.input)

      {:ok, _} = SootCore.Tenant.reactivate(tenant, authorize?: false)
      assert BrokerAuth.decide(ctx.input) == :allow
    end

    test "a revoked operational certificate", ctx do
      {:ok, cert} =
        Ash.get(AshPki.Certificate, ctx.device.operational_certificate_id, authorize?: false)

      {:ok, _} = AshPki.Certificate.revoke(cert, %{reason: :key_compromise}, authorize?: false)

      assert {:deny, {:certificate_not_active, :revoked}} = BrokerAuth.decide(ctx.input)
    end

    test "an operational certificate that is gone, expired, or carries another subject", ctx do
      {:ok, cert} =
        Ash.get(AshPki.Certificate, ctx.device.operational_certificate_id, authorize?: false)

      Ash.Seed.update!(cert, %{not_after: DateTime.add(DateTime.utc_now(), -60, :second)})
      assert {:deny, :certificate_expired} = BrokerAuth.decide(ctx.input)

      # As issued before the backend wrote the subject: the device's own words.
      Ash.Seed.update!(cert, %{
        not_after: DateTime.add(DateTime.utc_now(), 3600, :second),
        subject_dn: "/CN=whatever"
      })

      assert {:deny, :operational_certificate_predates_identity_subject} =
               BrokerAuth.decide(ctx.input)

      Ash.Seed.update!(ctx.device, %{operational_certificate_id: Ash.UUID.generate()})
      assert {:deny, :no_operational_certificate} = BrokerAuth.decide(ctx.input)

      Ash.Seed.update!(ctx.device, %{operational_certificate_id: nil})
      assert {:deny, :no_operational_certificate} = BrokerAuth.decide(ctx.input)
    end

    test "something that is not a map" do
      assert {:deny, :malformed_request} = BrokerAuth.decide("clientid=x")
      assert {:deny, :malformed_request} = BrokerAuth.decide(nil)
    end
  end

  describe "bootstrap certificates" do
    test "a bootstrap certificate's names never pass, before or after enrollment", ctx do
      # The factory's bootstrap certificates are /CN=<serial>.
      cert = X509.Certificate.from_pem!(ctx.bootstrap_certificate.certificate_pem)
      [cn] = cert |> X509.Certificate.subject() |> X509.RDNSequence.get_attr(:commonName)

      input = %{
        ctx.input
        | "cert_common_name" => cn,
          "cert_subject" => "CN=#{cn}"
      }

      assert {:deny, :client_id_is_not_certificate_cn} = BrokerAuth.decide(input)
      # Even claiming the serial as client id.
      assert {:deny, :client_id_not_a_device_id} =
               BrokerAuth.decide(%{input | "clientid" => cn})
    end

    test "a certificate with an operational-looking subject cannot become a bootstrap certificate",
         ctx do
      victim = ctx.device
      key = X509.PrivateKey.new_ec(:secp256r1)

      {:ok, lookalike} =
        AshPki.Certificate.issue(
          ctx.intermediate.id,
          key |> X509.CSR.new("/CN=x") |> X509.CSR.to_pem(),
          %{subject: BrokerAuth.subject(victim.tenant_id, victim.id)},
          authorize?: false
        )

      {:ok, fresh} =
        SootCore.Device.create_unprovisioned(ctx.tenant.id, "ACME-EU-WIDGET-0001-000009",
          authorize?: false
        )

      assert {:error, error} = SootCore.Device.bootstrap(fresh, lookalike.id, authorize?: false)
      assert Exception.message(error) =~ "cannot be a bootstrap certificate"

      {:ok, fresh} = Ash.get(SootCore.Device, fresh.id, authorize?: false)
      assert fresh.state == :unprovisioned
      assert is_nil(fresh.bootstrap_certificate_id)
    end
  end

  describe "parse_subject/1" do
    test "round-trips subject/2 for UUIDs only" do
      t = Ash.UUID.generate()
      d = Ash.UUID.generate()

      assert BrokerAuth.parse_subject(BrokerAuth.subject(t, d)) ==
               {:ok, %{tenant_id: t, device_id: d}}

      assert BrokerAuth.parse_subject(BrokerAuth.subject("acme", d)) == :error
      assert BrokerAuth.parse_subject(nil) == :error
      assert BrokerAuth.parse_subject("") == :error
    end
  end
end
