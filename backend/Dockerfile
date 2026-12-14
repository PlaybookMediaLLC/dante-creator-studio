# syntax=docker/dockerfile:1.7
FROM golang:1.25-alpine@sha256:1ae0735f00daffa3aaf1363a5184c0d2dc55c78e3db4ec70241cdac97bf84b59 AS builder

ARG REVISION=dev
ARG TARGETOS=linux
ARG TARGETARCH=amd64
WORKDIR /src

COPY go.mod go.sum ./
RUN go mod download

COPY . .
RUN CGO_ENABLED=0 GOOS=${TARGETOS} GOARCH=${TARGETARCH} go build -trimpath -ldflags "-s -w \
    -X github.com/PlaybookMediaLLC/dante-creator-studio/backend/pkg/version.REVISION=${REVISION}" \
    -o /out/dante-api ./cmd/dante-api && \
    CGO_ENABLED=0 GOOS=${TARGETOS} GOARCH=${TARGETARCH} go build -trimpath -ldflags "-s -w \
    -X github.com/PlaybookMediaLLC/dante-creator-studio/backend/pkg/version.REVISION=${REVISION}" \
    -o /out/podcli ./cmd/podcli

FROM gcr.io/distroless/static-debian12:nonroot@sha256:afa5c872c891853ca7fcf1f12c3edb23f7eeef36189728842dd51042ff57f7ab

LABEL org.opencontainers.image.title="dante-api"
LABEL org.opencontainers.image.vendor="Playbook Interactive Media LLC"

WORKDIR /app
COPY --from=builder /out/dante-api /app/dante-api
COPY --from=builder /out/podcli /app/podcli
COPY --from=builder /src/migrations /app/migrations

USER nonroot:nonroot
EXPOSE 9898 9999

HEALTHCHECK --interval=30s --timeout=3s --retries=3 CMD ["/app/podcli", "check", "http", "--timeout=2s", "http://127.0.0.1:9898/healthz"]

ENTRYPOINT ["/app/dante-api"]
