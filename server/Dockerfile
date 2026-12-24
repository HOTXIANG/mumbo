# syntax=docker/dockerfile:1

FROM node:22-alpine AS admin-builder
WORKDIR /admin

COPY admin/package.json admin/package-lock.json ./
RUN npm ci

COPY admin/ ./
RUN npm run build

FROM golang:1.26-alpine AS builder
WORKDIR /src

COPY server/go.mod server/go.sum ./
RUN go mod download

COPY server/ ./
COPY --from=admin-builder /admin/dist ./internal/adminui/dist
RUN CGO_ENABLED=0 GOOS=linux go build -tags adminui -trimpath -ldflags="-s -w" -o /out/mumbo-server ./cmd/mumbo-server

FROM gcr.io/distroless/static-debian12:nonroot
COPY --from=builder /out/mumbo-server /mumbo-server

ENV MUMBO_LISTEN_ADDR=":8080"
EXPOSE 8080

USER nonroot:nonroot
ENTRYPOINT ["/mumbo-server"]
