defmodule SootCore.Plug.BrokerAuthTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Plug.Test
  import Plug.Conn

  alias SootCore.Plug.BrokerAuth
  alias SootCore.Test.Factories

  @secret "0123456789abcdef0123456789abcdef-test-secret"

  setup do
    Factories.reset_ets!()
    previous = Application.fetch_env(:soot_core, :broker_auth_secret)
    Application.put_env(:soot_core, :broker_auth_secret, @secret)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:soot_core, :broker_auth_secret, value)
        :error -> Application.delete_env(:soot_core, :broker_auth_secret)
      end
    end)

    ctx = Factories.fresh_tenant!("acme")

    {device, _key, _body} =
      ctx |> Factories.bootstrapped_device!("ACME-EU-WIDGET-0001-000001") |> Factories.enroll!()

    body = %{
      "clientid" => device.id,
      "username" => device.tenant_id,
      "cert_common_name" => device.id,
      "cert_subject" => "CN=#{device.id},O=#{device.tenant_id}",
      "peerhost" => "203.0.113.9"
    }

    {:ok, Map.merge(ctx, %{device: device, body: body})}
  end

  defp request(body, opts \\ []) do
    raw = if is_binary(body), do: body, else: Jason.encode!(body)

    conn(Keyword.get(opts, :method, :post), "/broker/auth", raw)
    |> put_req_header("content-type", "application/json")
    |> then(fn conn ->
      case Keyword.get(opts, :authorization, "Bearer " <> @secret) do
        nil -> conn
        value -> put_req_header(conn, "authorization", value)
      end
    end)
  end

  defp call(conn, opts \\ []) do
    conn = BrokerAuth.call(conn, BrokerAuth.init(opts))
    assert conn.halted
    assert get_resp_header(conn, "content-type") == ["application/json; charset=utf-8"]
    {conn.status, Jason.decode!(conn.resp_body)}
  end

  describe "decisions" do
    test "allow", ctx do
      assert call(request(ctx.body)) == {200, %{"result" => "allow", "is_superuser" => false}}
    end

    test "deny, with the reason in the log and not in the response", ctx do
      body = %{ctx.body | "username" => Ash.UUID.generate()}

      Logger.put_module_level(BrokerAuth, :info)
      on_exit(fn -> Logger.delete_module_level(BrokerAuth) end)

      log =
        capture_log([level: :info], fn ->
          assert call(request(body)) == {200, %{"result" => "deny"}}
        end)

      assert log =~ "username_is_not_certificate_tenant"
      assert log =~ "203.0.113.9"
    end

    test "ignore when there are no certificate fields", ctx do
      body = Map.drop(ctx.body, ["cert_common_name", "cert_subject"])
      assert call(request(body)) == {200, %{"result" => "ignore"}}

      body = Map.merge(ctx.body, %{"cert_common_name" => "", "cert_subject" => ""})
      assert call(request(body)) == {200, %{"result" => "ignore"}}
    end

    test "a body that is not a JSON object is a deny" do
      for raw <- ["", "not json", "[1,2]", "\"x\"", "null"] do
        assert call(request(raw)) == {200, %{"result" => "deny"}}
      end
    end

    test "a body over 16 KiB is a deny", ctx do
      body = Map.put(ctx.body, "padding", String.duplicate("x", 17 * 1024))
      assert call(request(body)) == {200, %{"result" => "deny"}}
    end

    test "a body already parsed by Plug.Parsers (Phoenix endpoint)", ctx do
      parsers = Plug.Parsers.init(parsers: [:json], json_decoder: Jason)

      assert ctx.body |> request() |> Plug.Parsers.call(parsers) |> call() ==
               {200, %{"result" => "allow", "is_superuser" => false}}

      # Plug.Parsers wraps JSON that is not an object; that is not "no certificate".
      assert "[1]" |> request() |> Plug.Parsers.call(parsers) |> call() ==
               {200, %{"result" => "deny"}}
    end
  end

  describe "the shared secret" do
    test "missing, malformed or wrong authorization is 401 and nothing is decided", ctx do
      for authorization <- [
            nil,
            "",
            @secret,
            "Basic " <> @secret,
            "Bearer ",
            "Bearer " <> String.slice(@secret, 0..-2//1),
            "Bearer " <> @secret <> "x",
            "bearer " <> @secret
          ] do
        assert call(request(ctx.body, authorization: authorization)) ==
                 {401, %{"error" => "unauthorized"}}
      end
    end

    test "is checked before the method" do
      assert call(request("", method: :get, authorization: nil)) ==
               {401, %{"error" => "unauthorized"}}

      assert call(request("", method: :get)) == {405, %{"error" => "method_not_allowed"}}
    end

    test "without a configured secret every request is 503, even a correct-looking one", ctx do
      for unusable <- [nil, "", "short", :atom] do
        Application.put_env(:soot_core, :broker_auth_secret, unusable)

        log =
          capture_log(fn ->
            assert call(request(ctx.body, authorization: "Bearer #{unusable}")) ==
                     {503, %{"error" => "broker_auth_not_configured"}}
          end)

        assert log =~ "broker_auth_secret"
        assert_raise ArgumentError, ~r/broker_auth_secret/, fn -> BrokerAuth.secret!() end
      end

      Application.delete_env(:soot_core, :broker_auth_secret)

      capture_log(fn ->
        assert call(request(ctx.body, authorization: "Bearer ")) ==
                 {503, %{"error" => "broker_auth_not_configured"}}
      end)
    end

    test "secret!/0 returns the configured secret" do
      assert BrokerAuth.secret!() == @secret
    end

    test "the :secret option overrides the application environment", ctx do
      other = String.duplicate("s", 40)

      assert call(request(ctx.body, authorization: "Bearer " <> other), secret: other) ==
               {200, %{"result" => "allow", "is_superuser" => false}}

      assert call(request(ctx.body), secret: other) == {401, %{"error" => "unauthorized"}}
    end

    test "init/1 refuses a :secret that is too short" do
      assert_raise ArgumentError, ~r/at least 32 bytes/, fn ->
        BrokerAuth.init(secret: "short")
      end

      assert_raise ArgumentError, fn -> BrokerAuth.init(secret: nil) end
    end
  end
end
