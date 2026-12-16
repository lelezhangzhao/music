FROM golang:1.23-alpine AS build
WORKDIR /src
ENV CGO_ENABLED=0 GOOS=linux
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN go build -trimpath -ldflags="-s -w" -o /out/music-agent ./cmd/music-agent

FROM alpine:3.20
RUN apk add --no-cache ca-certificates tzdata \
    && addgroup -S music && adduser -S -G music music \
    && mkdir -p /var/lib/music-agent /etc/music-agent /library \
    && chown -R music:music /var/lib/music-agent
COPY --from=build /out/music-agent /usr/local/bin/music-agent
USER music
EXPOSE 8088
ENTRYPOINT ["/usr/local/bin/music-agent", "-config", "/etc/music-agent/config.yaml"]
