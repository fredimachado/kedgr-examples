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
RUN mkdir -p /out/app/bin /out/data \
 && GOOS=$TARGETOS GOARCH=$TARGETARCH go build -trimpath \
      -ldflags "-s -w \
        -X github.com/fredimachado/kedgr-examples/thumbs/app/internal/version.Version=${VERSION} \
        -X github.com/fredimachado/kedgr-examples/thumbs/app/internal/version.Commit=${COMMIT}" \
      -o /out/app/bin/thumbs ./cmd/thumbs \
 && for name in worker files healthcheck; do ln -s thumbs "/out/app/bin/$name"; done

FROM gcr.io/distroless/static-debian12:nonroot
LABEL org.opencontainers.image.source="https://github.com/fredimachado/kedgr-examples" \
      org.opencontainers.image.description="Thumbnail workers for trying Kedgr"
COPY --from=build /out/app /app
COPY --from=build --chown=65532:65532 /out/data /data
WORKDIR /app
ENV PORT=8080
EXPOSE 8080
# Kedgr replaces CMD with the linked commands for each role.
CMD ["/app/bin/thumbs"]
HEALTHCHECK --interval=15s --timeout=5s --start-period=10s --retries=3 \
  CMD ["/app/bin/healthcheck"]
