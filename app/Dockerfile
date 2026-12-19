# syntax=docker/dockerfile:1.7

FROM golang:1.23.6-alpine AS builder

WORKDIR /src

COPY go.mod go.sum* ./
RUN go mod download

COPY *.go ./
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /out/app .


FROM golang:1.23.6-alpine AS test

WORKDIR /src

COPY go.mod go.sum* ./
RUN go mod download

COPY *.go ./
RUN CGO_ENABLED=0 go test -v ./...


FROM alpine:3.21.3 AS runtime

RUN addgroup -S appgroup && adduser -S appuser -G appgroup

WORKDIR /app
COPY --from=builder --chown=appuser:appgroup /out/app /app/app

ENV PORT=8080
ENV APP_VERSION=0.1.0
ENV SHUTDOWN_TIMEOUT_SEC=15
ENV MAX_WORK_MS=2000

EXPOSE 8080
USER appuser

HEALTHCHECK --interval=5s --timeout=3s --start-period=5s --retries=3 \
  CMD wget --no-verbose --tries=1 --spider http://127.0.0.1:8080/health || exit 1

ENTRYPOINT ["/app/app"]