package.path = "src/?.lua;src/?/init.lua;" .. package.path

local HTTPParser = require("aither.service.http_parser")

local function parse(input, options)
    return HTTPParser.parse_request(input, 8080, options)
end

local request = assert(parse(
    "POST /v1/chat HTTP/1.1\r\n"
        .. "Host: 127.0.0.1:8080\r\n"
        .. "Content-Type: application/json\r\n"
        .. "Content-Length: 2\r\n"
        .. "\r\n{}"
))
assert(request.method == "POST")
assert(request.path == "/v1/chat")
assert(request.headers["content-type"] == "application/json")
assert(request.body == "{}")

assert(request.query == nil)

-- A query string must not leak into the path routing and auth compare
-- against, so public probes such as /healthz?probe=1 stay public.
local health = assert(parse(
    "GET /healthz?probe=1 HTTP/1.1\r\nHost: 127.0.0.1:8080\r\n\r\n"
))
assert(health.path == "/healthz", health.path)
assert(health.query == "probe=1", tostring(health.query))

local ready = assert(parse(
    "GET /readyz? HTTP/1.1\r\nHost: 127.0.0.1:8080\r\n\r\n"
))
assert(ready.path == "/readyz" and ready.query == "")

local health_line = assert(HTTPParser.parse_request_line(
    "GET /healthz?probe=1 HTTP/1.1"
))
assert(health_line.path == "/healthz" and health_line.query == "probe=1")

local no_path, no_path_status = parse(
    "GET ?probe=1 HTTP/1.1\r\nHost: 127.0.0.1:8080\r\n\r\n"
)
assert(no_path == nil and no_path_status == 400)

local incomplete, incomplete_status = parse("GET /healthz HTTP/1.1\r\n")
assert(incomplete == nil and incomplete_status == 400)

local no_headers, no_headers_status, no_headers_code =
    parse("GET /healthz HTTP/1.1\r\n\r\n")
assert(no_headers == nil and no_headers_status == 400)
assert(no_headers_code == "invalid_host", tostring(no_headers_code))

local duplicate, duplicate_status = parse(
    "GET / HTTP/1.1\r\nHost: localhost:8080\r\nHost: localhost:8080\r\n\r\n"
)
assert(duplicate == nil and duplicate_status == 400)

local transfer, transfer_status = parse(
    "POST / HTTP/1.1\r\nHost: localhost:8080\r\n"
        .. "Transfer-Encoding: chunked\r\n\r\n0\r\n\r\n"
)
assert(transfer == nil and transfer_status == 400)

local wrong_host, wrong_host_status = parse(
    "GET / HTTP/1.1\r\nHost: example.com:8080\r\n\r\n"
)
assert(wrong_host == nil and wrong_host_status == 400)

local too_large, too_large_status = parse(
    "POST / HTTP/1.1\r\nHost: localhost:8080\r\n"
        .. "Content-Length: 999999999999999999999\r\n\r\n"
)
assert(too_large == nil and too_large_status == 413)

local control, control_status = parse(
    "GET / HTTP/1.1\r\nHost: localhost:8080\r\nX-Test: a\0b\r\n\r\n"
)
assert(control == nil and control_status == 400)

local many_headers = { "GET / HTTP/1.1", "Host: localhost:8080" }
for index = 1, 100 do
    many_headers[#many_headers + 1] = "X-Test-" .. index .. ": value"
end
local too_many, too_many_status = parse(
    table.concat(many_headers, "\r\n") .. "\r\n\r\n"
)
assert(too_many == nil and too_many_status == 431)

local head, body_buffer = HTTPParser.parse_head(
    "GET /healthz HTTP/1.1\r\nHost: [::1]:8080\r\n\r\n",
    8080
)
assert(head.method == "GET" and body_buffer == "")

print("HTTP parser tests passed")
