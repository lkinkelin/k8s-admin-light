# Image minimale : le binaire seul, sans OS (FROM scratch), utilisateur non root.
FROM golang:1.25-alpine AS build
WORKDIR /src
COPY go.mod *.go ./
RUN go vet ./... && go test ./... && CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /denylist-server .

FROM scratch
COPY --from=build /denylist-server /denylist-server
USER 65534:65534
ENTRYPOINT ["/denylist-server"]
