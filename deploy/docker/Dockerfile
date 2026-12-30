ARG DEBIAN_BASE=debian:bookworm-slim@sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e

FROM ${DEBIAN_BASE} AS build
ARG DEBIAN_SNAPSHOT=20261206T000000Z
WORKDIR /app
RUN rm -f /etc/apt/sources.list.d/debian.sources \
    && printf '%s\n' \
        "deb [check-valid-until=no] http://snapshot.debian.org/archive/debian/${DEBIAN_SNAPSHOT}/ bookworm main" \
        "deb [check-valid-until=no] http://snapshot.debian.org/archive/debian/${DEBIAN_SNAPSHOT}/ bookworm-updates main" \
        "deb [check-valid-until=no] http://snapshot.debian.org/archive/debian-security/${DEBIAN_SNAPSHOT}/ bookworm-security main" \
        > /etc/apt/sources.list \
    && apt-get update \
    && apt-get install --no-install-recommends -y \
        build-essential \
        ca-certificates \
        cmake \
        curl \
        git \
        libssl-dev \
        ninja-build \
    && rm -rf /var/lib/apt/lists/*

# Only the native tree feeds the compile below, so changes to the Lua
# Runtime sources do not invalidate the native build layer.
COPY native ./native
# The native CMakeLists also builds the shim host example from here.
COPY examples/runtime/native/shim_host.c ./examples/runtime/native/shim_host.c
RUN bash native/scripts/setup_lua_linux.sh \
    && test -f native/.deps/lua-5.5.1/include/lua.h \
    && cmake -S native -B build/native -G Ninja \
        -DCMAKE_BUILD_TYPE=Release \
        -DLUA_INCLUDE_DIR:PATH=/app/native/.deps/lua-5.5.1/include \
        -DLUA_LIBRARIES=/app/native/.deps/lua-5.5.1/liblua5.5.so.0 \
    && cmake --build build/native --parallel \
    && cp native/.deps/lua-5.5.1/liblua5.5.so.0 build/native/liblua5.5.so.0

FROM ${DEBIAN_BASE}
ARG DEBIAN_SNAPSHOT=20261206T000000Z

WORKDIR /app
RUN rm -f /etc/apt/sources.list.d/debian.sources \
    && printf '%s\n' \
        "deb [check-valid-until=no] http://snapshot.debian.org/archive/debian/${DEBIAN_SNAPSHOT}/ bookworm main" \
        "deb [check-valid-until=no] http://snapshot.debian.org/archive/debian/${DEBIAN_SNAPSHOT}/ bookworm-updates main" \
        "deb [check-valid-until=no] http://snapshot.debian.org/archive/debian-security/${DEBIAN_SNAPSHOT}/ bookworm-security main" \
        > /etc/apt/sources.list \
    && apt-get update \
    && apt-get install --no-install-recommends -y \
        ca-certificates \
        curl \
        libssl3 \
    && rm -rf /var/lib/apt/lists/* \
    && mkdir -p /var/lib/aither \
    && chown 10001:10001 /var/lib/aither

COPY --from=build /app/native/.deps/lua-5.5.1/lua /usr/local/bin/lua
COPY --from=build --chown=10001:10001 /app/build/native/liblua5.5.so.0 /app/build/native/liblua5.5.so.0
COPY --from=build --chown=10001:10001 /app/build/native/lua /app/build/native/lua
COPY --chown=10001:10001 src /app/src
# The image ships the Lua binaries and the Aither sources, so it
# carries both licenses, like every other packaged artifact.
COPY --chown=10001:10001 LICENSE LUA-LICENSE.txt /app/
COPY --chown=10001:10001 scripts/aither-service.lua /app/scripts/aither-service.lua

ENV AITHER_SERVICE_DEPLOYMENT=DOCKER
ENV AITHER_SERVICE_PORT=8080
ENV LUA_PATH="/app/src/?.lua;/app/src/?/init.lua;;"
ENV LUA_CPATH="/app/build/native/lua/?.so;;"
ENV LD_LIBRARY_PATH="/app/build/native"
ENV HOME=/tmp

EXPOSE 8080
HEALTHCHECK --interval=10s --timeout=3s --start-period=10s --retries=5 \
    CMD curl --fail --silent "http://127.0.0.1:${AITHER_SERVICE_PORT}/readyz" || exit 1

USER 10001:10001
ENTRYPOINT ["lua", "scripts/aither-service.lua"]
