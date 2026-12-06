FROM golang:1.22-alpine AS builder

WORKDIR /src
COPY go.mod ./
COPY apps/router-client ./apps/router-client

RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s -w" -o /out/router-client ./apps/router-client

FROM alpine:3.21

RUN apk add --no-cache ca-certificates curl jq

COPY --from=builder /out/router-client /usr/local/bin/router-client

ENTRYPOINT ["sleep", "infinity"]
