# syntax=docker/dockerfile:1

FROM node:22-alpine AS admin-builder
WORKDIR /src/admin
COPY admin/package.json admin/package-lock.json ./
RUN npm ci --no-audit --no-fund
COPY admin/index.html admin/tsconfig.json admin/vite.config.ts ./
COPY admin/scripts ./scripts
COPY admin/src ./src
COPY admin/test ./test
RUN npm run build

FROM golang:1.26-alpine AS server-builder
WORKDIR /src/server
COPY server/go.mod server/go.sum ./
RUN go mod download
COPY server/ ./
RUN rm -rf ./internal/adminui/dist
COPY --from=admin-builder /src/admin/dist ./internal/adminui/dist
RUN CGO_ENABLED=0 GOOS=linux go build -tags adminui -trimpath -ldflags="-s -w" -o /out/mumbo-server ./cmd/mumbo-server

FROM gcr.io/distroless/static-debian12:nonroot
COPY --from=server-builder /out/mumbo-server /mumbo-server

ENV MUMBO_LISTEN_ADDR=":8080"
EXPOSE 8080 8090

USER nonroot:nonroot
ENTRYPOINT ["/mumbo-server"]
