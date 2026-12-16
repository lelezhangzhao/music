FROM golang:1.23-alpine AS build
WORKDIR /src
ENV CGO_ENABLED=0 GOOS=linux
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN go build -trimpath -ldflags="-s -w" -o /out/music-server ./cmd/music-server

FROM alpine:3.20
RUN apk add --no-cache ca-certificates tzdata \
    && addgroup -S music && adduser -S -G music music \
    && mkdir -p /var/lib/music-server /etc/music-server \
    && chown -R music:music /var/lib/music-server
COPY --from=build /out/music-server /usr/local/bin/music-server
USER music
EXPOSE 8080
ENTRYPOINT ["/usr/local/bin/music-server", "-config", "/etc/music-server/config.yaml"]
