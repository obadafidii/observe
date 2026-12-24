#!/usr/bin/env bash
# Starts Grafana in Docker and a program that sends to it, until Ctrl+C.
set -euo pipefail

image=${DEMO_IMAGE:-grafana/otel-lgtm:0.44.0}
root=$(cd "$(dirname "$0")/../.." && pwd)
folder=$(mktemp -d)
container=
program=

fail() {
    echo "$1" >&2
    exit 1
}

address_of() {
    # It's empty if the container has stopped, which is noticed below.
    { docker port "$container" "$1/tcp" 2>/dev/null || true; } | head -n 1
}

stop() {
    trap - EXIT INT TERM
    if [ -n "$program" ]; then kill "$program" 2>/dev/null || true; fi
    if [ -n "$container" ]; then
        echo "Stopping."
        docker rm --force "$container" >/dev/null || true
    fi
    rm -rf "$folder"
}
trap stop EXIT
trap 'exit 0' INT TERM

command -v docker >/dev/null ||
    fail "The demo needs Docker: https://docs.docker.com/get-started/get-docker/"
docker info >/dev/null 2>&1 || fail "Docker isn't running. Start it, and try again."

if ! docker image inspect "$image" >/dev/null 2>&1; then
    echo "Downloading Grafana, about 1 GB. This happens only once."
    docker pull "$image"
fi

echo "1/2 Starting Grafana"
# Docker picks free ports, so nothing that already runs is in the way.
container=$(docker run --detach \
    --publish 127.0.0.1::3000 --publish 127.0.0.1::4318 "$image")
grafana=http://$(address_of 3000)
export OTEL_EXPORTER_OTLP_ENDPOINT
OTEL_EXPORTER_OTLP_ENDPOINT=http://$(address_of 4318)

deadline=$((SECONDS + 180))
until curl -fs -o /dev/null "$grafana/api/health" &&
    curl -s -o /dev/null "$OTEL_EXPORTER_OTLP_ENDPOINT"; do
    if [ "$(docker inspect --format '{{.State.Running}}' "$container")" != true ] ||
        [ $SECONDS -gt $deadline ]; then
        docker logs --tail 30 "$container" >&2
        fail "Grafana didn't start. Its last messages are above."
    fi
    sleep 1
done

echo "2/2 Sending metrics, logs and traces"
cd "$folder"
mojo run -I "$root" "$root/examples/demo/shop.mojo" &
program=$!
until [ -s shop.json ]; do
    kill -0 "$program" 2>/dev/null || fail "The program stopped."
    sleep 0.1
done
# This image lets anyone in as an admin, so it needs no password.
status=$(printf '{"dashboard": %s, "overwrite": true}' "$(cat shop.json)" |
    curl -sS --retry 5 --output answer --write-out '%{http_code}' \
        --header "Content-Type: application/json" --data-binary @- \
        "$grafana/api/dashboards/db") || true
if [ "$status" != 200 ]; then
    if [ -s answer ]; then cat answer >&2; echo >&2; fi
    fail "Grafana didn't take the dashboard (HTTP status $status)."
fi
sleep 15  # For the first data to arrive.

page="$grafana/d/observe-shop?from=now-5m&to=now&refresh=5s"
echo
echo "Your dashboard: $page"
echo "Press Ctrl+C to stop."
if [ -z "${CI:-}" ]; then
    if [ "$(uname)" = Darwin ]; then
        open "$page" || true
    elif command -v xdg-open >/dev/null; then
        xdg-open "$page" >/dev/null 2>&1 || true
    fi
fi
wait "$program" || fail "The program stopped."
