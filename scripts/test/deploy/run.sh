#!/bin/bash
# Deploys template versions in a HivePaaS and checks each one comes up healthy:
# its first deployment finishes, then every instance it wants is running - a
# task with a health check only counts as running once the check passes - and is
# still running a while later. What each test makes - a project, the volumes its
# parameters ask for - is removed afterwards, passed or failed.
#
#   scripts/test/deploy/run.sh postgres:19 postgres:18:debian redis \
#     pgbouncer:1.26,databaseApp=postgres
#
# An argument is TEMPLATE[:VERSION[:VARIANT]]; the template's defaults fill in
# what is left out. A ,PARAM=TEMPLATE after it answers an app parameter with an
# app of that template, made first in the same project.
#
# The HivePaaS is the end-to-end environment of the hivepaas repository unless
# told otherwise - start it with `yarn env:up` in web/e2e/, with HP_TEMPLATES_SRC
# pointing at this checkout:
#
#   HP_URL        default http://localhost:10010
#   HP_USER       default admin
#   HP_PASSWORD   default abc123
#   HP_WAIT       seconds to wait for an app to be healthy, its image pulled
#                 included, default 900
#   HP_SETTLE     seconds it has to stay healthy, default 30
#
# Not for a template whose parameters need more than that: a replica needs a
# primary prepared by hand, and a managed template its archive store -
# scripts/test/walg and scripts/test/walg-mariadb test those.
#
# Needs curl and jq.
set -Eeuo pipefail

