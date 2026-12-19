local NativeTransport = require("aither.transport.native")

local function to_hex(bytes)
    return (bytes:gsub(".", function(character)
        return string.format("%02x", character:byte())
    end))
end

-- SHA-256 and MD5 known vectors.
assert(to_hex(NativeTransport.sha256("abc"))
    == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
assert(to_hex(NativeTransport.sha256(""))
    == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
assert(#NativeTransport.sha256("abc") == 32)
assert(to_hex(NativeTransport.md5("abc"))
    == "900150983cd24fb0d6963f7d28e17f72")
assert(to_hex(NativeTransport.md5(""))
    == "d41d8cd98f00b204e9800998ecf8427e")
assert(#NativeTransport.md5("abc") == 16)

-- HMAC-SHA-256 RFC 4231 test cases 1 and 2.
assert(to_hex(NativeTransport.hmac_sha256(string.rep("\11", 20), "Hi There"))
    == "b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7")
assert(to_hex(NativeTransport.hmac_sha256(
        "Jefe", "what do ya want for nothing?"))
    == "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843")
assert(#NativeTransport.hmac_sha256("key", "data") == 32)

-- PBKDF2-HMAC-SHA-256 known vectors for password "password", salt "salt".
assert(to_hex(NativeTransport.pbkdf2_sha256("password", "salt", 1, 32))
    == "120fb6cffcf8b32c43e7225256c4f837a86548c92ccc35480805987cb70be17b")
assert(to_hex(NativeTransport.pbkdf2_sha256("password", "salt", 4096, 32))
    == "c5e478d59288c841aa530db6845c4c8d962893a001ce4e11a4963873aa98134a")
assert(to_hex(NativeTransport.pbkdf2_sha256("password", "salt", 1, 16))
    == "120fb6cffcf8b32c43e7225256c4f837")

-- Random bytes: exact length and distinct outputs.
assert(#NativeTransport.random_bytes(1) == 1)
assert(#NativeTransport.random_bytes(32) == 32)
assert(NativeTransport.random_bytes(32) ~= NativeTransport.random_bytes(32))

-- Invalid arguments raise Lua errors.
assert(not pcall(NativeTransport.sha256))
assert(not pcall(NativeTransport.sha256, 123))
assert(not pcall(NativeTransport.md5, nil))
assert(not pcall(NativeTransport.hmac_sha256, "key"))
assert(not pcall(NativeTransport.hmac_sha256, "key", 123))
assert(not pcall(NativeTransport.pbkdf2_sha256, "password", "salt", 0, 32))
assert(not pcall(NativeTransport.pbkdf2_sha256, "password", "salt", -1, 32))
assert(not pcall(NativeTransport.pbkdf2_sha256,
    "password", "salt", 10000001, 32))
assert(not pcall(NativeTransport.pbkdf2_sha256, "password", "salt", 1, 0))
assert(not pcall(NativeTransport.pbkdf2_sha256, "password", "salt", 1, 1025))
assert(not pcall(NativeTransport.random_bytes, 0))
assert(not pcall(NativeTransport.random_bytes, -1))
assert(not pcall(NativeTransport.random_bytes, 65537))

-- start_tls argument validation and failed upgrade over a plain channel.
-- The successful upgrade against a TLS server is covered by the native
-- transport_tls_test; here a missing CA file must raise before any
-- handshake bytes are sent and leave the channel usable as plain TCP.
local listener = NativeTransport.listen_tcp("127.0.0.1", 0)
local port = listener:port()
local client = NativeTransport.open_tcp("127.0.0.1", port, 1000)
local accepted = listener:accept(1000, 1000)
assert(accepted, "timed out accepting the start_tls test connection")

assert(not pcall(function()
    client:start_tls("127.0.0.1", "yes", nil, 1000)
end))
assert(not pcall(function()
    client:start_tls("", true, nil, 1000)
end))
assert(not pcall(function()
    client:start_tls("127.0.0.1", true, "", 1000)
end))
assert(not pcall(function()
    client:start_tls("127.0.0.1", true, nil, 0)
end))
local upgrade_ok, upgrade_error = pcall(function()
    client:start_tls("127.0.0.1", true, "aither_missing_ca_file.pem", 1000)
end)
assert(not upgrade_ok)
assert(tostring(upgrade_error):find("start_tls failed", 1, true),
    tostring(upgrade_error))

client:send("still-plain", 1000)
assert(accepted:receive(64, 1000) == "still-plain")

accepted:close()
client:close()
listener:close()

print("native crypto tests passed")
