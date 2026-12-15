local FakeChat = require("aither.providers.fake.chat")
local Fixture = require("aither.providers.fake.fixture")
local HostBootstrap = require("aither.host.bootstrap")
local JSON = require("aither.codecs.json")
local Recorder = require("aither.testing.recorder")

local function assert_error(callback, expected)
    local ok, err = pcall(callback)
    assert(not ok, "expected an error")
    assert(tostring(err):find(expected, 1, true), tostring(err))
    return err
end

local function user(content)
    return { { role = "user", content = content } }
end

local FIXTURE_PATH = "tests/fixtures/recorded/support-chat.json"

-- The committed fixture replays byte-identical responses, deltas included.
do
    local fixture = Fixture.load(FIXTURE_PATH)
    assert(fixture.version == 1)
    assert(#fixture.exchanges == 2)

    local runtime = HostBootstrap({
        timeout = 5,
        chat = { provider = "fake", replay_path = FIXTURE_PATH }
    })
    runtime:start()
    local stream = runtime:chat_stream(user("Hello"))
    local deltas = {}
    local completed
    while true do
        local event = stream:next()
        if event == nil then
            break
        end
        if event.type == "delta" then
            deltas[#deltas + 1] = event.content
        else
            completed = event.response
        end
    end
    assert(#deltas == 2)
    assert(deltas[1] == "Hello" and deltas[2] == ", how can I help?")
    assert(JSON.encode(completed)
        == JSON.encode(fixture.exchanges[1].stream.response))

    local response = runtime:chat({
        { role = "user", content = "Hello" },
        { role = "assistant", content = "Hello, how can I help?" },
        { role = "user", content = "When does my order ship?" }
    })
    assert(JSON.encode(response)
        == JSON.encode(fixture.exchanges[2].response))
    runtime:stop()
end

-- Replay verifies requests by default and can opt out.
do
    local fake = FakeChat.new({ replay_path = FIXTURE_PATH })
    assert_error(function()
        fake:chat(user("A different prompt"), {})
    end, "does not match the recorded conversation")

    local lenient = FakeChat.new({
        replay_path = FIXTURE_PATH,
        verify_requests = false
    })
    local response = lenient:chat(user("A different prompt"), {})
    assert(response.message.content == "Hello, how can I help?")
end

-- Record then replay: responses, stream deltas, and errors round-trip,
-- with secrets redacted on record.
do
    local source = FakeChat.new({
        model = "source-model",
        script = {
            { deltas = { "Hel", "lo" }, content = "Hello" },
            {
                error = {
                    message = "upstream exploded",
                    kind = "upstream_http",
                    status = 503,
                    retryable = true
                }
            },
            { content = "after the error" }
        }
    })
    local path = os.tmpname()
    local recorder = Recorder.new(source, {
        path = path,
        provider_name = "fake",
        redact_strings = { "hunter2" }
    })

    local stream = recorder:chat_stream(user("hi hunter2"), {
        api_key = "should-not-be-recorded",
        authorization = "Bearer should-not-be-recorded",
        on_retry = function() end
    })
    while stream:next() do
    end
    assert_error(function()
        recorder:chat(user("again"), {})
    end, "upstream exploded")
    assert(recorder:chat(user("once more"), {}).message.content
        == "after the error")
    assert(recorder:exchange_count() == 3)

    local file = assert(io.open(path, "rb"))
    local recorded_bytes = file:read("*a")
    file:close()
    assert(not recorded_bytes:find("should-not-be-recorded", 1, true))
    assert(not recorded_bytes:find("hunter2", 1, true))
    assert(recorded_bytes:find("[redacted]", 1, true))
    -- Usage counters are not credentials and survive redaction.
    assert(recorded_bytes:find("prompt_tokens", 1, true))

    local fixture = Fixture.load(path)
    assert(fixture.provider == "fake")
    assert(fixture.model == "source-model")
    assert(fixture.exchanges[1].request.options.api_key == "[redacted]")
    assert(fixture.exchanges[1].request.options.on_retry == nil)

    local replay = FakeChat.new({ replay_path = path, verify_requests = false })
    local replay_stream = replay:chat_stream(user("anything"), {})
    assert(replay_stream:next().content == "Hel")
    assert(replay_stream:next().content == "lo")
    local completed = replay_stream:next()
    assert(completed.type == "completed")
    assert(JSON.encode(completed.response)
        == JSON.encode(fixture.exchanges[1].stream.response))

    local err = assert_error(function()
        replay:chat(user("anything"), {})
    end, "upstream exploded")
    assert(err.kind == "upstream_http")
    assert(err.status == 503)
    assert(err.retryable == true)
    assert(replay:chat(user("anything"), {}).message.content
        == "after the error")

    os.remove(path)
end

-- Mid-stream failures record their deltas and replay them before failing.
do
    local source = FakeChat.new({
        script = {
            {
                deltas = { "partial" },
                error = { message = "stream died", retryable = true }
            }
        }
    })
    local recorder = Recorder.new(source)
    local stream = recorder:chat_stream(user("hi"), {})
    assert(stream:next().content == "partial")
    assert_error(function()
        stream:next()
    end, "stream died")

    local replay = FakeChat.new({ replay = recorder:fixture() })
    local replay_stream = replay:chat_stream(user("hi"), {})
    assert(replay_stream:next().content == "partial")
    assert_error(function()
        replay_stream:next()
    end, "stream died")
end

-- Recording through provider configuration, as SDK hosts do.
do
    local path = os.tmpname()
    local runtime = HostBootstrap({
        timeout = 5,
        chat = {
            provider = "fake",
            script = { { content = "recorded via config" } },
            record = { path = path }
        }
    })
    runtime:start()
    assert(runtime:chat(user("hi")).message.content
        == "recorded via config")
    runtime:stop()

    local fixture = Fixture.load(path)
    assert(#fixture.exchanges == 1)
    assert(fixture.provider == "fake")
    assert(fixture.exchanges[1].response.message.content
        == "recorded via config")
    os.remove(path)

    assert_error(function()
        HostBootstrap({
            timeout = 5,
            embedding = {
                provider = "fake",
                record = { path = path }
            }
        })
    end, "record is only supported by chat providers")
end

-- Fixture validation rejects malformed recordings explicitly.
do
    local valid, message = Fixture.validate({ version = 2, exchanges = {} })
    assert(not valid and message:find("version", 1, true))
    valid, message = Fixture.validate({
        version = 1,
        exchanges = {
            { request = { messages = {} } }
        }
    })
    assert(not valid and message:find("exactly one of", 1, true))
    assert_error(function()
        Fixture.load("tests/fixtures/recorded/does-not-exist.json")
    end, "Unable to open recorded fixture")
end

print("Record/replay tests passed")
