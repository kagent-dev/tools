### STAGE 1: download-tools-cli
ARG BASE_IMAGE_REGISTRY=cgr.dev
FROM $BASE_IMAGE_REGISTRY/chainguard/wolfi-base:latest AS tools

ENV LANG=C.UTF-8
ENV LC_ALL=C.UTF-8

RUN apk update && apk add  \
    curl openssl bash git ca-certificates \
    && rm -rf /var/cache/apk/*

ARG TARGETARCH
WORKDIR /downloads

ARG TOOLS_KUBECTL_VERSION
RUN curl -LO "https://dl.k8s.io/release/v$TOOLS_KUBECTL_VERSION/bin/linux/$TARGETARCH/kubectl" \
    && chmod +x kubectl \
    && /downloads/kubectl version --client

# Install kubectl-argo-rollouts
ARG TOOLS_ARGO_ROLLOUTS_VERSION
RUN curl -Lo /downloads/kubectl-argo-rollouts https://github.com/argoproj/argo-rollouts/releases/download/v${TOOLS_ARGO_ROLLOUTS_VERSION}/kubectl-argo-rollouts-linux-${TARGETARCH} \
    && chmod +x /downloads/kubectl-argo-rollouts \
    && /downloads/kubectl-argo-rollouts version

# helm, istioctl and cilium are built from source in the cli-builder stage.

### STAGE 1b: cli-builder
# Rebuilds helm, istioctl and cilium-cli from their release tags with the
# builder's Go toolchain, bumping the golang.org/x modules named in
# TOOLS_CLI_GO_DEPS. Upstream release binaries lag Go and x/net security fixes
# by weeks, which leaves the image failing vulnerability scans.
ARG BASE_IMAGE_REGISTRY=cgr.dev
ARG BUILDARCH=amd64
FROM --platform=linux/$BUILDARCH $BASE_IMAGE_REGISTRY/chainguard/go:latest AS cli-builder
ARG TARGETARCH
ARG TOOLS_CLI_GO_DEPS
ENV CGO_ENABLED=0 GOOS=linux GOARCH=$TARGETARCH
WORKDIR /src

ARG TOOLS_HELM_VERSION
RUN --mount=type=cache,target=/root/go/pkg/mod,rw      \
    --mount=type=cache,target=/root/.cache/go-build,rw \
    set -eux; \
    git clone --quiet --depth 1 --branch "v${TOOLS_HELM_VERSION}" https://github.com/helm/helm.git helm; \
    cd helm; \
    if [ -n "${TOOLS_CLI_GO_DEPS}" ]; then go get ${TOOLS_CLI_GO_DEPS}; fi; \
    go build -trimpath -o /out/helm -ldflags "-w -s \
      -X helm.sh/helm/v4/internal/version.version=v${TOOLS_HELM_VERSION} \
      -X helm.sh/helm/v4/internal/version.gitCommit=$(git rev-parse HEAD) \
      -X helm.sh/helm/v4/internal/version.gitTreeState=clean" ./cmd/helm

ARG TOOLS_CILIUM_VERSION
RUN --mount=type=cache,target=/root/go/pkg/mod,rw      \
    --mount=type=cache,target=/root/.cache/go-build,rw \
    set -eux; \
    git clone --quiet --depth 1 --branch "v${TOOLS_CILIUM_VERSION}" https://github.com/cilium/cilium-cli.git cilium-cli; \
    cd cilium-cli; \
    if [ -n "${TOOLS_CLI_GO_DEPS}" ]; then go get ${TOOLS_CLI_GO_DEPS}; fi; \
    go mod vendor; \
    go build -trimpath -o /out/cilium -ldflags "-w -s \
      -X github.com/cilium/cilium/cilium-cli/defaults.CLIVersion=v${TOOLS_CILIUM_VERSION}" ./cmd/cilium

ARG TOOLS_ISTIO_VERSION
RUN --mount=type=cache,target=/root/go/pkg/mod,rw      \
    --mount=type=cache,target=/root/.cache/go-build,rw \
    set -eux; \
    git clone --quiet --depth 1 --branch "${TOOLS_ISTIO_VERSION}" https://github.com/istio/istio.git istio; \
    cd istio; \
    if [ -n "${TOOLS_CLI_GO_DEPS}" ]; then go get ${TOOLS_CLI_GO_DEPS}; fi; \
    go build -trimpath -o /out/istioctl -ldflags "-w -s \
      -X istio.io/istio/pkg/version.buildVersion=${TOOLS_ISTIO_VERSION} \
      -X istio.io/istio/pkg/version.buildGitRevision=$(git rev-parse HEAD) \
      -X istio.io/istio/pkg/version.buildStatus=Clean \
      -X istio.io/istio/pkg/version.buildTag=${TOOLS_ISTIO_VERSION}" ./istioctl/cmd/istioctl

### STAGE 2: build-tools MCP
ARG BASE_IMAGE_REGISTRY=cgr.dev
ARG BUILDARCH=amd64
FROM --platform=linux/$BUILDARCH $BASE_IMAGE_REGISTRY/chainguard/go:latest AS builder
ARG TARGETPLATFORM
ARG TARGETARCH
ARG BUILDARCH
ARG LDFLAGS

WORKDIR /workspace

# Copy the Go Modules manifests
COPY go.mod go.mod
COPY go.sum go.sum

# cache deps before building and copying source so that we don't need to re-download as much
# and so that source changes don't invalidate our downloaded layer
RUN --mount=type=cache,target=/root/go/pkg/mod,rw      \
    --mount=type=cache,target=/root/.cache/go-build,rw \
     go mod download

# Copy the go source
COPY cmd cmd
COPY internal internal
COPY pkg pkg

# Build
# the GOARCH has not a default value to allow the binary be built according to the host where the command
# was called. For example, if we call make docker-build in a local env which has the Apple Silicon M1 SO
# the docker BUILDPLATFORM arg will be linux/arm64 when for Apple x86 it will be linux/amd64. Therefore,
# by leaving it empty we can ensure that the container and binary shipped on it will have the same platform.
RUN --mount=type=cache,target=/root/go/pkg/mod,rw      \
    --mount=type=cache,target=/root/.cache/go-build,rw \
    echo "Building tool-server for $TARGETARCH on $BUILDARCH" && \
    CGO_ENABLED=0 GOOS=${TARGETOS:-linux} GOARCH=${TARGETARCH} go build -a -trimpath -ldflags "-s -w $LDFLAGS" -o tool-server ./cmd

### STAGE 3: assemble kagent Agent Plugin roots
# Only the small files and links are assembled here, on their own base so CLI
# downloads do not invalidate this stage. Binaries are copied in the final stage.
ARG BASE_IMAGE_REGISTRY=cgr.dev
FROM $BASE_IMAGE_REGISTRY/chainguard/wolfi-base:latest AS plugin
ARG VERSION=dev
COPY plugin /src/plugin
RUN set -eu; \
    root=/out/opt/kagent-tools; skills_root=/out/opt/kagent-tools-skills; \
    plugin_version="${VERSION#v}"; \
    mkdir -p "$root/bin" "$root/config" "$skills_root" /out/usr/bin; \
    sed "s/__VERSION__/${plugin_version}/" /src/plugin/plugin.json.tmpl > "$root/plugin.json"; \
    sed "s/__VERSION__/${plugin_version}/" /src/plugin/skills-plugin.json.tmpl > "$skills_root/plugin.json"; \
    install -m 0644 /src/plugin/mcp.json "$root/mcp.json"; \
    install -m 0644 /src/plugin/config/kubeconfig "$root/config/kubeconfig"; \
    cp -R /src/plugin/skills "$root/skills"; \
    cp -R /src/plugin/skills "$skills_root/skills"; \
    find /out/opt -type d -exec chmod 0755 {} +; \
    find /out/opt -type f ! -path '*/bin/*' -exec chmod 0644 {} +; \
    ln -s /opt/kagent-tools/bin/kagent-tools /out/tool-server; \
    for binary in kubectl helm istioctl kubectl-argo-rollouts cilium; do \
      ln -s "/opt/kagent-tools/bin/$binary" "/out/usr/bin/$binary"; \
    done; \
    chown -R 65532:65532 /out/opt

# The tools-skills image holds only the skills root, so an Agent that mounts it
# does not pull the CLIs. The last stage is the default build target, so keep
# this stage above it.
FROM scratch AS skills
ARG VERSION
COPY --from=plugin /out/opt/kagent-tools-skills /opt/kagent-tools-skills
LABEL org.opencontainers.image.source=https://github.com/kagent-dev/tools
LABEL org.opencontainers.image.description="kagent Agent Plugin with the kagent-tools skills only"
LABEL org.opencontainers.image.version="$VERSION"

FROM gcr.io/distroless/static:nonroot

WORKDIR /
USER 65532:65532
ENV PATH=/opt/kagent-tools/bin:$PATH:/bin

# /opt/kagent-tools        -> kagent Agent Plugin root (CLIs + stdio MCP server + skills)
# /opt/kagent-tools-skills -> skills-only Agent Plugin root
# /tool-server, /bin/*     -> backward-compatible symlinks (distroless /bin -> usr/bin)
# Content layers, ordered from least to most frequently changed:
#   1. downloaded CLIs: kubectl, kubectl-argo-rollouts (change on a version bump)
#   2. CLIs built from source: helm, istioctl, cilium (change on a version or
#      TOOLS_CLI_GO_DEPS bump)
#   3. plugin manifests, skills and links (a few KiB)
#   4. the Go server (changes on every commit, ~70 MiB)
# so a Go or skill change re-ships only the small layers.
COPY --from=tools --chown=65532:65532 --chmod=0755 \
    /downloads/kubectl /downloads/kubectl-argo-rollouts \
    /opt/kagent-tools/bin/
COPY --from=cli-builder --chown=65532:65532 --chmod=0755 \
    /out/helm /out/istioctl /out/cilium \
    /opt/kagent-tools/bin/
COPY --from=plugin /out/ /
COPY --from=builder --chown=65532:65532 --chmod=0755 /workspace/tool-server /opt/kagent-tools/bin/kagent-tools

ARG VERSION

LABEL org.opencontainers.image.source=https://github.com/kagent-dev/tools
LABEL org.opencontainers.image.description="Kagent MCP tools server and kagent Agent Plugin (skills bundle)"
LABEL org.opencontainers.image.authors="Kagent Creators 🤖"
LABEL org.opencontainers.image.version="$VERSION"

ENTRYPOINT ["/opt/kagent-tools/bin/kagent-tools"]
