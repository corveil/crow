#!/usr/bin/env bash
# local_stack.sh (CROW-1747): a throwaway local Corveil built from a release
# tag, for /crow-release-test cases routed `test-org` or `staging`. It signs
# in with DEV_AUTH (no WorkOS) and makes the extra identities those cases
# need by renaming the dev user in the local database. A pass on it proves
# the tag, not the deploy: label every note "Local vX (…; not prod)".
#
#   up        --dir RUN --tag vX [--clone PATH] [--port 18001] [--no-ui]
#             [--rebuild]
#                 build the tag from `git archive` (UI static export, docs
#                 bundle, a static linux `go build -tags embed_ui`), run its
#                 own pgvector, `serve` and `workers` containers on a private
#                 Docker network, wait for /health/ready and the workers'
#                 /health, sign in the owner, and print the URL and identities
#   identity  --dir RUN owner|member|org|empty
#                 sign in one identity: owner (founds the local org), member
#                 (joins the owner's org as a member), org (owner of a second
#                 org), empty (owner of an org nothing else touches)
#   identities --dir RUN
#                 re-check every saved identity against /auth/me
#   use       --dir RUN IDENTITY
#                 make URL/auth/dev-login sign a browser in as that identity
#                 (it signs in as whoever holds the dev user: by default the
#                 identity made last)
#   curl      --dir RUN IDENTITY PATH [-- CURL ARGS...]
#                 one request to the local stack as that identity; the
#                 session cookie goes to curl on stdin, never argv
#   flag      --dir RUN IDENTITY FLAG on|off
#                 set an org_feature_flags row for that identity's org
#   sql       --dir RUN
#                 run the SQL on stdin in the local database (psql)
#   workers   --dir RUN stop|start
#                 stop the workers daemon before claiming a run yourself, or
#                 it races the claim; start it again after
#   status    --dir RUN
#   down      --dir RUN [--purge]
#                 remove the serve, workers and database containers and the
#                 network (the database has no volume, so the identities go
#                 with it); --purge also removes the build, the secrets and
#                 stack.json
#
# Everything lives under RUN/local/. Secrets (the database password,
# SECRET_KEY, UI_SESSION_SECRET, MCP_RUNNER_INTERNAL_SECRET) are generated at
# random into RUN/local/secrets.env (mode 600) and never printed. Sign-up cases
# need WorkOS: the OPERATOR writes the WorkOS **staging** environment's
# CORVEIL_WORKOS_API_KEY and CORVEIL_WORKOS_CLIENT_ID to RUN/local/workos.env
# (mode 600) before `up`; this script reads that file, refuses a live key, and
# never prints it. Nothing here listens beyond this machine: Corveil binds
# ":PORT" on every interface, so serve and workers run in containers on a
# private network, and the only published port is the API's, on
# 127.0.0.1:PORT (the database and the workers' /health publish nothing).
# The containers get only RUN/local/run.env as their environment, and a
# remote DOCKER_HOST or Docker context is refused.
#
# Prints one JSON object per command; exits 0 on success, 1 on a failed step,
# 2 on a usage error. Needs bash, git, jq, curl, docker, go, and Node 22+ with
# npm (not with --no-ui). docker, go and npm need the sandbox off.

set -uo pipefail

RUN_DIR=""; TAG=""; CLONE=""; PORT="18001"; NO_UI=0; REBUILD=0; PURGE=0
# The runtime image: the binary is static, so it needs only busybox (wget for
# the workers' health check). Corveil's own runtime base.
RUNTIME_IMAGE="alpine:3.24"
LABEL="crow.release-test=local-stack"
POS=(); EXTRA=()

die() { # die <step> <message> [exit code]
  jq -cn --arg step "$1" --arg msg "$2" '{status:"error", step:$step, message:$msg}'
  exit "${3:-1}"
}
usage() { sed -n '2,57p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 2; }

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --dir)     RUN_DIR="${2:-}"; shift 2 ;;
      --tag)     TAG="${2:-}"; shift 2 ;;
      --clone)   CLONE="${2:-}"; shift 2 ;;
      --port)    PORT="${2:-}"; shift 2 ;;
      --no-ui)   NO_UI=1; shift ;;
      --rebuild) REBUILD=1; shift ;;
      --purge)   PURGE=1; shift ;;
      --help|-h) usage ;;
      --)        shift; EXTRA=("$@"); break ;;
      -*)        die "parse_args" "unknown flag: $1" 2 ;;
      *)         POS+=("$1"); shift ;;
    esac
  done
  [[ -n "$RUN_DIR" ]] || die "parse_args" "--dir is required: the run folder, {devRoot}/.claude/release-test/{slug}" 2
  [[ "$PORT" =~ ^[0-9]{4,5}$ ]] || die "parse_args" "--port must be a port number" 2
  command -v jq >/dev/null 2>&1 || { echo '{"status":"error","step":"preflight","message":"jq is required"}'; exit 2; }
  mkdir -p "$RUN_DIR/local" || die "parse_args" "cannot create $RUN_DIR/local" 2
  L="$(cd "$RUN_DIR/local" && pwd)"
  STACK="$L/stack.json"; IDS="$L/identities.json"; JARS="$L/jars"
  SECRETS="$L/secrets.env"; WORKOS="$L/workos.env"
  # This run folder's own id: a hash of its absolute path. It is in every
  # Docker object's name and label, so two run folders with the same slug
  # (two workspaces testing one tag) never share, or remove, each other's
  # stack.
  RUNID=$(printf '%s' "$L" | { shasum -a 256 2>/dev/null || sha256sum; } | cut -c1-10)
  [[ "$RUNID" =~ ^[0-9a-f]{10}$ ]] || die "parse_args" "cannot hash the run folder path (shasum or sha256sum is required)" 2
}

