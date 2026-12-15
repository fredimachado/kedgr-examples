FROM --platform=$BUILDPLATFORM golang:1.25.8-alpine AS build
WORKDIR /src
COPY go.mod ./
COPY . .
ARG TARGETOS=linux
ARG TARGETARCH
ARG VERSION=dev
ARG COMMIT=unknown
ENV CGO_ENABLED=0
RUN mkdir -p /out/app/bin \
 && GOOS=$TARGETOS GOARCH=$TARGETARCH go build -trimpath \
      -ldflags "-s -w -X main.version=${VERSION} -X main.commit=${COMMIT}" \
      -o /out/app/bin/ops-alerts ./cmd/ops-alerts \
 && ln -s ops-alerts /out/app/bin/healthcheck

FROM gcr.io/distroless/static-debian12:nonroot
LABEL org.opencontainers.image.source="https://github.com/fredimachado/kedgr-examples" \
      org.opencontainers.image.description="In-memory Kedgr alert receiver"
COPY --from=build /out/app /app
WORKDIR /app
ENV PORT=8090
EXPOSE 8090
CMD ["/app/bin/ops-alerts"]
HEALTHCHECK --interval=15s --timeout=5s --start-period=10s --retries=3 \
  CMD ["/app/bin/healthcheck"]
