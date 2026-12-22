local JSON = require("aither.codecs.json")
local ProviderChatStream = require("aither.providers.commons.chat_stream")
local ProviderError = require("aither.providers.commons.provider_error")
local ChatResponse = require("aither.providers.openai_compatible.chat_response")

local ChatStream = {}

local PROVIDER = "OpenAI-compatible"

-- JSON null decodes to a sentinel table; compatible servers send explicit
-- nulls for finish_reason, usage, content, and error on intermediate
-- chunks, and those mean "absent", not "invalid".
local function present(value)
    return value ~= nil and value ~= JSON.null
end

-- Tool call deltas arrive fragmented: the first delta for an index
-- carries id and function.name, later deltas append argument text.
-- Assemble per index and only decode arguments once the stream ends.
local function apply_tool_call_delta(self, delta_call)
    if type(delta_call) ~= "table"
        or type(delta_call.index) ~= "number"
        or delta_call.index < 0
        or delta_call.index % 1 ~= 0 then
        error(PROVIDER .. " API returned an invalid tool call delta", 2)
    end
    local slot = self.tool_slots[delta_call.index]
    if slot == nil then
        slot = { arguments = {} }
        self.tool_slots[delta_call.index] = slot
        self.tool_order[#self.tool_order + 1] = delta_call.index
    end
    if delta_call.id ~= nil then
        if type(delta_call.id) ~= "string" or delta_call.id == "" then
            error(PROVIDER .. " API returned an invalid tool call id", 2)
        end
        slot.id = delta_call.id
    end
    if delta_call.type ~= nil and delta_call.type ~= "function" then
        error(PROVIDER .. " API returned an unsupported tool call type", 2)
    end
    local fn = delta_call["function"]
    if fn ~= nil then
        if type(fn) ~= "table" then
            error(PROVIDER .. " API returned an invalid tool call delta", 2)
        end
        if fn.name ~= nil then
            if type(fn.name) ~= "string" then
                error(PROVIDER .. " API returned an invalid tool call name", 2)
            end
            slot.name = (slot.name or "") .. fn.name
        end
        if fn.arguments ~= nil then
            if type(fn.arguments) ~= "string" then
                error(PROVIDER .. " API returned invalid tool call arguments", 2)
            end
            slot.arguments[#slot.arguments + 1] = fn.arguments
        end
    end
end

local function assembled_tool_calls(self)
    if #self.tool_order == 0 then
        return nil
    end
    local indices = {}
    for _, index in ipairs(self.tool_order) do
        indices[#indices + 1] = index
    end
    table.sort(indices)
    local tool_calls = {}
    for position, index in ipairs(indices) do
        local slot = self.tool_slots[index]
        if slot.id == nil or slot.id == ""
            or slot.name == nil or slot.name == "" then
            error(PROVIDER .. " API stream ended with an incomplete tool call", 2)
        end
        local raw = table.concat(slot.arguments)
        local arguments = {}
        if raw ~= "" then
            local ok, decoded = pcall(JSON.decode, raw)
            if not ok or type(decoded) ~= "table" then
                error(PROVIDER .. " API returned invalid tool call arguments", 2)
            end
            arguments = decoded
        end
        tool_calls[position] = {
            id = slot.id,
            name = slot.name,
            arguments = arguments
        }
    end
    return tool_calls
end

local function completed_event(self)
    return {
        type = "completed",
        response = ChatResponse.from_parts({
            model = self.stream_model,
            content = table.concat(self.content_parts),
            reasoning = #self.reasoning_parts > 0
                and table.concat(self.reasoning_parts) or nil,
            tool_calls = assembled_tool_calls(self),
            finish_reason = self.finish_reason,
            usage = self.usage
        }, self.model)
    }
end

local function read_event(self)
    if self.pending_event then
        local pending = self.pending_event
        self.pending_event = nil
        return pending
    end
    while true do
        local event = self.events:next()
        if event == nil then
            -- Some compatible servers close without [DONE]; a finish
            -- reason already seen is a complete stream, otherwise the
            -- stream was truncated.
            if self.finish_reason ~= nil then
                return completed_event(self)
            end
            error(PROVIDER .. " chat stream ended before completion", 2)
        end
        if event.data == "[DONE]" then
            return completed_event(self)
        end
        local ok, decoded = pcall(JSON.decode, event.data)
        if not ok or type(decoded) ~= "table" then
            error(PROVIDER .. " API returned an invalid streaming event", 2)
        end
        if present(decoded.error) or event.type == "error" then
            local detail = ProviderChatStream.error_message(decoded)
            error(ProviderError.new(
                PROVIDER,
                PROVIDER .. " API streaming error"
                    .. (detail and ": " .. detail or "")
            ), 2)
        end
        if type(decoded.model) == "string" then
            self.stream_model = decoded.model
        end
        if present(decoded.usage) then
            self.usage = decoded.usage
        end
        if present(decoded.choices) and type(decoded.choices) ~= "table" then
            error(PROVIDER .. " API returned invalid streaming choices", 2)
        end
        local choice = type(decoded.choices) == "table"
            and present(decoded.choices[1]) and decoded.choices[1] or nil
        if choice ~= nil then
            if type(choice) ~= "table" then
                error(PROVIDER .. " API returned an invalid streaming choice", 2)
            end
            if present(choice.finish_reason) then
                if type(choice.finish_reason) ~= "string" then
                    error(PROVIDER .. " API returned an invalid finish reason", 2)
                end
                self.finish_reason = choice.finish_reason
            end
            local delta = choice.delta
            if present(delta) then
                if type(delta) ~= "table" then
                    error(PROVIDER .. " API returned an invalid streaming delta", 2)
                end
                if present(delta.tool_calls) then
                    if type(delta.tool_calls) ~= "table" then
                        error(PROVIDER .. " API returned invalid tool call deltas", 2)
                    end
                    for _, delta_call in ipairs(delta.tool_calls) do
                        apply_tool_call_delta(self, delta_call)
                    end
                end
                -- One chunk may carry reasoning and visible text;
                -- reasoning is emitted first and the text delta is
                -- queued, never dropped.
                local events = {}
                local reasoning_delta = delta.reasoning_content
                if not present(reasoning_delta) then
                    reasoning_delta = delta.reasoning
                end
                if present(reasoning_delta) then
                    if type(reasoning_delta) ~= "string" then
                        error(
                            PROVIDER
                                .. " API returned invalid reasoning content",
                            2)
                    end
                    if reasoning_delta ~= "" then
                        self.reasoning_parts[#self.reasoning_parts + 1] =
                            reasoning_delta
                        events[#events + 1] = {
                            type = "reasoning_delta",
                            content = reasoning_delta
                        }
                    end
                end
                if present(delta.content) then
                    if type(delta.content) ~= "string" then
                        error(PROVIDER .. " API returned non-text streaming content", 2)
                    end
                    if delta.content ~= "" then
                        self.content_parts[#self.content_parts + 1] = delta.content
                        events[#events + 1] =
                            { type = "delta", content = delta.content }
                    end
                end
                if #events > 0 then
                    self.pending_event = events[2]
                    return events[1]
                end
            end
        end
    end
end

function ChatStream.new(response, model)
    return ProviderChatStream.new_sse(
        response,
        model,
        read_event,
        {
            content_parts = {},
            reasoning_parts = {},
            tool_slots = {},
            tool_order = {}
        },
        PROVIDER
    )
end

return ChatStream
