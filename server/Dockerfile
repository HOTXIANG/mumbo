# syntax=docker/dockerfile:1

FROM golang:1.26-alpine AS builder
WORKDIR /src

COPY go.mod go.sum ./
RUN go mod download

COPY . .
RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s -w" -o /out/mumbo-server ./cmd/mumbo-server

FROM gcr.io/distroless/static-debian12:nonroot
COPY --from=builder /out/mumbo-server /mumbo-server

ENV MUMBO_LISTEN_ADDR=":8080"
EXPOSE 8080

USER nonroot:nonroot
ENTRYPOINT ["/mumbo-server"]
