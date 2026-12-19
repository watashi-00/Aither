package.path = "src/?.lua;src/?/init.lua;" .. package.path

local Contract = require("aither.core.chat.contract")
local Validation = require("aither.utils.validation")

local passed = 0
local failed = 0

local function assert(condition, message)
    if condition then
        passed = passed + 1
    else
        failed = failed + 1
        print("FAIL: " .. tostring(message))
    end
end

local function assert_error(fn, message)
    local ok, err = pcall(fn)
    if not ok then
        passed = passed + 1
    else
        failed = failed + 1
        print("FAIL: expected error but none was raised: " .. tostring(message))
    end
end

-- Test chat_option_names
do
    local names = Contract.chat_option_names()
    assert(names.temperature == true, "temperature is a chat option name")
    assert(names.top_p == true, "top_p is a chat option name")
    assert(names.max_output_tokens == true, "max_output_tokens is a chat option name")
    assert(names.seed == true, "seed is a chat option name")
    assert(names.stop == true, "stop is a chat option name")
    assert(names.unknown == nil, "unknown is not a chat option name")
end

-- Test normalize_chat_options with nil
do
    local neutral, provider = Contract.normalize_chat_options(nil)
    assert(type(neutral) == "table", "neutral is a table when nil")
    assert(type(provider) == "table", "provider is a table when nil")
    assert(next(neutral) == nil, "neutral is empty when nil")
    assert(next(provider) == nil, "provider is empty when nil")
end

-- Test normalize_chat_options splits correctly
do
    local neutral, provider = Contract.normalize_chat_options({
        temperature = 0.7,
        top_p = 0.9,
        seed = 42,
        stop = {"\n"},
        max_output_tokens = 100,
        ["my_provider_option"] = "custom",
        options = { frequency_penalty = 0.5 }
    })
    assert(neutral.temperature == 0.7, "neutral temperature")
    assert(neutral.top_p == 0.9, "neutral top_p")
    assert(neutral.seed == 42, "neutral seed")
    assert(neutral.stop[1] == "\n", "neutral stop")
    assert(neutral.max_output_tokens == 100, "neutral max_output_tokens")
    assert(provider["my_provider_option"] == "custom", "provider my_provider_option")
    assert(provider.options.frequency_penalty == 0.5, "provider options.frequency_penalty")
    assert(neutral["my_provider_option"] == nil, "my_provider_option not in neutral")
    assert(provider.temperature == nil, "temperature not in provider")
end

-- Test normalize_chat_options errors on non-table
do
    assert_error(function()
        Contract.normalize_chat_options("not a table")
    end, "non-table options should error")
end

-- Test validate_chat_option_support
do
    local provider_ok = {
        model = "test-model",
        supported_chat_options = {
            temperature = true,
            top_p = true,
        }
    }
    -- Should not error
    local ok, err = pcall(function()
        Contract.validate_chat_option_support(provider_ok, { temperature = 0.7, top_p = 0.9 })
    end)
    assert(ok, "supported options do not error")

    local provider_missing = {
        model = "test-model",
        supported_chat_options = {
            temperature = true,
        }
    }
    assert_error(function()
        Contract.validate_chat_option_support(provider_missing, { temperature = 0.7, top_p = 0.9 })
    end, "unsupported option top_p should error")

    local provider_no_support = {
        model = "test-model",
    }
    -- Provider without supported_chat_options: skip validation (permissive).
    local ok, err = pcall(function()
        Contract.validate_chat_option_support(provider_no_support, { temperature = 0.7 })
    end)
    assert(ok, "provider without supported_chat_options should not error: " .. tostring(err))
end


-- Test provider_call_options placement: declared top-level provider options
-- (think/thinking/reasoning) survive at the top level, generation options go
-- under `options`, and nested caller values are hoisted when declared.
do
    local provider = {
        model = "test-model",
        top_level_options = { think = true, keep_alive = true }
    }
    local call = Contract.provider_call_options(provider, {
        temperature = 0,
        think = true,
        num_ctx = 4096,
        timeout = 5,
        options = { top_k = 40, keep_alive = "5m" }
    })
    assert(call.temperature == 0, "neutral option stays top level")
    assert(call.think == true, "declared think stays top level")
    assert(call.keep_alive == "5m", "nested declared option is hoisted")
    assert(call.timeout == 5, "runtime key stays top level")
    assert(call.options.num_ctx == 4096, "generation option is nested")
    assert(call.options.top_k == 40, "nested generation option stays nested")
    assert(call.options.think == nil, "think is not duplicated nested")
    assert(call.options.keep_alive == nil, "keep_alive is not duplicated")

    local explicit = Contract.provider_call_options(provider, {
        think = false,
        options = { think = true }
    })
    assert(explicit.think == false, "explicit top level wins over nested")

    local undeclared = Contract.provider_call_options({}, {
        think = true,
        options = { temperature = 0.2 }
    })
    assert(undeclared.options.think == true,
        "undeclared provider option goes to generation options")
    assert(undeclared.options.temperature == 0.2,
        "nested generation option stays nested")

    assert_error(function()
        Contract.provider_call_options(provider, { options = "nope" })
    end, "non-table generation options should error")
end

print(string.format("Results: %d passed, %d failed", passed, failed))
if failed > 0 then
    os.exit(1)
end
