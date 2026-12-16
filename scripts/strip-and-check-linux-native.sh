#!/usr/bin/env bash
# Strip packaged Linux native libraries and enforce the size gates from
# the Java SDK optimization plan:
# - no .debug_info section in any packaged .so;
# - libaither_java.so must not define OpenSSL symbols (SSL_*, EVP_*,
#   BIO_*): the JNI bridge links aither_transport_cancel, not the full
#   transport, so OpenSSL belongs only in the Lua transport module;
# - report final sizes for the workflow log.
#
# Usage: strip-and-check-linux-native.sh <libaither_java.so> [more .so...]
set -euo pipefail

if [[ $# -lt 1 ]]; then
    echo "usage: $0 <libaither_java.so> [more .so...]" >&2
    exit 2
fi

java_library="$1"

for library in "$@"; do
    test -f "$library" || {
        echo "Missing Linux native library: $library" >&2
        exit 1
    }
    strip --strip-unneeded "$library"
    if readelf -S "$library" | grep -q '\.debug_info'; then
        echo "Packaged library still contains .debug_info: $library" >&2
        exit 1
    fi
done

if nm -D --defined-only "$java_library" \
    | grep -Eq ' (SSL|EVP|BIO)_[A-Za-z0-9_]+$'; then
    echo "libaither_java.so defines OpenSSL symbols:" >&2
    nm -D --defined-only "$java_library" \
        | grep -E ' (SSL|EVP|BIO)_[A-Za-z0-9_]+$' >&2
    exit 1
fi

echo "Linux native library sizes after strip:"
for library in "$@"; do
    printf '%10s  %s\n' "$(stat -c%s "$library")" "$library"
done
