# The docker-mobile agent as an image: one static binary and nothing else.
#
# Build it from the root of the repository, with Docker 25 or later:
#   docker build -f agent/Dockerfile -t docker-mobile-agent .
# The agent of such a build calls itself version "dev" and knows no commit.
# A release passes VERSION, COMMIT and BUILT as well.
#
# GO_VERSION is the Go that release builds use, here and in the release
# workflow, which reads it from this line. The image the build runs in is
# named by its digest too, so that it is the same one every time. The two
# belong together: change the digest in the FROM line with the version.
ARG GO_VERSION=1.27.1

# The build runs on the machine's own architecture and cross-compiles, so an
# image for another architecture needs no emulation.
FROM --platform=$BUILDPLATFORM golang:${GO_VERSION}-alpine@sha256:8a5910f31396cd4d89662f56c68b3ae31d374308270a1c3bd96672ee5ed43414 AS build
WORKDIR /src
COPY agent/go.mod agent/go.sum ./
RUN go mod download
# What differs from one build to the next is named after the download, so
# that another commit, or another architecture, does not fetch the modules
# again.
ARG TARGETOS
ARG TARGETARCH
ARG VERSION=dev
ARG COMMIT=unknown
ARG BUILT=unknown
COPY agent/ ./
# /rootfs is the whole file system of the image. The state folder is made
# here with the owner and mode the agent asks for, so that a new volume
# mounted over it starts out that way. The folder of the licences is made
# here as well: one that COPY makes would get the mode of the files, and
# could not be entered.
RUN CGO_ENABLED=0 GOOS=$TARGETOS GOARCH=$TARGETARCH \
      go build -trimpath -buildvcs=false \
        -ldflags "-s -w -X 'main.version=${VERSION}' -X 'main.commit=${COMMIT}' -X 'main.built=${BUILT}'" \
        -o /rootfs/usr/local/bin/docker-mobile-agent ./cmd/agent \
 && mkdir -m 0700 /rootfs/data \
 && mkdir -p -m 0755 /rootfs/usr/share/licenses/docker-mobile-agent
COPY --chmod=0644 LICENSE agent/THIRD_PARTY_NOTICES /rootfs/usr/share/licenses/docker-mobile-agent/

FROM scratch
ARG VERSION=dev
ARG COMMIT=unknown
ARG BUILT=unknown
LABEL org.opencontainers.image.title="docker-mobile-agent" \
      org.opencontainers.image.description="Lets the docker-mobile app control this Docker host" \
      org.opencontainers.image.url="https://github.com/retransmit/docker-mobile" \
      org.opencontainers.image.source="https://github.com/retransmit/docker-mobile" \
      org.opencontainers.image.licenses="GPL-3.0-only" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.revision="${COMMIT}" \
      org.opencontainers.image.created="${BUILT}"
COPY --from=build /rootfs/ /
ENV AGENT_DATA=/data
VOLUME /data
EXPOSE 8443
# The check asks the agent itself where it listens and whether over TLS, so
# it holds however the agent was started: on another port, or over plain
# HTTP. Docker before 25 does not know the start interval and takes the
# first half minute to call the container healthy.
HEALTHCHECK --interval=30s --timeout=5s --start-period=15s --start-interval=2s --retries=3 \
  CMD ["/usr/local/bin/docker-mobile-agent", "healthcheck"]
ENTRYPOINT ["/usr/local/bin/docker-mobile-agent"]
CMD ["serve"]
