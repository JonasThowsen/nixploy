#!/usr/bin/env bash
# Use the Dune executable or packaged ELF, never a wrapper that overrides PATH.
set -euo pipefail
cli=$(realpath "$1")
example=$(realpath "$2")
case ${cli##*/} in main.exe|.nixploy-wrapped) ;; *) exit 2 ;; esac
root=$(mktemp -d)
trap 'rm -rf -- "$root"' EXIT
export root PATH="$root:$PATH" HOME="$root"
mkdir "$root/app"
cat >"$root/nix" <<'EOF'
#!/bin/sh
set -eu
[ "$PWD" = "$root/app" ] && [ "$*" = 'eval --json --no-update-lock-file --no-write-lock-file .#nixploy' ] || exit 99
: >"$root/evaluated"
echo '{"__schema":"v0.5","project":"sample","targets":{"staging":{"image":"image","ip":"NODE.invalid.","user":"deploy"}}}'
EOF
cat >"$root/ssh" <<'EOF'
#!/bin/sh
set -eu
case "$*" in *'StrictHostKeyChecking=yes'*'deploy@node.invalid'*) ;; *) : >"$root/unexpected"; exit 99 ;; esac
last=''
for arg in "$@"; do
  if [ "$last" = '-L' ]; then : >"${arg%%:*}"; exit 0; fi
  last=$arg
done
case "$last" in
  "'true'")
    if [ "$mode" = refused ]; then echo hidden >&2; exit 255; fi ;;
  "'podman' 'info' '--format' '{{.Host.RemoteSocket.Path}}'")
    if [ "$mode" = offline ]; then echo hidden >&2; exit 1; fi
    echo '/run/podman/podman.sock' ;;
  "'systemctl' '--system' 'list-units' '--all' '--type=service' '--output=json' '--no-pager'")
    if [ "$mode" = large ]; then
      jq -cn '[range(1025) | {unit:"app@\(.).service", active:"active",sub:"running"}]'
    else
      echo '[{"unit":"caddy.service","active":"active","sub":"running","description":"hidden"}]'
    fi ;;
  "'systemctl' '--user' 'list-units' '--all' '--type=service' '--output=json' '--no-pager'")
    echo hidden >&2; exit 1 ;;
  "'ss' '-H' '-lntu'")
    echo 'tcp LISTEN 0 128 127.0.0.1:443 *:*'
    echo 'tcp LISTEN 0 128 [::]:443 *:*'
    echo 'udp UNCONN 0 0 *:53 *:*' ;;
  "'cat' '/proc/meminfo'") echo 'MemAvailable: 3145728 kB' ;;
  "'df' '-P' '-k' '--' '/hidden'")
    printf 'header\n/dev/sda1 104857600 52428800 52428800 50%% /hidden\n' ;;
  *) : >"$root/unexpected"; exit 99 ;;
esac
EOF
cat >"$root/podman" <<'EOF'
#!/bin/sh
set -eu
case "$*" in
  'system connection list --format json') echo '[]' ;;
  'system connection add nixploy-sample-'*'-staging unix:///'*) ;;
  '--connection '*' info --format json')
    if [ "$mode" = large ]; then
      echo '{"host":{"cpus":9223372036854775807,"memTotal":1024}}'
    else
      echo '{"host":{"cpus":4,"memTotal":8589934592,"memFree":512},"store":{"graphRoot":"/hidden"}}'
    fi ;;
  '--connection '*' ps --all --no-trunc --format '*)
    [ "$#" = 7 ] && [ "$7" = '[{{json .ID}},{{json .Names}},{{json .State}},{{json (.Label "io.nixploy.managed")}},{{json (.Label "io.nixploy.resource_key")}},{{json (.Label "io.nixploy.project")}},{{json (.Label "io.nixploy.target")}}]' ] || exit 99
    if [ "$mode" = large ]; then
      jq -cn 'range(1000) | [("a" * 60 + (1000 + . | tostring)), "worker", "running", "true", "nixploy-shop", "x" * 250, "y" * 250]'
    else
      echo '["aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","nixploy-shop-1234567890-production-blue","running","true","nixploy-shop-1234567890-production","shop","production"]'
      echo '["bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","worker","exited","","hidden","hidden","hidden"]'
    fi ;;
  '--connection '*' system df --format json')
    if [ "$mode" = large ]; then echo '[]'; exit 0; fi
    echo '[{"Type":"Images","RawSize":4096,"RawReclaimable":1024},{"Type":"Containers","RawSize":2048,"RawReclaimable":0},{"Type":"Local Volumes","RawSize":512,"RawReclaimable":0}]' ;;
  *) : >"$root/unexpected"; exit 99 ;;
esac
EOF
chmod +x "$root/nix" "$root/ssh" "$root/podman"
args=(resources --directory "$root/app" --target staging --host-snapshot)
if "$cli" "${args[@]}" >"$root/output" 2>"$root/errors"; then exit 1; fi
test ! -e "$root/evaluated"
start=$(date +%s%3N)
mode=normal "$cli" "${args[@]}" --json >"$root/output" 2>>"$root/errors"
jq -se --slurpfile example "$example" --argjson start "$start" --argjson end "$(date +%s%3N)" '
  length == 1 and (.[0] | .observedAtMs >= $start and .observedAtMs <= $end and
    (.observedAtMs = $example[0].observedAtMs) == $example[0])' "$root/output"
mode=offline "$cli" "${args[@]}" --json >"$root/offline" 2>>"$root/errors"
jq -e '.containers == [] and .disk == null and .storage == null and
  .coverage == {containers:"unavailable",systemServices:"observed",userServices:"unavailable",listeners:"observed",hostResources:"partial",disk:"unavailable",storage:"unavailable"} and
  .hostResources == {cpus:null,memoryTotalBytes:null,memoryAvailableBytes:3221225472}' "$root/offline"
mode=large "$cli" "${args[@]}" --json >"$root/large" 2>>"$root/errors"
jq -e '.coverage.containers == "partial" and (.containers | length > 0 and length < 1000) and
  .coverage.systemServices == "partial" and (.systemServices | length == 1024) and
  .coverage.hostResources == "partial" and .hostResources == {cpus:null,memoryTotalBytes:1024,memoryAvailableBytes:null} and
  .coverage.storage == "unavailable" and .storage == null' "$root/large"
test "$(wc -c <"$root/large")" -le 2097152
if mode=refused "$cli" "${args[@]}" --json >"$root/refused" 2>>"$root/errors"; then exit 1; fi
jq -e '.error != null and .schema == null' "$root/refused"
if grep -qE 'hidden|127\.0\.0\.1' "$root"/{output,errors,offline,large,refused}; then exit 1; fi
test ! -e "$root/unexpected"
