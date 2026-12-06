FROM golang:1.27.4-alpine AS builder

WORKDIR /src
COPY go.mod ./
COPY apps/router-client ./apps/router-client

RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s -w" -o /out/router-client ./apps/router-client

FROM alpine:3.25

RUN apk add --no-cache ca-certificates curl jq \
    && addgroup -g 65532 -S nonroot \
    && adduser -u 65532 -S -G nonroot nonroot

COPY --from=builder /out/router-client /usr/local/bin/router-client

USER 65532:65532
ENTRYPOINT ["sleep", "infinity"]
