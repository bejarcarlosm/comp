# Comp AI en un host propio (fork AGPL-3.0 de trycompai/comp)

Cambios respecto de upstream (todos marcados como "self-host patch" en el codigo):
- `Dockerfile`: etapa `workspace` que compila db local + auth, billing, company, email, kv, ui... con `turbo build` antes de `next build` (upstream no lo hacia: `Can't resolve '@trycompai/auth'`); migrator con el `packages/db` local (Prisma 7) en vez del `@trycompai/db` de npm; modelos Prisma copiados para app y portal; `NEXT_PUBLIC_SELF_HOSTED`.
- `apps/api/src/app/s3.ts` + `policies.controller.ts`: los 4 endpoints de PDF de politicas usan el endpoint S3 configurado (`APP_AWS_ENDPOINT`, path-style) en vez de AWS fijo.
- `deploy/vps8/`: compose con Postgres (TLS con CA privada; el codigo exige TLS verificado para hosts no-localhost), MinIO, api, app y portal; puertos solo en `TAILNET_IP`.
- `.github/workflows/agentboss-images.yml`: construye 4 imagenes en GHCR (la IP privada se pasa como input; no hay datos del operador en el repo).

Orden: `gen-pg-tls.sh` -> crear `.env` (ver `env.example`) -> `docker compose up -d postgres minio` -> `docker compose --profile tools run --rm migrator` -> `... seeder` -> `docker compose up -d api app portal`.
Reversa: `docker compose -p comp-ai down` (sin `-v` conserva los datos).
