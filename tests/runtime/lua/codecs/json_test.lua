local JSON = require("aither.codecs.json")

local function assert_invalid(source, position)
    local ok, failure = pcall(JSON.decode, source)
    assert(not ok, "invalid UTF-8 was accepted")
    local expected = "JSON decode error at byte " .. position .. ": invalid UTF-8"
    assert(tostring(failure) == expected, tostring(failure))
end

assert_invalid('"\xFF"', 2) -- byte never used in UTF-8
assert_invalid('"\x80"', 2) -- lone continuation byte
assert_invalid('"\xC0\xAF"', 2) -- overlong encoding
assert_invalid('"\xED\xA0\x80"', 2) -- encoded surrogate
assert_invalid('"\xF4\x90\x80\x80"', 2) -- above U+10FFFF
assert_invalid('"ab\xE2\x82"', 4) -- truncated sequence
assert_invalid('{"\xFF":1}', 3) -- object key
assert_invalid('{}\xFF', 3) -- outside any string

local text = "a\u{E9}\u{20AC}\u{1F600}"
assert(JSON.decode('"' .. text .. '"') == text)
assert(JSON.decode('"\\u00e9\\u20ac\\ud83d\\ude00"') == "\u{E9}\u{20AC}\u{1F600}")

for _, value in ipairs({
    "\xFF",
    { content = "\xED\xA0\x80" },
    { ["\xC0\xAF"] = true },
    JSON.array({ "ok", "\xE2\x82" })
}) do
    local ok, failure = pcall(JSON.encode, value)
    assert(not ok, "invalid UTF-8 was encoded")
    assert(tostring(failure) == "JSON strings must be valid UTF-8", tostring(failure))
end
assert(JSON.decode(JSON.encode(text)) == text)

print("JSON codec tests passed")
