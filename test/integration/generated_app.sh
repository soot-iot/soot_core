#!/usr/bin/env bash
# End-to-end check of `mix soot_core.install` against a freshly generated
# application on Postgres.
#
#   DATABASE_URL=ecto://postgres:postgres@127.0.0.1:5432/soot_core_generated_app \
#     test/integration/generated_app.sh
#
# Creates a throwaway Mix project in a temp directory that depends on this
# checkout, runs the installer, generates and runs the migrations, and then
# runs test/integration/generated_app_check.exs inside the app: enrollment
# (single, concurrent, failing mid-way) in real transactions, the device
# actor policies as SQL filters, the broker authentication endpoint,
# retire, CSV import. The database named in
# DATABASE_URL is created by the script and dropped again at the end.
set -euo pipefail

: "${DATABASE_URL:?set DATABASE_URL to a database this script may create and drop}"

repo="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
app="$work/fleet_host"
export MIX_ENV=dev

cleanup() {
  status=$?
  if [ -d "$app/_build" ]; then (cd "$app" && mix ecto.drop --quiet >/dev/null 2>&1 || true); fi
  rm -rf "$work"
  exit $status
}
trap cleanup EXIT

step() { printf '\n==> %s\n' "$*"; }

step "Generating host application in $app"
(cd "$work" && mix new fleet_host --sup >/dev/null)
cd "$app"

cat > mix.exs <<MIX
defmodule FleetHost.MixProject do
  use Mix.Project

  def project do
    [app: :fleet_host, version: "0.1.0", elixir: "~> 1.18", deps: deps()]
  end

  def application do
    [extra_applications: [:logger], mod: {FleetHost.Application, []}]
  end

  defp deps do
    [
      {:soot_core, path: "$repo"},
      {:ash_postgres, "~> 2.16"},
      {:igniter, "~> 0.9"}
    ]
  end
end
MIX

mkdir -p config
cat > config/config.exs <<'CONFIG'
import Config
CONFIG

mix deps.get >/dev/null

step "mix soot_core.install"
mix soot_core.install --yes

# Point the generated Repo at the database under test. A pool larger than
# the number of parallel enrollments the check fires.
cat >> config/dev.exs <<'CONFIG'

config :fleet_host, FleetHost.Repo, url: System.fetch_env!("DATABASE_URL"), pool_size: 30
config :logger, level: :warning

# The secret the MQTT broker presents to SootCore.Plug.BrokerAuth. The
# installer only wires it for :prod (from the environment).
config :soot_core, broker_auth_secret: "generated-app-broker-secret-0123456789abcdef"
CONFIG

step "config/runtime.exs reads the broker secret from the environment in :prod"
grep -q 'config :soot_core, broker_auth_secret: System.fetch_env!("SOOT_BROKER_AUTH_SECRET")' \
  config/runtime.exs || { echo "runtime.exs does not configure broker_auth_secret"; exit 1; }

step "mix format --check-formatted (the generated code follows the exported formatter rules)"
mix format --check-formatted

step "mix compile --warnings-as-errors"
mix compile --warnings-as-errors

step "The installer's codegen: one migration, install_soot_core, with the fleet and the PKI tables"
# (plus the `_extensions_1` migration AshPostgres writes alongside it)
ls priv/repo/migrations/*_install_soot_core.exs >/dev/null ||
  { echo "no migration named install_soot_core: $(ls priv/repo/migrations)"; exit 1; }
if ls priv/repo/migrations | grep -v -E '_install_soot_core(_extensions_[0-9]+)?\.exs$'; then
  echo "migrations not named after install_soot_core"; exit 1
fi
migrations="$(ls priv/repo/migrations | wc -l)"
for table in tenants serial_schemes production_batches devices device_shadows \
  device_enrollment_tokens certificate_authorities certificates revocation_lists enrollment_tokens; do
  grep -rq "create table(:$table," priv/repo/migrations ||
    { echo "no migration creates table $table"; exit 1; }
done

step "mix ash.setup"
mix ash.setup

step "mix ash.codegen --check (nothing left to generate)"
mix ash.codegen --check

step "Running the installer again generates no migration"
mix soot_core.install --yes
test "$(ls priv/repo/migrations | wc -l)" = "$migrations" ||
  { echo "re-running the installer generated migrations: $(ls priv/repo/migrations)"; exit 1; }
mix ash.codegen --check

step "Checks inside the application"
mix run "$repo/test/integration/generated_app_check.exs"

# Last, because it rewrites the schema: a resource that is gone (file,
# snapshot and table) is generated again by the installer, and the
# migration for it must not reuse the name of the first one, or Ecto
# refuses to migrate at all.
step "Re-installing after a generated resource was deleted: a second, differently named migration"
mix run --no-start -e '
  {:ok, _} = Application.ensure_all_started(:ecto_sql)
  {:ok, _} = Application.ensure_all_started(:postgrex)
  {:ok, _} = FleetHost.Repo.start_link()
  FleetHost.Repo.query!("DROP TABLE device_shadows")
' || { echo "could not drop device_shadows"; exit 1; }
rm lib/fleet_host/device_shadow.ex
rm -rf priv/resource_snapshots/repo/device_shadows
mix soot_core.install --yes
test -f lib/fleet_host/device_shadow.ex || { echo "installer did not generate DeviceShadow again"; exit 1; }
ls priv/repo/migrations/*_install_soot_core_2.exs >/dev/null ||
  { echo "no migration named install_soot_core_2: $(ls priv/repo/migrations)"; exit 1; }
test "$(ls priv/repo/migrations/*_install_soot_core.exs | wc -l)" = 1 ||
  { echo "two migrations named install_soot_core"; exit 1; }
mix ash.migrate
mix ash.codegen --check

step "generated app OK"
