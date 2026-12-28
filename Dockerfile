# =============================================================================
# STAGE 1: Dependencies - Install and cache workspace dependencies
# =============================================================================
FROM oven/bun:1.4.4 AS deps

WORKDIR /app

# Copy workspace configuration (bunfig.toml pins the hoisted linker that the
# later stages expect; Bun >= 1.3 otherwise defaults to isolated installs)
COPY package.json bun.lock bunfig.toml ./

# Copy package.json files for all packages (exclude local db; use published @trycompai/db)
COPY packages/kv/package.json ./packages/kv/
COPY packages/ui/package.json ./packages/ui/
COPY packages/email/package.json ./packages/email/
COPY packages/integration-platform/package.json ./packages/integration-platform/
COPY packages/integrations/package.json ./packages/integrations/
COPY packages/utils/package.json ./packages/utils/
COPY packages/tsconfig/package.json ./packages/tsconfig/
COPY packages/analytics/package.json ./packages/analytics/
# (AgentBoss patch) app and portal depend on these four workspaces; upstream's list omitted them,
# so `bun install` failed with "workspace ... is listed in bun.lock but not on disk".
COPY packages/auth/package.json ./packages/auth/
COPY packages/billing/package.json ./packages/billing/
COPY packages/company/package.json ./packages/company/
COPY packages/db/package.json ./packages/db/

# Copy app package.json files
COPY apps/app/package.json ./apps/app/
COPY apps/portal/package.json ./apps/portal/

# Install all dependencies
RUN PRISMA_SKIP_POSTINSTALL_GENERATE=true bun install --ignore-scripts

# =============================================================================
# STAGE 2: Workspace - sources + every workspace package compiled to dist/
# (AgentBoss patch) Upstream copied the sources and ran `next build` straight
# away, but @trycompai/auth, billing, company, etc. export from dist/, so the
# build died with "Module not found: Can't resolve '@trycompai/auth'". Vercel
# gets this from `turbo build`; the Docker path never did. Here the local
# packages/db is built too (the published @trycompai/db on npm lags the schema).
# =============================================================================
FROM deps AS workspace

WORKDIR /app

COPY turbo.json ./
COPY packages ./packages
COPY apps/app ./apps/app
COPY apps/portal ./apps/portal

# Sources are present now: re-link the workspaces into the hoisted node_modules
RUN PRISMA_SKIP_POSTINSTALL_GENERATE=true bun install --ignore-scripts

# Build the dependency closure of app and portal (db, auth, billing, company, ...)
RUN TURBO_TELEMETRY_DISABLED=1 DO_NOT_TRACK=1 SKIP_ENV_VALIDATION=true \
    bunx turbo run build --ui=stream \
      --filter='@trycompai/app^...' --filter='@trycompai/portal^...'

# =============================================================================
# STAGE 2b: Migrator - prisma migrate deploy + seed with the LOCAL packages/db
# (AgentBoss patch) Upstream installed the published @trycompai/db ^1.3.4 and
# Prisma 6, which does not match the in-repo schema (Prisma 7, db 2.x).
# =============================================================================
FROM workspace AS migrator

WORKDIR /app/packages/db

CMD ["bunx", "prisma", "migrate", "deploy"]

# =============================================================================
# STAGE 3: App Builder
# =============================================================================
FROM workspace AS app-builder

WORKDIR /app

# Sources and compiled workspace packages come from the workspace stage.

# Pre-combine schemas and generate the Prisma client into
# node_modules/@prisma/client. The deps stage ran `bun install` with
# `--ignore-scripts` so packages/db's postinstall was skipped; we run
# it explicitly here so `next build` can resolve the generated runtime
# + types when it imports @prisma/client.
RUN cd packages/db && node scripts/combine-schemas.js \
                   && node scripts/generate-prisma-client-js.js

# (AgentBoss patch) same as the portal: keep apps/app/prisma/schema in sync with packages/db
RUN cd apps/app && bun run db:getschema

