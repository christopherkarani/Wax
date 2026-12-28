# From the folder v2: docker build -t wax-server -f crates/wax-server/Dockerfile .
FROM rust:1.93-slim-bookworm AS build
RUN apt-get update && apt-get install --yes --no-install-recommends gcc libc6-dev
WORKDIR /wax
COPY . .
RUN cargo build --release --locked --package wax-server

FROM debian:bookworm-slim
COPY --from=build /wax/target/release/wax-server /usr/local/bin/
RUN useradd --uid 10001 wax && mkdir /data && chown wax /data
USER wax
VOLUME /data
ENV WAX_SERVER_LISTEN=0.0.0.0:8787 WAX_SERVER_DATABASE=/data/server.db
EXPOSE 8787
CMD ["wax-server"]
