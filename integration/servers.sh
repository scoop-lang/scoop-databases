#!/usr/bin/env bash
# Run on the Docker host. With no host ports, Docker assigns random loopback ports.
set -euo pipefail
prefix=$1
tmp=$(mktemp -d)
trap 'rm -f "$tmp/"{ca.pem,ca.key,server.pem,server.key,server.csr,ext}; rmdir "$tmp"' EXIT
cd "$tmp"
pass=$(openssl rand -hex 24)
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout ca.key -out ca.pem -subj /CN=ScoopTestCA 2>/dev/null
openssl req -newkey rsa:2048 -nodes -keyout server.key -out server.csr -subj /CN=localhost 2>/dev/null
echo 'subjectAltName=DNS:localhost,IP:127.0.0.1' > ext
openssl x509 -req -days 1 -in server.csr -CA ca.pem -CAkey ca.key -set_serial 2 -extfile ext -out server.pem
# Only a one-day server key and public certificates enter the disposable container.
chmod 644 server.key
docker create --name "$prefix-my" -p "127.0.0.1:${3-}:3306" -e MYSQL_DATABASE=scoop -e MYSQL_USER=scoop \
    -e MYSQL_PASSWORD="$pass" -e MYSQL_RANDOM_ROOT_PASSWORD=yes mysql:8.4 \
    --ssl-ca=/ca.pem --ssl-cert=/server.pem --ssl-key=/server.key --require-secure-transport=ON >/dev/null
for file in ca.pem server.pem server.key; do docker cp "$file" "$prefix-my:/$file"; done
docker start "$prefix-my" >/dev/null
docker run -d --name "$prefix-pg" -p "127.0.0.1:${4-}:5432" -e POSTGRES_USER=scoop -e POSTGRES_PASSWORD="$pass" postgres:17 >/dev/null
docker run -d --name "$prefix-mg" -p "127.0.0.1:${5-}:27017" -e MONGO_INITDB_ROOT_USERNAME=scoop \
    -e MONGO_INITDB_ROOT_PASSWORD="$pass" mongo:8.0 >/dev/null
docker run -d --name "$prefix-sr" -p "127.0.0.1:${6-}:8000" "surrealdb/surrealdb:v$2" \
    start --user scoop --pass "$pass" --bind 0.0.0.0:8000 memory >/dev/null
for i in {1..90}; do
    if docker exec "$prefix-pg" pg_isready -h 127.0.0.1 -U scoop >/dev/null 2>&1 &&
       docker exec "$prefix-my" mysqladmin --protocol=tcp ping >/dev/null 2>&1 &&
       docker exec "$prefix-mg" mongosh --quiet --eval 'db.runCommand({ping:1}).ok' >/dev/null 2>&1; then
        break
    fi
    if [[ $i = 90 ]]; then echo 'Database startup timed out' >&2; exit 1; fi
    sleep 1
done
port() { docker port "$prefix-$1" "$2/tcp" | cut -d: -f2; }
echo "$pass $(port my 3306) $(port pg 5432) $(port mg 27017) $(port sr 8000)"
cat ca.pem
