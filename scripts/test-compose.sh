#!/usr/bin/env bash
# Tests a Docker Compose setup against real Postgres data volumes. Used by the Compose workflow.
#
#   scripts/test-compose.sh fresh
#       Starts the setup on an empty volume and waits until Postgres and the app are healthy.
#       Creates the first account and known data, recreates the containers and checks that
#       everything is still there.
#
#   scripts/test-compose.sh upgrade --from-image postgres:17-alpine
#   scripts/test-compose.sh upgrade --from-compose old-compose.yaml
#       Creates the volume with an older Postgres major (that image in place of the postgres
#       service's image, or an older version of the Compose file), lets the app migrate it and
#       writes known data. Then starts the current Compose file on the same volume, the way
#       `docker compose pull && docker compose up -d` does, and checks that Postgres was upgraded,
#       the data is unchanged and the app is healthy. With --from-compose the test is skipped
#       when the old file already runs the same Postgres major.
#
# Options (before the command):
#   --compose FILE   Compose file to test, default deploy/compose/compose.yaml. For a file without
#                    a `halyard` service (the development docker-compose.yml) only Postgres is tested.
#
# Environment:
#   HALYARD_VERSION  Tag of ghcr.io/modlogtv/halyard to run, required when the file has the app.
#                    Build this checkout first: docker build -t ghcr.io/modlogtv/halyard:dev .
#   HALYARD_PORT     Host port for the app, default 38080.
#   POSTGRES_PORT    Host port for the development Postgres, default 38432.
#
# Each run uses its own Compose project and removes its containers and volumes when it ends.
set -euo pipefail

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
compose_file=$repo/deploy/compose/compose.yaml

usage() {
  sed -n '2,/^set -euo/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//' >&2
  exit 2
}

if [ "${1:-}" = --compose ] && [ -n "${2:-}" ]; then
  compose_file=$(realpath -m "$2")
  shift 2
fi
command=${1:-}
seed_image=
seed_compose=
case "$command:${2:-}" in
  fresh:) ;;
  upgrade:--from-image) seed_image=${3:-} ;;
  upgrade:--from-compose) seed_compose=${3:+$(realpath -m "$3")} ;;
  *) usage ;;