# --- local-only guards ------------------------------------------------------

require_local_docker() {
  command -v docker >/dev/null 2>&1 || die "preflight" "docker is required"
  if [[ -n "${DOCKER_HOST:-}" && "${DOCKER_HOST}" != unix://* ]]; then
    die "preflight" "DOCKER_HOST points at a remote daemon; the local stack runs only on the local Docker"
  fi
  local ep
  ep=$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null) || die "preflight" "docker is not reachable (run with the sandbox off, and start Docker)"
  [[ "$ep" == unix://* ]] || die "preflight" "the current Docker context is not local ($ep); switch to a local context"
}

stack_get() { jq -r --arg k "$1" '.[$k] // empty' "$STACK" 2>/dev/null; }

load_stack() {
  [[ -f "$STACK" ]] || die "stack" "no local stack in $L: run up first"
  URL=$(stack_get url); CONTAINER=$(stack_get container)
  [[ "$URL" =~ ^http://localhost:[0-9]{4,5}$ ]] || die "stack" "stack.json url is not http://localhost:PORT; refusing"
  [[ "$CONTAINER" == crow-rt-pg-* ]] || die "stack" "stack.json container is not crow-rt-pg-*; refusing"
  [[ "$CONTAINER" == *-"$RUNID" ]] || die "stack" "stack.json names another run folder's containers ($CONTAINER); refusing"
  PORT="${URL##*:}"
  names
}

# The stack's other Docker objects, named after the database container.
names() {
  local slug="${CONTAINER#crow-rt-pg-}"
  SERVE_C="crow-rt-serve-$slug"; WORKERS_C="crow-rt-workers-$slug"; NET="crow-rt-net-$slug"
}

# ours <kind> <name>: the object exists and carries this script's label and
# this run folder's id.
ours() {
  local fmt='{{index .Config.Labels "crow.release-test"}}/{{index .Config.Labels "crow.release-test.run"}}'
  [[ "$1" == "network" ]] && fmt='{{index .Labels "crow.release-test"}}/{{index .Labels "crow.release-test.run"}}'
  [[ "$(docker "$1" inspect -f "$fmt" "$2" 2>/dev/null)" == "local-stack/$RUNID" ]]
}
exists() { docker "$1" inspect "$2" >/dev/null 2>&1; }
ctr_alive() { ours container "$1" && [[ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" == "true" ]]; }
# rm_ours <kind> <name>: remove it if it is ours; refuse if someone else's.
rm_ours() {
  exists "$1" "$2" || return 0
  ours "$1" "$2" || die "down" "$2 has no crow.release-test label; not removing a $1 this script didn't create"
  if [[ "$1" == "network" ]]; then docker network rm "$2" >/dev/null; else docker rm -f "$2" >/dev/null; fi \
    || die "down" "could not remove $2"
}

port_free() { ! (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; }

# --- secrets ----------------------------------------------------------------

rand() { LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom | head -c "${1:-40}"; }

ensure_secrets() {
  if [[ ! -s "$SECRETS" ]]; then
    ( umask 077
      { echo "PG_PASSWORD=$(rand 32)"
        echo "SECRET_KEY=$(rand 48)"
        echo "UI_SESSION_SECRET=$(rand 48)"
        echo "MCP_RUNNER_INTERNAL_SECRET=$(rand 48)"; } > "$SECRETS" ) || die "secrets" "cannot write $SECRETS"
  fi
  chmod 600 "$SECRETS"
}
secret() { grep -E "^$1=" "$SECRETS" | head -1 | cut -d= -f2-; }

# The operator's WorkOS staging credentials, if any. Shape only: never echoed.
check_workos() {
  WORKOS_STATE="absent"
  [[ -f "$WORKOS" ]] || return 0
  local mode bad
  mode=$(stat -c '%a' "$WORKOS" 2>/dev/null || stat -f '%Lp' "$WORKOS" 2>/dev/null)
  [[ "$mode" == "600" || "$mode" == "400" ]] || die "workos" "$WORKOS must be mode 600 (chmod 600 it); it holds the WorkOS staging key"
  bad=$(grep -cvE '^(#.*|\s*|CORVEIL_WORKOS_API_KEY=.+|CORVEIL_WORKOS_CLIENT_ID=.+)$' "$WORKOS")
  [[ "$bad" == "0" ]] || die "workos" "$WORKOS may hold only CORVEIL_WORKOS_API_KEY= and CORVEIL_WORKOS_CLIENT_ID= lines"
  # Refuse a live key however it is written (quoted, escaped, padded), then
  # allow only a plain staging key: the value, with one pair of surrounding
  # quotes stripped, must be sk_test_ and safe characters. run.env gets the
  # stripped values, so what the server sees is exactly what was checked.
  grep -qi 'sk_live' "$WORKOS" && die "workos" "$WORKOS holds a live WorkOS key; local passes use the WorkOS staging environment only (sk_test_)"
  WORKOS_KEY=$(workos_value CORVEIL_WORKOS_API_KEY); WORKOS_CLIENT=$(workos_value CORVEIL_WORKOS_CLIENT_ID)
  if [[ -z "$WORKOS_KEY" || -z "$WORKOS_CLIENT" ]]; then
    die "workos" "$WORKOS needs both CORVEIL_WORKOS_API_KEY and CORVEIL_WORKOS_CLIENT_ID, once each"
  fi
  [[ "$WORKOS_KEY" =~ ^sk_test_[A-Za-z0-9_-]+$ ]] \
    || die "workos" "CORVEIL_WORKOS_API_KEY in $WORKOS must be a WorkOS staging key: sk_test_ followed by letters, digits, _ or -"
  [[ "$WORKOS_CLIENT" =~ ^client_[A-Za-z0-9_-]+$ ]] \
    || die "workos" "CORVEIL_WORKOS_CLIENT_ID in $WORKOS must be client_ followed by letters, digits, _ or -"
  WORKOS_STATE="staging"
}

# workos_value <name>: the one value of <name> in the WorkOS file, with one
# pair of surrounding quotes stripped; empty when it is missing or repeated.
workos_value() {
  local lines v
  lines=$(grep -E "^$1=" "$WORKOS")
  [[ -n "$lines" && "$(printf '%s\n' "$lines" | wc -l | tr -d ' ')" == "1" ]] || return 0
  v="${lines#*=}"
  if [[ "$v" =~ ^\"(.*)\"$ || "$v" =~ ^\'(.*)\'$ ]]; then v="${BASH_REMATCH[1]}"; fi
  printf '%s' "$v"
}

# The containers' whole environment: written to a 600 file and passed with
# --env-file, so nothing from the operator's shell (prod URLs, keys) leaks in.
write_runtime_env() {
  ( umask 077
    { echo "ENVIRONMENT=development"
      echo "DEV_AUTH=true"
      echo "PORT=$PORT"
      echo "UI_BASE_URL=http://localhost:$PORT"
      echo "DATABASE_URL=postgresql://citadel:$(secret PG_PASSWORD)@$CONTAINER:5432/citadel?sslmode=disable"
      echo "SECRET_KEY=$(secret SECRET_KEY)"
      echo "UI_SESSION_SECRET=$(secret UI_SESSION_SECRET)"
      echo "CORVEIL_EMAIL_PROVIDER=log"
      echo "MCP_RUNNER_ALLOWED_HOSTS=localhost"
      echo "MCP_RUNNER_INTERNAL_SECRET=$(secret MCP_RUNNER_INTERNAL_SECRET)"
      echo "CORVEIL_REQUEST_BODY_LOCAL_DIR=/tmp/corveil-request-bodies"
      echo "LOG_LEVEL=INFO"
      if [[ "$WORKOS_STATE" == "staging" ]]; then
        echo "CORVEIL_WORKOS_API_KEY=$WORKOS_KEY"
        echo "CORVEIL_WORKOS_CLIENT_ID=$WORKOS_CLIENT"
      fi
    } > "$L/run.env" ) || die "env" "cannot write $L/run.env"
  chmod 600 "$L/run.env"
}

ensure_net() {
  if exists network "$NET"; then
    ours network "$NET" || die "network" "a Docker network named $NET exists that this script didn't create"
  else
    docker network create --label "$LABEL" --label "crow.release-test.run=$RUNID" "$NET" >/dev/null || die "network" "could not create $NET"
  fi
}

# ctr_run <container> <corveil subcommand> [docker create args...]: the tag's
# binary in the runtime image, on the stack's network, from /app so `serve`
# finds migrations/ relative to the cwd. Only the caller's args publish. The
# binary, migrations and CA bundle are copied in (docker cp), not bind
# mounted, so it works whatever paths Docker Desktop shares.
ctr_run() {
  local c="$1" sub="$2" ca=() f; shift 2
  rm_ours container "$c"
  # The host's CA bundle, for the outbound TLS the server does (price lists),
  # named by SSL_CERT_FILE.
  for f in /etc/ssl/cert.pem /etc/ssl/certs/ca-certificates.crt; do
    if [[ -f "$f" ]] && cat "$f" > "$L/ca.pem" 2>/dev/null; then ca=(-e SSL_CERT_FILE=/etc/ssl/crow-ca.pem); break; fi
  done
  docker create --quiet --name "$c" --label "$LABEL" --label "crow.release-test.run=$RUNID" --network "$NET" --env-file "$L/run.env" -w /app \
    "${ca[@]+"${ca[@]}"}" "$@" "$RUNTIME_IMAGE" /usr/local/bin/corveil "$sub" >/dev/null \
    || die "$sub" "could not create the $sub container (docker create)"
  docker cp -q "$L/bin/corveil" "$c:/usr/local/bin/corveil" || die "$sub" "could not copy the binary into $c"
  docker cp -q "$L/src/migrations" "$c:/app/migrations" || die "$sub" "could not copy migrations into $c"
  if [[ ${#ca[@]} -gt 0 ]]; then
    docker cp -q "$L/ca.pem" "$c:/etc/ssl/crow-ca.pem" || die "$sub" "could not copy the CA bundle into $c"
  fi
  docker start "$c" >/dev/null || die "$sub" "could not start $c (docker logs $c)"
}

# The workers' /health listens inside their container only (Corveil's default
# :8081, published nowhere). Wait for it, so `up` never reports ok over dead
# workers.
workers_health() { docker exec "$WORKERS_C" wget -qO- "http://127.0.0.1:8081/health" 2>/dev/null; }
wait_workers() {
  local body
  for _ in $(seq 1 60); do
    ctr_alive "$WORKERS_C" || die "workers" "corveil workers exited (docker logs $WORKERS_C)"
    body=$(workers_health) && jq -e '.status' >/dev/null 2>&1 <<<"$body" && return 0
    sleep 1
  done
  die "workers" "the workers' /health did not answer in 60 s (docker logs $WORKERS_C)"
}

# --- database ---------------------------------------------------------------

psql_local() { docker exec -i "$CONTAINER" psql -U citadel -d citadel -v ON_ERROR_STOP=1 -qAt -F $'\t'; }
is_uuid() { [[ "$1" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]; }

# --- sessions ---------------------------------------------------------------

# Builds a curl config with the identity's Cookie header from its jar. The
# jar is read by hand: curl writes "#HttpOnly_" lines that Python's cookiejar
# drops, and a bare `localhost` host that it won't match.
cookie_config() {
  local jar="$JARS/$1.txt" line
  [[ -f "$jar" ]] || return 1
  line=$(awk -F'\t' '{sub(/^#HttpOnly_/, "", $1)} NF >= 7 && $6 == "corveil_session" {print $6 "=" $7}' "$jar" | tail -1)
  [[ -n "$line" ]] || return 1
  printf 'header = "Cookie: %s"\n' "$line"
}

me() { # me <identity> → /auth/me JSON, or nothing
  local cfg
  cfg=$(cookie_config "$1") || return 1
  printf '%s\n' "$cfg" | curl -sS -K - --max-time 10 "$URL/auth/me" 2>/dev/null
}

org_of() { # org_of <user id> → the user's org id and role
  is_uuid "$1" || return 1
  printf "SELECT organization_id, role FROM memberships WHERE user_id = '%s' ORDER BY created_at LIMIT 1;\n" "$1" | psql_local
}

ids_json() { [[ -s "$IDS" ]] && cat "$IDS" || echo '{}'; }

identity_line() { # identity_line <name> → {identity, email, user_id, org_id, role, ok}
  local out uid email org role
  out=$(me "$1") || out=""
  uid=$(jq -r '.user.id // empty' <<<"$out" 2>/dev/null)
  email=$(jq -r '.user.email // empty' <<<"$out" 2>/dev/null)
  if [[ -n "$uid" ]] && is_uuid "$uid"; then
    IFS=$'\t' read -r org role < <(org_of "$uid")
  fi
  jq -cn --arg n "$1" --arg uid "$uid" --arg email "$email" --arg org "${org:-}" --arg role "${role:-}" \
    '{identity: $n, ok: ($uid != ""), email: $email, user_id: $uid, org_id: $org, role: $role}'
}

cmd_identity() {
  local name="${POS[0]:-}"
  [[ "$name" =~ ^(owner|member|org|empty)$ ]] || die "parse_args" "identity takes owner, member, org or empty" 2
  load_stack
  mkdir -p "$JARS" && chmod 700 "$JARS"
  local line
  if [[ -f "$JARS/$name.txt" ]]; then
    line=$(identity_line "$name")
    if [[ "$(jq -r .ok <<<"$line")" == "true" ]]; then
      jq -c '{status: "ok", reused: true} + .' <<<"$line"; return 0
    fi
  fi
  local owner_org
  owner_org=$(ids_json | jq -r '.owner.org_id // empty')
  if [[ "$name" == "owner" && "$(ids_json | jq 'length')" != "0" ]]; then
    die "identity" "other identities exist but the owner's session is gone; run down --purge, then up again"
  fi
  if [[ "$name" != "owner" && -z "$owner_org" ]]; then
    die "identity" "sign in the owner first (identity owner)"
  fi

  # Park whoever holds the dev user, under the label it was signed in as, so
  # the next dev-login creates a fresh user. Sessions are keyed by user id, so
  # the parked user's session keeps working.
  local holder label
  holder=$(printf "SELECT id FROM users WHERE workos_user_id = 'dev_user_local';\n" | psql_local) || die "identity" "the local database is not reachable"
  if [[ -n "$holder" ]]; then
    is_uuid "$holder" || die "identity" "unexpected user id in the local database"
    label=$(ids_json | jq -r --arg u "$holder" 'to_entries[] | select(.value.user_id == $u) | .key' | head -1)
    [[ -n "$label" ]] || label="parked-${holder:0:8}"
    printf "UPDATE users SET workos_user_id = 'parked_' || id, email = '%s@corveil.local' WHERE id = '%s';\n" "$label" "$holder" \
      | psql_local >/dev/null || die "identity" "could not park the dev user"
  fi
  # Point the dev org id at the org this identity should land in: the owner's
  # org for a member, none (so a new org is founded) for org and empty.
  if [[ "$name" != "owner" ]]; then
    { printf "UPDATE organizations SET workos_organization_id = 'parked_' || id WHERE workos_organization_id = 'dev_org_local';\n"
      if [[ "$name" == "member" ]]; then
        is_uuid "$owner_org" || die "identity" "identities.json has a bad owner org id"
        printf "UPDATE organizations SET workos_organization_id = 'dev_org_local' WHERE id = '%s';\n" "$owner_org"
      fi; } | psql_local >/dev/null || die "identity" "could not point the dev org id"
  fi

  ( umask 077; curl -sS --max-time 30 -o /dev/null -c "$JARS/$name.txt" "$URL/auth/dev-login" ) \
    || die "identity" "dev-login failed: is the stack up (status)?"
  line=$(identity_line "$name")
  [[ "$(jq -r .ok <<<"$line")" == "true" ]] || die "identity" "/auth/me did not accept the new session for $name"

  local role org
  role=$(jq -r .role <<<"$line"); org=$(jq -r .org_id <<<"$line")
  case "$name" in
    owner)  [[ "$role" == "owner" ]] || die "identity" "the owner signed in as $role" ;;
    member) [[ "$role" == "member" && "$org" == "$owner_org" ]] || die "identity" "the member landed as $role in $org, not member of the owner's org" ;;
    *)      [[ "$role" == "owner" && "$org" != "$owner_org" ]] || die "identity" "$name landed as $role in $org, not owner of a new org" ;;
  esac
  ids_json | jq --arg n "$name" --argjson l "$line" '.[$n] = ($l | {email, user_id, org_id, role})' > "$IDS.tmp" && mv -f "$IDS.tmp" "$IDS"
  jq -c '{status: "ok", reused: false} + .' <<<"$line"
}

cmd_identities() {
  load_stack
  local n out="[]"
  for n in owner member org empty; do
    [[ -f "$JARS/$n.txt" ]] || continue
    out=$(jq -c --argjson l "$(identity_line "$n")" '. + [$l]' <<<"$out")
  done
  jq -cn --argjson ids "$out" --arg url "$URL" '{status: "ok", url: $url, identities: $ids}'
}

# Hands the dev user (and the dev org id) to a saved identity, so a browser
# that opens URL/auth/dev-login lands as it. The dev org id must point at the
# identity's own org, or the sign-in would add it to another org.
cmd_use() {
  local name="${POS[0]:-}" uid org holder label
  [[ "$name" =~ ^(owner|member|org|empty)$ ]] || die "parse_args" "use takes owner, member, org or empty" 2
  load_stack
  uid=$(ids_json | jq -r --arg n "$name" '.[$n].user_id // empty')
  org=$(ids_json | jq -r --arg n "$name" '.[$n].org_id // empty')
  if ! is_uuid "$uid" || ! is_uuid "$org"; then die "use" "no identity $name: run identity $name"; fi
  holder=$(printf "SELECT id FROM users WHERE workos_user_id = 'dev_user_local';\n" | psql_local) || die "use" "the local database is not reachable"
  if [[ -n "$holder" && "$holder" != "$uid" ]]; then
    is_uuid "$holder" || die "use" "unexpected user id in the local database"
    label=$(ids_json | jq -r --arg u "$holder" 'to_entries[] | select(.value.user_id == $u) | .key' | head -1)
    [[ -n "$label" ]] || label="parked-${holder:0:8}"
    printf "UPDATE users SET workos_user_id = 'parked_' || id, email = '%s@corveil.local' WHERE id = '%s';\n" "$label" "$holder" \
      | psql_local >/dev/null || die "use" "could not park the dev user"
  fi
  { printf "UPDATE organizations SET workos_organization_id = 'parked_' || id WHERE workos_organization_id = 'dev_org_local' AND id <> '%s';\n" "$org"
    printf "UPDATE organizations SET workos_organization_id = 'dev_org_local' WHERE id = '%s';\n" "$org"
    printf "UPDATE users SET workos_user_id = 'dev_user_local' WHERE id = '%s';\n" "$uid"; } \
    | psql_local >/dev/null || die "use" "could not hand the dev user to $name"
  jq -cn --arg n "$name" --arg url "$URL/auth/dev-login" \
    '{status: "ok", identity: $n, open: $url, note: "a browser that opens this URL now signs in as \($n); check /auth/me"}'
}

cmd_curl() {
  local name="${POS[0]:-}" path="${POS[1]:-}" cfg
  [[ -n "$name" && "$path" == /* ]] || die "parse_args" "curl takes IDENTITY /path [-- curl args]" 2
  load_stack
  cfg=$(cookie_config "$name") || die "curl" "no session for $name: run identity $name"
  printf '%s\n' "$cfg" | curl -sS -K - --max-time 120 "${EXTRA[@]+"${EXTRA[@]}"}" "$URL$path"
}

cmd_flag() {
  local name="${POS[0]:-}" flag="${POS[1]:-}" val="${POS[2]:-}" org
  [[ "$flag" =~ ^[a-z0-9_]{1,64}$ && "$val" =~ ^(on|off)$ ]] || die "parse_args" "flag takes IDENTITY FLAG on|off" 2
  load_stack
  org=$(ids_json | jq -r --arg n "$name" '.[$n].org_id // empty')
  is_uuid "$org" || die "flag" "no org for identity $name: run identity $name"
  [[ "$val" == "on" ]] && val=true || val=false
  printf "INSERT INTO org_feature_flags (organization_id, flag, value) VALUES ('%s', '%s', %s)
          ON CONFLICT (organization_id, flag) DO UPDATE SET value = EXCLUDED.value, set_at = NOW();\n" "$org" "$flag" "$val" \
    | psql_local >/dev/null || die "flag" "could not set $flag"
  jq -cn --arg n "$name" --arg org "$org" --arg f "$flag" --argjson v "$val" '{status: "ok", identity: $n, org_id: $org, flag: $f, value: $v}'
}

cmd_sql() { load_stack; psql_local; }

cmd_workers() {
  load_stack
  case "${POS[0]:-}" in
    stop)  if ctr_alive "$WORKERS_C"; then docker stop -t 10 "$WORKERS_C" >/dev/null || die "workers" "could not stop $WORKERS_C"; fi ;;
    start) if ! ctr_alive "$WORKERS_C"; then
             if exists container "$WORKERS_C"; then
               ours container "$WORKERS_C" || die "workers" "$WORKERS_C isn't this script's"
               docker start "$WORKERS_C" >/dev/null || die "workers" "could not start $WORKERS_C"
             else ctr_run "$WORKERS_C" workers; fi
             wait_workers
           fi ;;
    *) die "parse_args" "workers takes stop or start" 2 ;;
  esac
  local up=false; ctr_alive "$WORKERS_C" && up=true
  jq -cn --argjson up "$up" '{status: "ok", workers: $up}'
}

cmd_status() {
  load_stack
  local serve=false workers=false db=false ready wh published
  ctr_alive "$SERVE_C" && serve=true
  ctr_alive "$WORKERS_C" && workers=true
  ctr_alive "$CONTAINER" && db=true
  ready=$(curl -sS --max-time 5 "$URL/health/ready" 2>/dev/null); jq -e . >/dev/null 2>&1 <<<"$ready" || ready='null'
  wh=$( [[ "$workers" == true ]] && workers_health ); jq -e . >/dev/null 2>&1 <<<"$wh" || wh='null'
  # Every port this stack publishes, so a check can see it is loopback only.
  published=$(for c in "$SERVE_C" "$WORKERS_C" "$CONTAINER"; do
      exists container "$c" && docker port "$c" 2>/dev/null; done | jq -Rsc 'split("\n") | map(select(length > 0))')
  jq -c --argjson s "$serve" --argjson w "$workers" --argjson d "$db" --argjson r "$ready" --argjson wh "$wh" --argjson p "$published" \
    --arg sc "$SERVE_C" --arg wc "$WORKERS_C" --arg net "$NET" \
    '{status: "ok", url, tag, commit, ui, workos, container, names: {serve: $sc, workers: $wc, database: .container, network: $net}, serve: $s, workers: $w, database: $d, ready: $r,
      workers_health: (if $wh == null then null else $wh.status end), published: $p}' "$STACK"
}

cmd_down() {
  [[ -f "$STACK" ]] || { jq -cn '{status: "ok", note: "no local stack"}'; return 0; }
  load_stack
  local left="[]"
  if command -v docker >/dev/null 2>&1; then
    rm_ours container "$WORKERS_C"; rm_ours container "$SERVE_C"; rm_ours container "$CONTAINER"; rm_ours network "$NET"
    left=$(for x in "container $WORKERS_C" "container $SERVE_C" "container $CONTAINER" "network $NET"; do
        # shellcheck disable=SC2086  # "kind name" splits on purpose
        exists $x && echo "${x#* }"; done | jq -Rsc 'split("\n") | map(select(length > 0))')
  fi
  rm -rf "$JARS" "$IDS"
  if [[ $PURGE -eq 1 ]]; then
    rm -rf "${L:?}/src" "${L:?}/bin" "$L/run.env" "$L/ca.pem" "$SECRETS" "$STACK"
  fi
  jq -cn --argjson left "$left" --argjson purged "$([[ $PURGE -eq 1 ]] && echo true || echo false)" \
    '{status: "ok", removed: ["workers", "serve", "database", "network"], left: $left, purged: $purged}'
}

# --- up ---------------------------------------------------------------------

build() {
  local commit="$1" have
  have=$(stack_get commit)
  if [[ $REBUILD -eq 0 && "$have" == "$commit" && -x "$L/bin/corveil" && "$(stack_get binary)" == "linux/$ARCH" ]] \
     && [[ "$(stack_get ui)" == "$([[ $NO_UI -eq 1 ]] && echo false || echo true)" ]]; then
    return 0
  fi
  command -v go >/dev/null 2>&1 || die "build" "go is required"
  rm -rf "${L:?}/src" "${L:?}/bin"; mkdir -p "$L/src" "$L/bin"
  git -C "$CLONE" archive --format=tar "$commit" | tar -x -C "$L/src" || die "build" "git archive of $TAG failed"
  if [[ $NO_UI -eq 0 ]]; then
    command -v npm >/dev/null 2>&1 || die "build" "npm is required (or pass --no-ui)"
    local nv; nv=$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)
    (( nv >= 22 )) || die "build" "the UI build needs Node 22 or newer (found ${nv}); put a recent ~/.nvm/versions/node/*/bin first on PATH, or pass --no-ui"
    ( cd "$L/src/ui" && npm ci --no-audit --no-fund ) >> "$L/build.log" 2>&1 \
      || die "build" "npm ci failed (see $L/build.log; fonts.googleapis.com and fonts.gstatic.com must be reachable)"
    ( cd "$L/src/ui" && EMIT_PRIVATE_SOURCEMAPS=true STATIC_EXPORT=true NODE_OPTIONS=--max-old-space-size=2048 npm run build ) >> "$L/build.log" 2>&1 \
      || die "build" "next build failed (see $L/build.log)"
    # Inside the sandbox `next build` exits 0 with no output and no out/.
    [[ -d "$L/src/ui/out" ]] || die "build" "next build wrote no ui/out/: run up with the sandbox off"
    ( cd "$L/src" && node ui/scripts/extract-private-sourcemaps.mjs ui/out go/internal/ui/sourcemaps ) >> "$L/build.log" 2>&1 \
      || die "build" "extracting source maps failed (see $L/build.log)"
    rm -rf "$L/src/go/internal/ui/dist" && cp -R "$L/src/ui/out" "$L/src/go/internal/ui/dist"
  fi
  ( cd "$L/src/go" && go run ./cmd/docsbundle ) >> "$L/build.log" 2>&1 || die "build" "docsbundle failed (see $L/build.log)"
  local tags=(); [[ $NO_UI -eq 0 ]] && tags=(-tags embed_ui)
  # Static linux, for the runtime container (the Dockerfile's flags).
  ( cd "$L/src/go" && CGO_ENABLED=0 GOOS=linux GOARCH="$ARCH" go build "${tags[@]+"${tags[@]}"}" \
      -ldflags "-X github.com/radiusmethod/corveil/internal/version.Version=$TAG -X github.com/radiusmethod/corveil/internal/version.Commit=$commit" \
      -o "$L/bin/corveil" ./cmd/corveil ) >> "$L/build.log" 2>&1 || die "build" "go build failed (see $L/build.log)"
}

start_db() {
  if exists container "$CONTAINER"; then
    ours container "$CONTAINER" || die "database" "a container named $CONTAINER exists that this script didn't start"
    docker start "$CONTAINER" >/dev/null || die "database" "could not start $CONTAINER"
  else
    # No -p: only the stack's own containers reach the database.
    docker run -d --name "$CONTAINER" --label "$LABEL" --label "crow.release-test.run=$RUNID" --network "$NET" \
      -e POSTGRES_USER=citadel -e POSTGRES_DB=citadel -e POSTGRES_PASSWORD="$(secret PG_PASSWORD)" \
      pgvector/pgvector:pg16 >/dev/null || die "database" "docker run failed"
  fi
  for _ in $(seq 1 60); do
    docker exec "$CONTAINER" pg_isready -U citadel -d citadel >/dev/null 2>&1 && return 0
    sleep 1
  done
  die "database" "$CONTAINER did not become ready in 60 s"
}

cmd_up() {
  [[ -n "$TAG" ]] || die "parse_args" "up needs --tag" 2
  [[ "$TAG" =~ ^[A-Za-z0-9._-]+$ ]] || die "parse_args" "--tag looks wrong: $TAG" 2
  [[ -n "$CLONE" ]] || die "parse_args" "up needs --clone: the local corveil/corveil clone (only read, through git archive)" 2
  local c; for c in git curl; do command -v "$c" >/dev/null 2>&1 || die "preflight" "$c is required"; done
  require_local_docker
  local commit
  commit=$(git -C "$CLONE" rev-parse --verify --quiet "$TAG^{commit}") || die "preflight" "the clone has no tag $TAG (git -C $CLONE fetch --tags)"
  URL="http://localhost:$PORT"
  CONTAINER="crow-rt-pg-$(basename "$(dirname "$L")" | tr -c 'A-Za-z0-9_.\n-' '-')-$RUNID"
  # The testcontainers database the corveil test suite uses is never ours.
  [[ "$CONTAINER" != corveil-test-pg* ]] || die "preflight" "refusing the container name $CONTAINER"
  names
  ARCH=$(docker version --format '{{.Server.Arch}}' 2>/dev/null)
  [[ "$ARCH" == "arm64" || "$ARCH" == "amd64" ]] || die "preflight" "unsupported Docker server architecture: ${ARCH:-unknown}"
  if [[ -f "$STACK" && -n "$(stack_get url)" && "$(stack_get url)" != "$URL" ]]; then
    die "preflight" "this run's stack is on $(stack_get url); run down first, or pass the same --port"
  fi
  ctr_alive "$SERVE_C" && die "preflight" "the server is already running: status, or down first"
  port_free "$PORT" || die "preflight" "port $PORT is in use; pass --port"
  ensure_secrets
  check_workos
  build "$commit"
  ensure_net
  start_db
  write_runtime_env
  jq -n --arg url "$URL" --arg tag "$TAG" --arg commit "$commit" --arg c "$CONTAINER" --arg wo "$WORKOS_STATE" \
    --arg bin "linux/$ARCH" --argjson port "$PORT" --argjson ui "$([[ $NO_UI -eq 1 ]] && echo false || echo true)" \
    '{url: $url, port: $port, tag: $tag, commit: $commit, binary: $bin, container: $c, ui: $ui, workos: $wo,
      label: "Local \($tag) (DEV_AUTH, local database; not prod)"}' > "$STACK"
  # The one published port: the API, on loopback only.
  ctr_run "$SERVE_C" serve -p "127.0.0.1:$PORT:$PORT"
  # Wait for a 200 from /health/ready (serve migrates before it listens). A
  # JSON answer that stays non-200 is reported, not fatal: the operator reads
  # its schema line.
  local resp code ready=""
  for _ in $(seq 1 180); do
    ctr_alive "$SERVE_C" || die "serve" "corveil serve exited (docker logs $SERVE_C)"
    resp=$(curl -sS --max-time 3 -w '\n%{http_code}' "$URL/health/ready" 2>/dev/null) || resp=""
    code="${resp##*$'\n'}"; resp="${resp%$'\n'*}"
    if jq -e . >/dev/null 2>&1 <<<"$resp"; then
      ready="$resp"
      [[ "$code" == "200" ]] && break
    fi
    sleep 1
  done
  [[ -n "$ready" ]] || die "serve" "/health/ready did not answer in 180 s (docker logs $SERVE_C)"
  ctr_run "$WORKERS_C" workers
  wait_workers
  POS=(owner)
  local owner; owner=$(cmd_identity) || { printf '%s\n' "$owner"; exit 1; }
  jq -c --argjson r "$ready" --argjson o "$owner" \
    '{status: "ok", url, tag, commit, ui, workos, "label": .["label"], ready: $r, identities: [$o | del(.status, .reused)],
      next: "identity member | org | empty; workers stop before claiming a run; down when done"}' "$STACK"
}

sub="${1:-}"
[[ $# -gt 0 ]] && shift
case "$sub" in
  up|identity|identities|use|curl|flag|sql|workers|status|down) parse_args "$@" ;;
  --help|-h|"") usage ;;
  *) die "parse_args" "unknown subcommand: $sub" 2 ;;
esac
case "$sub" in
  up)         cmd_up ;;
  identity)   cmd_identity ;;
  identities) cmd_identities ;;
  use)        cmd_use ;;
  curl)       cmd_curl ;;
  flag)       cmd_flag ;;
  sql)        cmd_sql ;;
  workers)    cmd_workers ;;
  status)     cmd_status ;;
  down)       cmd_down ;;
esac
