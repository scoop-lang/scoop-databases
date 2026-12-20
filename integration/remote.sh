#!/usr/bin/env bash
# Run from the repository root. Only the remote machine needs Docker and openssl.
set -euo pipefail
host=${1:?usage: bash integration/remote.sh SSH_HOST}
surreal=${2:-3.3.0}
case "$surreal" in 2.3.10|3.3.0) ;; *) echo "Expected 2.3.10 or 3.3.0" >&2; exit 2 ;; esac
scoop build integration --release
work=$(mktemp -d)
prefix=scoop-db-$(basename "$work" | tr -cd 'a-zA-Z0-9')
cleanup() {
    if [[ -S "$work/control" ]]; then ssh -S "$work/control" -O exit "$host" || true; fi
    ssh -o BatchMode=yes "$host" "docker rm -fv $prefix-my $prefix-pg $prefix-mg $prefix-sr >/dev/null" || true
    rm -f "$work/ca.pem" "$work/login"
    rmdir "$work"
}
trap cleanup EXIT
ssh -o BatchMode=yes "$host" bash -s -- "$prefix" "$surreal" < integration/servers.sh > "$work/login"
read -r SCOOP_DB_PASSWORD my pg mg sr < "$work/login"
tail -n +2 "$work/login" > "$work/ca.pem"
export SCOOP_DB_PASSWORD SCOOP_DB_CA="$work/ca.pem"
ssh -o BatchMode=yes -o ExitOnForwardFailure=yes -M -S "$work/control" -fN -L "127.0.0.1:43306:127.0.0.1:$my" \
    -L "127.0.0.1:45432:127.0.0.1:$pg" -L "127.0.0.1:47017:127.0.0.1:$mg" \
    -L "127.0.0.1:48000:127.0.0.1:$sr" "$host"
scoop run integration --release
