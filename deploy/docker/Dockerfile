FROM debian:bookworm-slim AS build

WORKDIR /app
RUN apt-get update \
    && apt-get install --no-install-recommends -y \
        build-essential \
        ca-certificates \
        cmake \
        curl \
        ninja-build \
    && rm -rf /var/lib/apt/lists/*

COPY . .
RUN bash native/scripts/setup_lua_linux.sh \
    && test -f native/.deps/lua-5.5.1/include/lua.h \
    && cmake -S native -B build/native -G Ninja \
        -DCMAKE_BUILD_TYPE=Release \
        -DLUA_INCLUDE_DIR:PATH=/app/native/.deps/lua-5.5.1/include \
        -DLUA_LIBRARIES=/app/native/.deps/lua-5.5.1/liblua5.5.so.0 \
    && cmake --build build/native --parallel \
    && cp native/.deps/lua-5.5.1/liblua5.5.so.0 build/native/liblua5.5.so.0

FROM debian:bookworm-slim

WORKDIR /app
RUN apt-get update \
    && apt-get install --no-install-recommends -y \
        ca-certificates \
        curl \
    && rm -rf /var/lib/apt/lists/*

COPY --from=build /app/native/.deps/lua-5.5.1/lua /usr/local/bin/lua
COPY --from=build /app/build/native/liblua5.5.so.0 /app/build/native/liblua5.5.so.0
COPY --from=build /app/build/native/lua /app/build/native/lua
COPY --from=build /app/src /app/src
COPY --from=build /app/scripts/aither-service.lua /app/scripts/aither-service.lua

ENV AITHER_SERVICE_DEPLOYMENT=DOCKER
ENV AITHER_SERVICE_PORT=8080
ENV LUA_PATH="/app/src/?.lua;/app/src/?/init.lua;;"
ENV LUA_CPATH="/app/build/native/lua/?.so;;"
ENV LD_LIBRARY_PATH="/app/build/native"

EXPOSE 8080
HEALTHCHECK --interval=10s --timeout=3s --start-period=10s --retries=5 \
    CMD curl --fail --silent "http://127.0.0.1:${AITHER_SERVICE_PORT}/healthz" || exit 1

ENTRYPOINT ["lua", "scripts/aither-service.lua"]