url=${HP_URL:-http://localhost:10010}
wait_for=${HP_WAIT:-900}
settle=${HP_SETTLE:-30}
api=$url/api
run=tpltest-$$
failures=0
passed=()
failed=()

if [ $# -eq 0 ]; then
  sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'
  exit 2
fi

say() { printf '\n== %s\n' "$*"; }

token=$(curl -fsS -X POST -H 'Content-Type: application/json' \
  -d "$(jq -n --arg u "${HP_USER:-admin}" --arg p "${HP_PASSWORD:-abc123}" '{username: $u, password: $p}')" \
  "$api/auth/login-with-password" | jq -r '.data.session.accessToken // empty')
if [ -z "$token" ]; then
  echo "cannot sign in to $url" >&2
  exit 1
fi

# call METHOD PATH [BODY]: the response body, or a failure that says why.
call() {
  local method=$1 path=$2 body=${3:-} out status
  out=$(mktemp)
  status=$(curl -sS -o "$out" -w '%{http_code}' -X "$method" -H "Authorization: Bearer $token" \
    -H 'Content-Type: application/json' ${body:+--data "$body"} "$api/$path")
  if [ "${status:0:1}" != 2 ]; then
    echo "$method $path: $status $(head -c 400 "$out")" >&2
    rm -f "$out"
    return 1
  fi
  cat "$out"
  rm -f "$out"
}

project_id=
volumes=()
cleanup_test() {
  if [ -n "$project_id" ]; then
    call DELETE "projects/$project_id?removeStorage=true" >/dev/null || true
  fi
  local volume tries
  for volume in "${volumes[@]}"; do
    # A volume is in use until the project's apps are gone.
    for tries in $(seq 30); do
      call DELETE "cluster/volumes/$volume" >/dev/null 2>&1 && break
      sleep 2
    done
  done
  project_id=
  volumes=()
}
trap cleanup_test EXIT
trap 'exit 130' INT TERM

# show_logs APP_PATH DEPLOYMENT_ID: the last lines of the deployment's log and the
# app's, to say why it failed.
show_logs() {
  local app=$1 deployment=$2
  echo "   --- deployment log" >&2
  call GET "$app/deployments/$deployment/logs?tail=30" 2>/dev/null |
    jq -r '.data.logs[]?.data' 2>/dev/null | tail -n 30 | sed 's/^/   | /' >&2 || true
  echo "   --- app log" >&2
  call GET "$app/logs?tail=30&timestamps=false" 2>/dev/null |
    jq -r '.data.logs[]?.data' 2>/dev/null | tail -n 30 | sed 's/^/   | /' >&2 || true
}

# deploy NAME TEMPLATE VERSION VARIANT PARAMS: makes the app in the test's project,
# a volume for each volume parameter PARAMS does not give, and waits until it is
# healthy and stays so. Answers the app's key.
deploy() {
  local name=$1 template=$2 version=$3 variant=$4 params=$5 detail param app_id deployment_id
  detail=$(call GET "app-templates/$template") || return 1
  for param in $(printf '%s' "$detail" | jq -r '.data.parameters[] | select(.type == "volume") | .name'); do
    if printf '%s' "$params" | jq -e --arg k "$param" 'has($k)' >/dev/null; then continue; fi
    local volume
    volume=$(call POST cluster/volumes "$(jq -n --arg n "$run-$name-$param" \
      '{name: $n, driver: "local", nodeId: "current", inheritable: true}')" | jq -r '.data.id') || return 1
    volumes+=("$volume")
    params=$(printf '%s' "$params" | jq --arg k "$param" --arg v "$volume" '. + {($k): $v}')
  done

  local created
  created=$(call POST "projects/$project_id/development/apps/from-template" "$(jq -n \
    --arg n "$name" --arg t "$template" --arg v "$version" --arg var "$variant" --argjson p "$params" \
    '{name: $n, template: $t, version: $v, variant: $var, params: $p}')") || return 1
  app_id=$(printf '%s' "$created" | jq -r '.data.app.id')
  deployment_id=$(printf '%s' "$created" | jq -r '.data.deployment.id')
  local app=projects/$project_id/development/apps/$app_id

  local deadline=$((SECONDS + wait_for)) status=
  while [ $SECONDS -lt $deadline ]; do
    status=$(call GET "$app/deployments/$deployment_id" | jq -r '.data.status') || true
    case $status in
    done | failed | canceled) break ;;
    esac
    sleep 5
  done
  if [ "$status" != done ]; then
    echo "   $name: the deployment is $status" >&2
    show_logs "$app" "$deployment_id"
    return 1
  fi
  echo "   $name: deployed" >&2

  local stats running=0 desired=0
  while [ $SECONDS -lt $deadline ]; do
    stats=$(call GET "$app?getStats=true" | jq -c '.data.stats') || true
    running=$(printf '%s' "$stats" | jq -r '.runningTasks // 0')
    desired=$(printf '%s' "$stats" | jq -r '.desiredTasks // 0')
    if [ "$desired" -gt 0 ] && [ "$running" -eq "$desired" ]; then
      break
    fi
    sleep 5
  done
  if [ "$desired" -eq 0 ] || [ "$running" -ne "$desired" ]; then
    echo "   $name: not healthy within ${wait_for}s: $running of $desired running" >&2
    show_logs "$app" "$deployment_id"
    return 1
  fi
  echo "   $name: healthy, $running of $desired running" >&2

  # A container that passes its first check and then fails is restarted, and
  # stops counting as running while it is.
  sleep "$settle"
  stats=$(call GET "$app?getStats=true" | jq -c '.data.stats') || return 1
  running=$(printf '%s' "$stats" | jq -r '.runningTasks // 0')
  if [ "$running" -ne "$desired" ]; then
    echo "   $name: not still healthy ${settle}s later: $running of $desired running" >&2
    show_logs "$app" "$deployment_id"
    return 1
  fi
  echo "   $name: still healthy ${settle}s later" >&2
  call GET "$app" | jq -r '.data.key'
}

# test_one SPEC: TEMPLATE[:VERSION[:VARIANT]][,PARAM=TEMPLATE...]. A PARAM=TEMPLATE
# is an app parameter, answered with an app of that template, deployed first with
# its defaults.
test_one() {
  local spec=$1 target needs template version variant key params need
  IFS=, read -r target needs <<<"$spec,"
  IFS=: read -r template version variant <<<"$target"
  say "$template${version:+ $version}${variant:+ ($variant)}"
  key=$(printf '%s' "$template-$version" | tr -c 'a-z0-9-' '-' | cut -c1-40 | sed 's/-*$//')

  project_id=$(call POST projects "$(jq -n --arg n "$run-$key" \
    '{name: $n, status: "active", envs: [{name: "development", color: "#a855f7"}]}')" |
    jq -r '.data.id // empty') || return 1
  if [ -z "$project_id" ]; then
    project_id=$(call GET "projects?search=$run-$key" | jq -r --arg n "$run-$key" '.data[] | select(.name == $n) | .id')
  fi

  params='{}'
  local IFS_=$IFS
  IFS=,
  for need in ${needs%,}; do
    IFS=$IFS_
    local param=${need%%=*} with=${need#*=} with_key
    with_key=$(deploy "$param" "$with" "" "" '{}') || return 1
    params=$(printf '%s' "$params" | jq --arg k "$param" --arg v "$with_key" '. + {($k): $v}')
  done
  IFS=$IFS_

  deploy "$key" "$template" "${version:-}" "${variant:-}" "$params" >/dev/null
}

for arg in "$@"; do
  if test_one "$arg"; then
    passed+=("$arg")
  else
    failed+=("$arg")
    failures=$((failures + 1))
  fi
  cleanup_test
done

say "passed ${#passed[@]}, failed ${#failed[@]}"
for arg in "${failed[@]}"; do echo "   FAIL $arg"; done
[ "$failures" -eq 0 ]
