FROM --platform=$BUILDPLATFORM golang:1.27.4-alpine AS builder

ARG TARGETOS=linux
ARG TARGETARCH=amd64

WORKDIR /src
COPY go.mod ./
COPY apps/stateful-agent ./apps/stateful-agent

RUN CGO_ENABLED=0 GOOS=${TARGETOS} GOARCH=${TARGETARCH} \
    go build -trimpath -ldflags="-s -w" -o /out/stateful-agent ./apps/stateful-agent

FROM alpine:3.25

RUN apk add --no-cache ca-certificates \
    && mkdir -p /data/workspace /var/tmp \
    && chmod 0777 /data/workspace /var/tmp

COPY --from=builder /out/stateful-agent /usr/local/bin/stateful-agent

EXPOSE 80 9090
ENTRYPOINT ["/usr/local/bin/stateful-agent"]
