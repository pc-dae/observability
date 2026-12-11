FROM golang:1.23.4 AS build

WORKDIR /src
COPY go.mod ./
COPY cmd ./cmd
COPY internal ./internal
RUN CGO_ENABLED=0 go build -trimpath -ldflags='-s -w' -o /out/synthetic-prober ./cmd/prober

FROM docker.io/library/busybox:stable-musl

COPY --from=build /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
COPY --from=build /out/synthetic-prober /synthetic-prober
USER 10001:10001
ENTRYPOINT ["/synthetic-prober"]
