# Multi-stage build of the portal image (https://backstage.io/docs/deployment/docker#multi-stage-build).
# Build context: the repository root.
#   docker build -t platform-demo-backstage:dev .
# Base images are pinned by digest (Dependabot proposes updates). The runtime image is distroless: it has no shell, no package manager and none
# of Debian's utilities (util-linux, systemd, login ...), so it has none of their CVEs (the Debian-slim base had 47 HIGH/CRITICAL, none fixable).

# ---- stage 1: package.json skeletons (keeps the dependency layer cached while only sources change) ----
FROM node:24-trixie-slim@sha256:fc3d17e5f2086c620cceb5410af6a7b1e44e6e3079865fbd991101784c896fe6 AS packages
WORKDIR /app
COPY package.json backstage.json ./
COPY packages packages
COPY plugins plugins
RUN find packages \! -name "package.json" -mindepth 2 -maxdepth 2 -exec rm -rf {} \+

# ---- stage 2: build the frontend and the backend bundle ----
FROM node:24-trixie-slim@sha256:fc3d17e5f2086c620cceb5410af6a7b1e44e6e3079865fbd991101784c896fe6 AS build
ENV PYTHON=/usr/bin/python3
RUN apt-get update && apt-get install -y --no-install-recommends python3 g++ build-essential libsqlite3-dev && rm -rf /var/lib/apt/lists/*
USER node
WORKDIR /app
# BuildKit creates the parents of a cache mount as root; yarn needs to write next to it.
RUN mkdir -p /home/node/.yarn/berry
COPY --chown=node:node .yarn ./.yarn
COPY --chown=node:node .yarnrc.yml ./
COPY --from=packages --chown=node:node /app .
COPY --chown=node:node yarn.lock ./
# our own plugins, installed from tarballs until a package registry exists (README, "Custom plugins")
COPY --chown=node:node vendor ./vendor
RUN --mount=type=cache,target=/home/node/.yarn/berry/cache,sharing=locked,uid=1000,gid=1000 \
    yarn install --immutable
COPY --chown=node:node . .
RUN yarn tsc && yarn build:backend

# ---- stage 3: prepare the runtime tree (the distroless image below cannot run commands) ----
FROM node:24-trixie-slim@sha256:fc3d17e5f2086c620cceb5410af6a7b1e44e6e3079865fbd991101784c896fe6 AS runtime-prep
ENV NODE_ENV=production
USER node
WORKDIR /app
RUN mkdir -p /home/node/.yarn/berry

COPY --from=build --chown=node:node /app/.yarn ./.yarn
COPY --from=build --chown=node:node /app/.yarnrc.yml /app/backstage.json ./
COPY --from=build --chown=node:node /app/yarn.lock /app/package.json /app/packages/backend/dist/skeleton.tar.gz ./
RUN tar xzf skeleton.tar.gz && rm skeleton.tar.gz

COPY --chown=node:node vendor ./vendor
# Native modules come as prebuilt binaries (glibc, the same as the distroless image); there is no toolchain at runtime, and TechDocs are
# built outside the image (techdocs.builder: external, docs/techdocs.md).
RUN --mount=type=cache,target=/home/node/.yarn/berry/cache,sharing=locked,uid=1000,gid=1000 \
    yarn workspaces focus --all --production && rm -rf "$(yarn cache clean)"

COPY --from=build --chown=node:node /app/packages/backend/dist/bundle.tar.gz ./
RUN tar xzf bundle.tar.gz && rm bundle.tar.gz
COPY --chown=node:node app-config*.yaml ./
COPY --chown=node:node catalog ./catalog
# Amazon RDS certificate authorities (public, https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem): the database is RDS and
# its certificate is signed by them, not by the CAs in the distroless base image. Refresh the file when AWS rotates the CAs.
COPY --chown=node:node certs/rds-global-bundle.pem ./certs/rds-global-bundle.pem
# yarn is not needed to run the backend, and neither is its cache
RUN rm -rf .yarn .yarnrc.yml /home/node/.yarn
USER root
RUN mkdir -p /data && chown 65532:65532 /data

# ---- stage 4: runtime ----
# CA certificates (TLS to Dex and GitHub) are part of the distroless image; the user is `nonroot` (65532), the chart runs it as such.
FROM gcr.io/distroless/nodejs24-debian13:nonroot@sha256:5fdb66b60fd1637afb585b529db7d4a3c58df77d6deecae93e6fb918844497fe
ENV NODE_ENV=production \
    NODE_OPTIONS="--max-old-space-size=768" \
    NODE_EXTRA_CA_CERTS=/app/certs/rds-global-bundle.pem \
    TECHDOCS_CACHE=/data
WORKDIR /app
COPY --from=runtime-prep --chown=65532:65532 /app ./
# Published TechDocs sites are read from here (techdocs.publisher.local): mount a volume over it.
COPY --from=runtime-prep --chown=65532:65532 /data /data
VOLUME /data

EXPOSE 7007
# the base image's entrypoint is /nodejs/bin/node
CMD ["packages/backend", "--config", "app-config.yaml", "--config", "app-config.production.yaml"]