# Ensure Next build has required public env at build-time
ARG NEXT_PUBLIC_BETTER_AUTH_URL
ARG NEXT_PUBLIC_PORTAL_URL
ARG NEXT_PUBLIC_POSTHOG_KEY
ARG NEXT_PUBLIC_POSTHOG_HOST
ARG NEXT_PUBLIC_IS_DUB_ENABLED
ARG NEXT_PUBLIC_API_URL
ARG NEXT_PUBLIC_SELF_HOSTED
ENV NEXT_PUBLIC_BETTER_AUTH_URL=$NEXT_PUBLIC_BETTER_AUTH_URL \
    NEXT_PUBLIC_PORTAL_URL=$NEXT_PUBLIC_PORTAL_URL \
    NEXT_PUBLIC_POSTHOG_KEY=$NEXT_PUBLIC_POSTHOG_KEY \
    NEXT_PUBLIC_POSTHOG_HOST=$NEXT_PUBLIC_POSTHOG_HOST \
    NEXT_PUBLIC_IS_DUB_ENABLED=$NEXT_PUBLIC_IS_DUB_ENABLED \
    NEXT_PUBLIC_API_URL=$NEXT_PUBLIC_API_URL \
    NEXT_PUBLIC_SELF_HOSTED=$NEXT_PUBLIC_SELF_HOSTED \
    NEXT_TELEMETRY_DISABLED=1 NODE_ENV=production \
    NEXT_OUTPUT_STANDALONE=true \
    NODE_OPTIONS=--max_old_space_size=6144

# Build the app. Next.js inlines NEXT_PUBLIC_* values at build time, so only
# those lines of apps/app/.env are given to the build, from a BuildKit secret.
# Next.js parses them itself with its usual precedence, and the file and any
# env file in the standalone output are removed in this same step, so no
# layer holds them. Containers get their env at runtime (env_file).
RUN --mount=type=secret,id=app_env,required=false \
    cd apps/app; \
    if [ -f /run/secrets/app_env ]; then \
      grep -E '^NEXT_PUBLIC_[A-Za-z0-9_]+=' /run/secrets/app_env > .env.production.local || true; \
    fi; \
    SKIP_ENV_VALIDATION=true bun run build:docker; status=$?; \
    rm -f .env.production.local; \
    find .next/standalone -name '.env*' ! -name '*.example' -exec rm -rf {} +; \
    exit $status

# =============================================================================
# STAGE 4: App Production
# =============================================================================
FROM node:22.23.4-alpine AS app

WORKDIR /app

# Copy Next standalone output
COPY --from=app-builder /app/apps/app/.next/standalone ./
COPY --from=app-builder /app/apps/app/.next/static ./apps/app/.next/static
COPY --from=app-builder /app/apps/app/public ./apps/app/public

EXPOSE 3000
CMD ["node", "apps/app/server.js"]

# =============================================================================
# STAGE 5: Portal Builder
# =============================================================================
FROM workspace AS portal-builder

WORKDIR /app

# Sources and compiled workspace packages come from the workspace stage.

# Pre-combine schemas for portal build
# (AgentBoss patch) `build:docker` skips the `prebuild` hook that copies the model
# files into apps/portal/prisma/schema, so the generated client had no models and
# `next build` failed type-checking ("no exported member 'Member'"). Copy them here.
RUN cd packages/db && node scripts/combine-schemas.js
RUN cd apps/portal && bun run db:getschema

# Ensure Next build has required public env at build-time
ARG NEXT_PUBLIC_BETTER_AUTH_URL
ARG NEXT_PUBLIC_API_URL
ENV NEXT_PUBLIC_BETTER_AUTH_URL=$NEXT_PUBLIC_BETTER_AUTH_URL \
    NEXT_PUBLIC_API_URL=$NEXT_PUBLIC_API_URL \
    NEXT_TELEMETRY_DISABLED=1 NODE_ENV=production \
    NEXT_OUTPUT_STANDALONE=true \
    NODE_OPTIONS=--max_old_space_size=6144

# Build the portal (NEXT_PUBLIC_* lines only, removed in the same step, as for the app)
RUN --mount=type=secret,id=portal_env,required=false \
    cd apps/portal; \
    if [ -f /run/secrets/portal_env ]; then \
      grep -E '^NEXT_PUBLIC_[A-Za-z0-9_]+=' /run/secrets/portal_env > .env.production.local || true; \
    fi; \
    SKIP_ENV_VALIDATION=true bun run build:docker; status=$?; \
    rm -f .env.production.local; \
    find .next/standalone -name '.env*' ! -name '*.example' -exec rm -rf {} +; \
    exit $status

# =============================================================================
# STAGE 6: Portal Production
# =============================================================================
FROM node:22.23.4-alpine AS portal

WORKDIR /app

# Copy Next standalone output for portal
COPY --from=portal-builder /app/apps/portal/.next/standalone ./
COPY --from=portal-builder /app/apps/portal/.next/static ./apps/portal/.next/static
COPY --from=portal-builder /app/apps/portal/public ./apps/portal/public

EXPOSE 3000
CMD ["node", "apps/portal/server.js"]

# (Trigger.dev hosted; no local runner stage)
