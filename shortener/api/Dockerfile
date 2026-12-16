# Cross-compile on the builder's architecture without emulation.
FROM --platform=$BUILDPLATFORM golang:1.25.8-alpine AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
ARG TARGETOS=linux
ARG TARGETARCH
ARG VERSION=dev
ARG COMMIT=unknown
ENV CGO_ENABLED=0
RUN mkdir -p /out/app/bin \
 && GOOS=$TARGETOS GOARCH=$TARGETARCH go build -trimpath \
      -ldflags "-s -w \
        -X github.com/fredimachado/kedgr-examples/shortener/api/internal/version.Version=${VERSION} \
        -X github.com/fredimachado/kedgr-examples/shortener/api/internal/version.Commit=${COMMIT}" \
      -o /out/app/bin/shortener ./cmd/shortener \
 && ln -s shortener /out/app/bin/healthcheck

FROM gcr.io/distroless/static-debian12:nonroot
LABEL org.opencontainers.image.source="https://github.com/fredimachado/kedgr-examples" \
      org.opencontainers.image.description="URL shortener for trying Kedgr: Go, Postgres, Redis and OpenObserve"
COPY --from=build /out/app /app
WORKDIR /app
ENV PORT=8080
EXPOSE 8080
CMD ["/app/bin/shortener"]
HEALTHCHECK --interval=15s --timeout=5s --start-period=10s --retries=3 \
  CMD ["/app/bin/healthcheck"]
