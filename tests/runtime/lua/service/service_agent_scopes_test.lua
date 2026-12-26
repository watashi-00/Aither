local Aither = require("aither")
local JSON = require("aither.codecs.json")
local HTTPServer = require("aither.service.http_server")
local Routes = require("aither.service.routes")
local NativeTransport = require("aither.transport.native")

-- Scripted streaming provider: multimodal echo, structured repair,
-- and one tool call before the final answer.
local provider_calls = 0
local saw_image = false
local saw_tools = false

local function message_text(message)
    if type(message.content) == "string" then
        return message.content
    end
    local texts = {}
    for _, part in ipairs(message.content) do
        if part.type == "text" then
            texts[#texts + 1] = part.text
        elseif part.type == "image" then
            saw_image = true
        end
    end
    return table.concat(texts)
end

local function stream_of(response)
    local sent_delta = false
    return {
        next = function()
            if not sent_delta
                and type(response.message.content) == "string"
                and response.message.content ~= "" then
                sent_delta = true
                return {
                    type = "delta",
                    content = type(response.message.content) == "string"
                        and response.message.content or ""
                }
            end
            return { type = "completed", response = response }
        end,
        close = function() end
    }
end

local chat_provider = {
    model = "service-agent-test-model",
    supports_worker_transport = true,
    supports_tools = true,
    supports_structured_output = true,
    supported_content_types = {
        text = true,
        image = true,
        audio = true,
        reasoning = true
    },
    service_option_allowlist = { temperature = true },
    chat = function()
        error("synchronous chat must not be used by the service")
    end,
    chat_stream = function(_, messages, options)
        provider_calls = provider_calls + 1
        local last = messages[#messages]
        local prompt = message_text(last)
        local has_tool_result = false
        for _, message in ipairs(messages) do
            if message.role == "tool" then
                has_tool_result = true
            end
        end
        if options.tools and #options.tools > 0 then
            saw_tools = true
        end
        local function reply(content, tool_calls)
            return stream_of({
                message = {
                    role = "assistant",
                    content = content,
                    tool_calls = tool_calls
                },
                model = "service-agent-test-model",
                finish_reason = tool_calls and "tool_calls" or "stop",
                usage = {
                    prompt_tokens = 2,
                    completion_tokens = 1,
                    total_tokens = 3
                }
            })
        end
        if prompt:find("previous response", 1, true) then
            return reply('{"answer":"ok"}')
        end
        if prompt:find("structured", 1, true) then
            return reply("not json")
        end
        if has_tool_result then
            return reply("tool done")
        end
        if options.tools and #options.tools > 0 then
            return reply("", JSON.array({
                {
                    id = "call-1",
                    name = "get_time",
                    arguments = { zone = "UTC" }
                }
            }))
        end
        return reply("plain answer")
    end
}

local retry_calls = 0
local runtime = Aither.new({
    timeout = 5,
    total_timeout = 5,
    tools = { allow = { "get_time" } },
    embedding_provider = {
        supports_worker_transport = true,
        embed_async = function()
            return { vector = { 1 }, model = "test-embedding" }
        end,
        embed_many_async = function(_, inputs)
            local results = {}
            for index in ipairs(inputs) do
                results[index] = { vector = { 1 }, model = "test-embedding" }
            end
            return results
        end
    },
    chat_provider = chat_provider,
    vector_store = {
        upsert = function() return true end,
        search = function() return {} end,
        status = function()
            return {
                pending = 1,
                failed = 0,
                oldest_pending_sequence = 1,
                bytes = 10,
                max_bytes = 100,
                last_error = "must-not-leak"
            }
        end,
        retry_pending = function(_, options)
            retry_calls = retry_calls + 1
            assert(options == nil or options.force == nil or options.force == true)
            return {
                attempted = 1,
                delivered = 1,
                remaining = 0,
                last_error = "must-not-leak"
            }
        end
    }
})
local tool_executions = 0
runtime:register_tool({
    name = "get_time",
    description = "Return the time",
    input_schema = {
        type = "object",
        properties = { zone = { type = "string" } }
    },
    handler = function(arguments)
        tool_executions = tool_executions + 1
        return "12:00 " .. arguments.zone
    end
})
runtime:start()
retry_calls = 0
local routes = Routes.new(runtime)

local function post(path, payload, scopes)
    return routes({
        method = "POST",
        path = path,
        body = JSON.encode(payload),
        auth_scopes = scopes
    }, {})
end

local data = { data = true }
local data_tools = { data = true, tools = true }

-- Multimodal content reaches the provider as typed parts.
local status, response = post("/v1/chat", {
    messages = JSON.array({
        {
            role = "user",
            content = JSON.array({
                { type = "text", text = "describe" },
                {
                    type = "image",
                    media_type = "image/png",
                    data = "aGVsbG8="
                }
            })
        }
    })
}, data)
assert(status == 200 and response.message.content == "plain answer")
assert(saw_image, "image part did not reach the provider")

-- Reasoning parts are refused explicitly, never dropped.
status, response = post("/v1/chat", {
    messages = JSON.array({
        {
            role = "assistant",
            content = JSON.array({
                { type = "reasoning", text = "secret", provider = "x" }
            })
        },
        { role = "user", content = "hi" }
    })
}, data)
assert(status == 400 and response.error.code == "unsupported_content")

-- Structured output repairs over streaming provider calls.
provider_calls = 0
status, response = post("/v1/chat", {
    messages = JSON.array({
        { role = "user", content = "structured please" }
    }),
    response_format = {
        type = "json_schema",
        schema = {
            type = "object",
            properties = { answer = { type = "string" } },
            required = JSON.array({ "answer" })
        }
    },
    max_repairs = 1
}, data)
assert(status == 200, JSON.encode(response))
assert(response.parsed.answer == "ok")
assert(provider_calls == 2, "repair did not call the provider again")

-- Streaming structured output refuses repairs explicitly.
status, response = post("/v1/chat/stream", {
    messages = JSON.array({
        { role = "user", content = "structured please" }
    }),
    response_format = {
        type = "json_schema",
        schema = { type = "object" }
    },
    max_repairs = 1
}, data)
assert(status == 400 and response.error.code == "invalid_request")

-- Tools are not offered unless the request names them.
saw_tools = false
tool_executions = 0
status, response = post("/v1/chat", {
    messages = JSON.array({ { role = "user", content = "time?" } })
}, data_tools)
assert(status == 200 and response.message.content == "plain answer")
assert(not saw_tools and tool_executions == 0)

-- Naming a tool without the tools scope is a 403, and the tool
-- does not execute.
status, response = post("/v1/chat", {
    messages = JSON.array({ { role = "user", content = "time?" } }),
    tools = JSON.array({ "get_time" })
}, data)
assert(status == 403 and response.error.code == "insufficient_scope")
assert(tool_executions == 0)

-- Client-defined tool definitions are refused explicitly.
status, response = post("/v1/chat", {
    messages = JSON.array({ { role = "user", content = "time?" } }),
    tools = JSON.array({
        { type = "function", ["function"] = { name = "get_time" } }
    })
}, data_tools)
assert(status == 400
    and response.error.code == "tool_definitions_unsupported")

-- Unregistered tools are refused explicitly.
status, response = post("/v1/chat", {
    messages = JSON.array({ { role = "user", content = "time?" } }),
    tools = JSON.array({ "nope" })
}, data_tools)
assert(status == 400 and response.error.code == "tool_not_available")

-- Chat with a named tool executes it and returns the final answer.
status, response = post("/v1/chat", {
    messages = JSON.array({ { role = "user", content = "time?" } }),
    tools = JSON.array({ "get_time" })
}, data_tools)
assert(status == 200 and response.message.content == "tool done")
assert(tool_executions == 1)

-- Agent run: bounded steps, tool lifecycle events, terminal result,
-- no transcript or tool result in the response.
tool_executions = 0
status, response = post("/v1/agent/run", {
    messages = JSON.array({ { role = "user", content = "time?" } }),
    tools = JSON.array({ "get_time" }),
    max_steps = 4,
    max_tool_calls = 2,
    max_total_tokens = 100
}, data_tools)
assert(status == 200, JSON.encode(response))
assert(response.stop_reason == "completed")
assert(response.steps == 2, "steps=" .. tostring(response.steps))
assert(response.tool_calls == 1)
assert(response.response.message.content == "tool done")
assert(response.usage.total_tokens == 6)
assert(#response.tool_events == 2)
assert(response.messages == nil and response.tool_messages == nil)
assert(not JSON.encode(response):find("12:00", 1, true))
assert(tool_executions == 1)

-- Agent tool budget stops before execution.
tool_executions = 0
status, response = post("/v1/agent/run", {
    messages = JSON.array({ { role = "user", content = "time?" } }),
    tools = JSON.array({ "get_time" }),
    max_tool_calls = 0
}, data_tools)
assert(status == 200 and response.stop_reason == "tool_budget_exhausted")
assert(tool_executions == 0)

-- Approval and host dispatch are explicit errors, not ignored.
status, response = post("/v1/agent/run", {
    messages = JSON.array({ { role = "user", content = "time?" } }),
    tools = JSON.array({ "get_time" }),
    approval = { tools = JSON.array({ "get_time" }) }
}, data_tools)
assert(status == 400
    and response.error.code == "unsupported_agent_option")

-- Persistence retry returns counts without provider error text.
status, response = post("/v1/persistence/retry", { force = true }, nil)
assert(status == 200)
assert(response.stores.vector_store.delivered == 1)
assert(response.stores.vector_store.remaining == 0)
assert(not JSON.encode(response):find("must-not-leak", 1, true))
assert(retry_calls == 1)
status, response = post("/v1/persistence/retry", { force = "yes" }, nil)
assert(status == 400 and response.error.code == "invalid_request")

-- Scoped tokens over real HTTP: observe cannot call data routes,
-- data cannot retry persistence, admin can, legacy token does all.
local server = HTTPServer.new(Routes.new(runtime), {
    host = "127.0.0.1",
    port = 0,
    accept_wait_ms = 5,
    request_timeout_ms = 3000,
    service_token = "legacy-full-token-0123456789abcdef0123",
    service_tokens = {
        { token = "observe-token-0123456789abcdef0123456789", scopes = { "observe" } },
        { token = "data-token-0123456789abcdef0123456789", scopes = { "data" } },
        { token = "admin-token-0123456789abcdef0123456789", scopes = { "admin" } }
    }
})
local pool = NativeTransport.new_worker_pool(1, 1, 16)
local function exchange(method, path, body, token)
    body = body or ""
    local request = method .. " " .. path .. " HTTP/1.1\r\n"
        .. "Host: 127.0.0.1:" .. server:port() .. "\r\n"
        .. (token and ("Authorization: Bearer " .. token .. "\r\n") or "")
        .. "Content-Length: " .. #body .. "\r\n"
        .. (body ~= "" and "Content-Type: application/json\r\n" or "")
        .. "\r\n" .. body
    local request_id = assert(pool:submit(
        "127.0.0.1", server:port(), request, 3000, 5000, 65536))
    local chunks = {}
    local completed = false
    local started = NativeTransport.monotonic_ms()
    while not completed
        and NativeTransport.monotonic_ms() - started < 3000 do
        server:serve_once()
        for _, event in ipairs(pool:poll()) do
            if event.id == request_id then
                if event.type == "data" then
                    chunks[#chunks + 1] = event.data
                elseif event.type == "completed" then
                    completed = true
                elseif event.type == "failed" then
                    error("request failed: " .. tostring(event.error))
                end
            end
        end
    end
    assert(completed, "timed out: " .. method .. " " .. path)
    local raw = table.concat(chunks)
    local http_status = tonumber(raw:match("^HTTP/1%.1 (%d+)"))
    local body_start = assert(raw:find("\r\n\r\n", 1, true))
    local headers = raw:sub(1, body_start - 1)
    local response_body = raw:sub(body_start + 4)
    if headers:lower():find("application/json", 1, true) then
        response_body = JSON.decode(response_body)
    end
    return http_status, response_body, headers
end

status, response = exchange("GET", "/healthz")
assert(status == 200)
status, response = exchange("GET", "/metrics", nil, "observe-token-0123456789abcdef0123456789")
assert(status == 200)
status, response = exchange(
    "POST", "/v1/chat",
    JSON.encode({
        messages = JSON.array({ { role = "user", content = "hi" } })
    }),
    "observe-token-0123456789abcdef0123456789")
assert(status == 403 and response.error.code == "insufficient_scope")
status, response = exchange(
    "POST", "/v1/persistence/retry", "{}", "data-token-0123456789abcdef0123456789")
assert(status == 403 and response.error.code == "insufficient_scope")
status, response = exchange(
    "POST", "/v1/persistence/retry", "{}", "admin-token-0123456789abcdef0123456789")
assert(status == 200)
status, response = exchange(
    "POST", "/v1/persistence/retry", "{}", "legacy-full-token-0123456789abcdef0123")
assert(status == 200)
status, response = exchange("GET", "/metrics", nil, "wrong-token-0123456789abcdef0123456789")
assert(status == 401 and response.error.code == "unauthorized")
status, response = exchange("GET", "/metrics")
assert(status == 401)

server:close()
pool:close()
runtime:stop()
print("service_agent_scopes_test ok")