esac
[ "$command" = fresh ] || { [ $# -eq 3 ] && [ -n "$seed_image$seed_compose" ]; } || usage

log() { printf '\n==> %s\n' "$*"; }
fail() {
  printf '::error::%s\n' "$*" >&2
  exit 1
}

for file in "$compose_file" ${seed_compose:+"$seed_compose"}; do
  [ -f "$file" ] || fail "No such file: $file"
done

tmp=$(mktemp -d)
project=halyard-compose-test-$$
port=${HALYARD_PORT:-38080}
base_url=http://127.0.0.1:$port

# Secrets and ports for the test, in place of a .env next to the Compose file.
cat >"$tmp/test.env" <<EOF
POSTGRES_PASSWORD=compose-test-password
BETTER_AUTH_SECRET=compose-test-secret-compose-test-secret
BETTER_AUTH_URL=$base_url
HALYARD_VERSION=${HALYARD_VERSION:-}
HALYARD_BIND=127.0.0.1
HALYARD_PORT=$port
POSTGRES_PORT=${POSTGRES_PORT:-38432}
EOF

# Memory caps for the test containers, applied on top of every Compose file below.
printf 'services:\n  postgres:\n    mem_limit: 1g\n' >"$tmp/limits.yaml"

compose() { # compose FILE ARGS...: docker compose in this test's project
  local file=$1
  shift
  docker compose --project-name "$project" --env-file "$tmp/test.env" -f "$file" -f "$tmp/limits.yaml" "$@"
}
dc() { compose "$compose_file" "$@"; }

cleanup() {
  local status=$? volumes volume
  if [ "$status" -ne 0 ]; then
    log "Failed, container logs"
    dc logs --no-color --tail=150 || true
  fi
  # `down --volumes` misses anonymous volumes that Compose carried over to a recreated container.
  volumes=$(dc ps -aq | xargs -r docker inspect -f '{{range .Mounts}}{{.Name}} {{end}}' 2>/dev/null || true)
  dc down --volumes --remove-orphans --timeout 30 >/dev/null 2>&1 || true
  for volume in $volumes; do docker volume rm "$volume" >/dev/null 2>&1 || true; done
  rm -rf "$tmp"
  exit "$status"
}
trap cleanup EXIT

app=false
if dc config --services | grep -qx halyard; then
  app=true
  [ -n "${HALYARD_VERSION:-}" ] || fail "Set HALYARD_VERSION to the tag of a local ghcr.io/modlogtv/halyard image"
  printf '  halyard:\n    mem_limit: 1g\n' >>"$tmp/limits.yaml"
fi

major() { # major of a Postgres image reference: pgautoupgrade/pgautoupgrade:19-alpine -> 19
  local tag=${1##*:}
  echo "${tag%%[!0-9]*}"
}
target_image=$(dc config --images postgres)
target=$(major "$target_image")

psql_q() { # psql_q ARGS...: SQL in the halyard database, unaligned output without headers
  dc exec -T postgres psql -U halyard -d halyard -v ON_ERROR_STOP=1 -X -q -t -A "$@"
}

wait_postgres() {
  local id status=
  for _ in $(seq 1 300); do
    id=$(dc ps -q postgres)
    if [ -n "$id" ]; then
      status=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$id")
      [ "$status" = healthy ] && return 0
    fi
    sleep 2
  done
  fail "Postgres did not become healthy (last status: ${status:-none})"
}

wait_app() {
  [ "$app" = true ] || return 0
  for _ in $(seq 1 90); do
    if curl -fsS "$base_url/healthz" 2>/dev/null; then
      echo
      return 0
    fi
    sleep 2
  done
  fail "The app did not become healthy at $base_url/healthz"
}

check_postgres() { # check_postgres MAJOR: server version, data location, no upgrade leftovers
  local expected=$1 actual data_dir leftovers
  actual=$(psql_q -c "select current_setting('server_version_num')::int / 10000")
  data_dir=$(psql_q -c 'show data_directory')
  echo "Postgres $(psql_q -c 'show server_version'), data in $data_dir"
  [ "$actual" = "$expected" ] || fail "Postgres major is $actual, expected $expected"
  # The data must be in the halyard-pgdata volume, not in the image's anonymous volume.
  [ "$data_dir" = /var/lib/postgresql/data ] || fail "Data directory is $data_dir, expected /var/lib/postgresql/data"
  [ "$(dc exec -T postgres cat /var/lib/postgresql/data/PG_VERSION)" = "$expected" ] ||
    fail "PG_VERSION in the volume is not $expected"
  # pgautoupgrade's staging directories and lock file are gone after a successful upgrade.
  # shellcheck disable=SC2016 # $f expands in the container's shell
  leftovers=$(dc exec -T postgres sh -c \
    'cd /var/lib/postgresql/data && for f in old new upgrade_in_progress.lock; do [ ! -e "$f" ] || echo "$f"; done')
  [ -z "$leftovers" ] || fail "Upgrade leftovers in the data directory: $leftovers"
}

check_migrations() { # every migration of this checkout is applied
  [ "$app" = true ] || return 0
  local expected applied
  expected=$(find "$repo/apps/web/drizzle" -maxdepth 1 -name '*.sql' | wc -l)
  applied=$(psql_q -c 'select count(*) from drizzle.__drizzle_migrations')
  echo "migrations applied: $applied of $expected"
  [ "$applied" -eq "$expected" ] || fail "$applied migrations applied, expected $expected"
}

account='{"name":"Compose Test","email":"compose-test@example.com","password":"compose-test-password"}'

auth() { # auth PATH: POST the test account to a better-auth endpoint, prints the HTTP status
  curl -sS -o "$tmp/auth.json" -w '%{http_code}' -X POST "$base_url/api/auth$1" \
    -H 'Content-Type: application/json' -H "Origin: $base_url" --data "$account"
}

write_data() {
  log "Writing known data"
  if [ "$app" = true ]; then
    local status
    status=$(auth /sign-up/email)
    [ "$status" = 200 ] || fail "Sign-up returned $status: $(cat "$tmp/auth.json")"
    echo "signed up compose-test@example.com"
  fi
  # What pg_upgrade has to carry over besides Halyard's tables: an enum, jsonb, arrays,
  # TOASTed values and indexes.
  psql_q <<'SQL'
create type compose_test_mood as enum ('calm', 'busy');
create table compose_test_canary (
  id int primary key,
  label text not null unique,
  mood compose_test_mood not null,
  doc jsonb not null,
  tags text[] not null,
  big text
);
insert into compose_test_canary
select g, 'row-' || g, (array['calm', 'busy'])[g % 2 + 1]::compose_test_mood,
       jsonb_build_object('g', g, 'nested', jsonb_build_array(g, g * 2)), array['t' || g, 'canary'],
       case when g % 100 = 0 then repeat(md5(g::text), 4000) end
from generate_series(1, 2000) g;
SQL
}

fingerprint() { # what must survive, as one string: canary rows, an index lookup, accounts, migrations
  local halyard="''"
  if [ "$app" = true ]; then
    halyard="(select string_agg(email || ':' || role, ',' order by id) from \"user\")
      || ' | ' || (select count(*) || ':' || md5(string_agg(hash, ',' order by id)) from drizzle.__drizzle_migrations)"
  fi
  psql_q <<SQL
set enable_seqscan = off;
select (select count(*) || ':' || md5(string_agg(c::text, '|' order by id)) from compose_test_canary c)
  || ' | ' || (select id || ':' || mood from compose_test_canary where label = 'row-1234')
  || ' | ' || $halyard;
SQL
}

check_sign_in() {
  [ "$app" = true ] || return 0
  local status
  status=$(auth /sign-in/email)
  [ "$status" = 200 ] || fail "Sign-in returned $status: $(cat "$tmp/auth.json")"
  grep -q compose-test@example.com "$tmp/auth.json" || fail "Sign-in response without the account"
  echo "signed in as compose-test@example.com"
}

check_unchanged() {
  local after
  after=$(fingerprint)
  [ "$after" = "$1" ] || fail "Data changed: '$1' became '$after'"
  echo "data unchanged: $after"
}

echo "Testing $compose_file ($target_image)"

case "$command" in
  fresh)
    log "Starting on an empty volume"
    dc up -d
    wait_postgres
    wait_app
    check_postgres "$target"
    check_migrations
    write_data
    before=$(fingerprint)

    log "Recreating the containers, keeping the volume"
    dc rm --stop --force --volumes # --volumes: anonymous ones only, halyard-pgdata stays
    dc up -d
    wait_postgres
    wait_app
    check_postgres "$target"
    check_unchanged "$before"
    check_sign_in
    ;;

  upgrade)
    if [ -n "$seed_image" ]; then
      printf 'services:\n  postgres:\n    image: %s\n' "$seed_image" >"$tmp/seed.yaml"
      seed() { compose "$compose_file" -f "$tmp/seed.yaml" "$@"; }
    else
      seed() { compose "$seed_compose" "$@"; }
    fi
    from_image=$(seed config --images postgres)
    from=$(major "$from_image")
    if [ -n "$seed_compose" ] && [ "$from" -eq "$target" ]; then
      echo "The old Compose file already runs Postgres $target ($from_image), nothing to upgrade."
      exit 0
    fi
    [ "$from" -le "$target" ] || fail "Postgres $from -> $target is a downgrade, existing data would not start"

    log "Creating the volume with $from_image"
    seed up -d
    wait_postgres
    wait_app
    check_postgres "$from"
    check_migrations
    write_data
    before=$(fingerprint)

    log "Starting $target_image on that volume"
    started=$(date +%s)
    dc up -d
    wait_postgres
    echo "Postgres healthy after $(($(date +%s) - started))s"
    wait_app
    if [ "$from" -ne "$target" ]; then
      dc logs --no-color postgres | grep -E 'Performing PG upgrade|Upgrade to PostgreSQL .* complete' ||
        fail "No upgrade in the Postgres log"
    fi
    check_postgres "$target"
    check_migrations
    check_unchanged "$before"
    check_sign_in
    ;;
esac

log "OK: $command ${seed_image:-$seed_compose}"
