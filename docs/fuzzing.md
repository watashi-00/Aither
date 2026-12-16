# Fuzzing

Aither fuzzes the code paths that consume untrusted bytes with libFuzzer
harnesses under AddressSanitizer and UndefinedBehaviorSanitizer:

| Target | Code under test | Seed corpus |
| --- | --- | --- |
| `aither_fuzz_http` | HTTP/1.1 request parser (`src/aither/service/http_parser.lua`) | `tests/fuzz/corpus/http/` |
| `aither_fuzz_json` | JSON codec (`src/aither/codecs/json/init.lua`) | `tests/fuzz/corpus/json/` |
| `aither_fuzz_shim` | Shim value-tree conversion (`native/src/shim.c`) | `tests/fuzz/corpus/shim/` |

The harnesses assert resource limits, not only crash-freedom: input size,
Lua memory, VM instruction budget, HTTP header/body bounds, JSON nesting
depth (`JSON.MAX_DEPTH`, 128), and shim value depth (64) with bounded
result size. The HTTP service also bounds header count (`max_headers`,
default 100) in addition to header bytes.

## Run locally

Prerequisites: Clang with compiler-rt (libFuzzer), CMake, Ninja, and a
Lua 5.5 build. Build Lua with the same compiler, API checks, and sanitizers first,
matching CI (mixing GCC-built Lua with Clang fuzz targets fails with
incompatible ASan runtimes):

```bash
export CC=clang
export LUA_MY_CFLAGS="-fPIC -DLUA_USE_APICHECK -fsanitize=address,undefined -fno-omit-frame-pointer"
export LUA_MY_LDFLAGS="-fsanitize=address,undefined"
bash native/scripts/setup_lua_linux.sh

cmake -S native -B build/fuzzers -G Ninja \
  -DCMAKE_C_COMPILER=clang \
  -DBUILD_TESTING=ON \
  -DAITHER_BUILD_FUZZERS=ON \
  -DCMAKE_C_FLAGS="-DLUA_USE_APICHECK" \
  -DLUA_INCLUDE_DIR="$PWD/native/.deps/lua-5.5.1/include" \
  -DLUA_LIBRARIES="$PWD/native/.deps/lua-5.5.1/liblua5.5.so.0"
cmake --build build/fuzzers --target \
  aither_fuzz_http aither_fuzz_json aither_fuzz_shim

export LD_LIBRARY_PATH="$PWD/native/.deps/lua-5.5.1"
mkdir -p build/fuzz-corpus/http
cp tests/fuzz/corpus/http/* build/fuzz-corpus/http/
./build/fuzzers/aither_fuzz_http build/fuzz-corpus/http tests/fuzz/corpus/http \
  -max_total_time=60 -max_len=65536 -timeout=5 -rss_limit_mb=512
```

Swap `http` for `json` or `shim` for the other targets. Longer local runs
are welcome; CI runs each target for a bounded 20 seconds when parser,
codec, shim, harness, or corpus paths change, with the working corpus
cached between runs.

Without Clang, the same harness sources build as corpus-replay binaries
(`aither_fuzz_http_replay`, `aither_fuzz_json_replay`,
`aither_fuzz_shim_replay`) whenever `BUILD_TESTING` is on, and CTest runs
them over the committed seed corpora (`fuzz_corpus_http`,
`fuzz_corpus_json`, `fuzz_corpus_shim`). That keeps every seed exercised
under the regular sanitizer build even where libFuzzer is unavailable.

## When a target crashes

1. Reproduce with the artifact libFuzzer wrote:
   `./build/fuzzers/aither_fuzz_http <artifact>`.
2. Minimize: `./build/fuzzers/aither_fuzz_http -minimize_crash=1 <artifact>`.
3. Add the minimized input to the target's seed corpus in
   `tests/fuzz/corpus/<target>/` so replay covers it forever, and add a
   regression test in the suite that owns the behavior (HTTP parser or
   JSON codec Lua tests, or the native shim tests) asserting the fixed
   behavior, not only the absence of a crash.
4. Fix the root cause. Do not weaken a harness assertion to make a finding
   pass; if a limit itself is wrong, change the limit deliberately and
   update this document and the owning contract.
5. Re-run the target against the full corpus, then a bounded fuzz run,
   before opening the pull request.
