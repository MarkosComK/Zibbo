# Builds the Rust stress runner for Linux inside the VM (no external crates,
# so the build needs no network beyond the base image).
FROM rust:1.87-slim-bookworm AS build
WORKDIR /src
COPY Cargo.toml Cargo.lock build.rs ./
COPY src ./src
# Use the CPU's full instruction set, as the JVM's JIT does for Java.
ENV RUSTFLAGS="-C target-cpu=native"
RUN cargo build --release --bin orderbook-stress

FROM debian:bookworm-slim
COPY --from=build /src/target/release/orderbook-stress /usr/local/bin/orderbook-stress
ENTRYPOINT ["orderbook-stress"]
