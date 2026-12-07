defmodule SootCore.Test.MTLS do
  @moduledoc """
  Puts a client certificate on a test conn the way a TLS-terminating web
  server does (as the connection's peer certificate) and runs
  `AshPki.Plug.MTLS` on it.
  """

  @doc "Attach `certificate_pem` as the TLS peer certificate of `conn`."
  def with_peer_certificate(conn, certificate_pem) do
    der = certificate_pem |> X509.Certificate.from_pem!() |> X509.Certificate.to_der()
    Plug.Test.put_peer_data(conn, %{address: {203, 0, 113, 9}, port: 4711, ssl_cert: der})
  end

  @doc "Attach the certificate and run `AshPki.Plug.MTLS` with `opts`."
  def authenticate(conn, certificate_pem, opts \\ []) do
    conn
    |> with_peer_certificate(certificate_pem)
    |> AshPki.Plug.MTLS.call(AshPki.Plug.MTLS.init(opts))
  end
end
