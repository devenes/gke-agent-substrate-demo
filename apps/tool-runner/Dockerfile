FROM --platform=$BUILDPLATFORM golang:1.27.4-alpine AS builder

ARG TARGETOS=linux
ARG TARGETARCH=amd64

WORKDIR /src
COPY go.mod ./
COPY apps/tool-runner ./apps/tool-runner

RUN CGO_ENABLED=0 GOOS=${TARGETOS} GOARCH=${TARGETARCH} \
    go build -trimpath -ldflags="-s -w" -o /out/tool-runner ./apps/tool-runner

FROM alpine:3.25

RUN mkdir -p /data/tools && chmod 0777 /data/tools

COPY --from=builder /out/tool-runner /usr/local/bin/tool-runner

EXPOSE 80
ENTRYPOINT ["/usr/local/bin/tool-runner"]
