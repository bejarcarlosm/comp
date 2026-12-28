#!/usr/bin/env bash
# Genera una CA privada + cert del servidor Postgres (SAN = postgres) en ./certs.
# La CA y el cert no son secretos de terceros; la llave sí: queda 0600 y fuera de git.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p certs && cd certs
[ -f ca.crt ] && { echo "certs ya existen: no se tocan (borrar a mano para rotar)"; exit 0; }
openssl genrsa -out ca.key 4096 2>/dev/null
openssl req -x509 -new -key ca.key -sha256 -days 1825 -subj "/CN=comp-ai-internal-ca" -out ca.crt
openssl genrsa -out server.key 2048 2>/dev/null
openssl req -new -key server.key -subj "/CN=postgres" -out server.csr
printf "subjectAltName=DNS:postgres\nextendedKeyUsage=serverAuth\n" > ext.cnf
openssl x509 -req -in server.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 825 -sha256 -extfile ext.cnf -out server.crt 2>/dev/null
rm -f server.csr ext.cnf ca.srl
chmod 600 ca.key server.key; chmod 644 ca.crt server.crt
echo "ok: certs/ca.crt server.crt server.key"
