# probe-test: distroless image for e2e-m15 probe validation.
#
# Contains only the static echo-server binary — no sh/curl/nc/printf.
# This proves that kanata-probe (virtiofs-injected) drives httpGet/tcpSocket
# probes without relying on container-resident tools.
#
# Build (host must have docker with buildx arm64 support):
#   docker buildx build --platform linux/arm64 \
#     -t kanata/probe-test:latest \
#     --output type=oci,dest=.artifacts/probe-test-image.tar \
#     images/probe-test/

FROM --platform=linux/arm64 golang:1.22-alpine AS builder
WORKDIR /src
COPY go.mod .
COPY echo-server.go .
RUN CGO_ENABLED=0 GOOS=linux GOARCH=arm64 \
    go build -ldflags '-s -w' -o /echo-server .

FROM --platform=linux/arm64 gcr.io/distroless/base-debian12:nonroot
COPY --from=builder /echo-server /echo-server
USER nonroot
ENTRYPOINT ["/echo-server"]
