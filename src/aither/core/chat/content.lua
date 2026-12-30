local Errors = require("aither.errors")
local Validation = require("aither.utils.validation")

--- Provider-neutral typed chat content.
---
--- A message `content` is either a plain string (the original text-only
--- contract, unchanged) or a dense array of typed parts:
---
---     { type = "text", text = "What is in this image?" }
---     { type = "image", media_type = "image/png", data = "<base64>" }
---     { type = "image", url = "https://example.com/cat.png" }
---     { type = "audio", media_type = "audio/wav", data = "<base64>" }
---     { type = "reasoning", text = "...", provider = "anthropic",
---       provider_state = { signature = "..." } }
---
--- Reasoning parts are assistant-only and are never user-visible text:
--- they travel in the transcript so a provider can continue a tool flow,
--- stream as distinct `reasoning_delta` events, and are excluded from
--- observability payloads, recorded fixtures, summaries, and memory
--- queries. `provider_state` is opaque state issued by one provider
--- (an Anthropic thinking signature, OpenAI encrypted reasoning, ...);
--- it is replayed only to that same provider and any other target fails
--- with `unsupported_content` instead of silently dropping it.
---
--- Image and audio parts are user-only. Audio media types are the wav
--- and mp3 family only (audio/wav, audio/x-wav, audio/mpeg, audio/mp3),
--- the formats a bundled provider can represent. Inline base64 media is
--- bounded per part; exceeding the bound fails with `content_too_large`
--- before any provider is contacted. Malformed parts fail with
--- `invalid_content`. All three are structured errors whose kind is the
--- stable code and whose message starts with that code, so hosts can
--- branch on it in every SDK.
local Content = {}

--- Maximum decoded size of one inline image or audio part (5 MiB).
Content.MAX_INLINE_BYTES = 5 * 1024 * 1024
--- Maximum typed parts in one message.
Content.MAX_PARTS = 32
--- Maximum serialized string bytes inside one `provider_state`.
Content.MAX_PROVIDER_STATE_BYTES = 64 * 1024
--- Maximum reasoning text bytes in one part.
Content.MAX_REASONING_BYTES = 256 * 1024

local PART_FIELDS = {
    text = { type = true, text = true },
    image = { type = true, media_type = true, data = true, url = true },
    audio = { type = true, media_type = true, data = true },
    reasoning = {
        type = true,
        text = true,
        provider = true,
        provider_state = true
    }
}

local IMAGE_MEDIA_TYPES = {
    ["image/png"] = true,
    ["image/jpeg"] = true,
    ["image/gif"] = true,
    ["image/webp"] = true
}

local AUDIO_MEDIA_TYPES = {
    ["audio/wav"] = true,
    ["audio/x-wav"] = true,
    ["audio/mpeg"] = true,
    ["audio/mp3"] = true
}

local function raise(code, message, fields)
    local error_fields = {
        message = code .. ": " .. message,
        retryable = false
    }
    for key, value in pairs(fields or {}) do
        error_fields[key] = value
    end
    error(Errors.new(code, error_fields), 0)
end

Content.raise = raise

--- Raise the structured unsupported-content error for a provider that
--- cannot represent a part. Providers must never drop a part silently.
---@param provider string Provider identifier, e.g. "anthropic".
---@param part_type string Content part type.
---@param detail string? Human-readable specifics.
function Content.unsupported(provider, part_type, detail)
    raise(
        "unsupported_content",
        tostring(provider) .. " does not support " .. tostring(part_type)
            .. " content" .. (detail and (" (" .. detail .. ")") or ""),
        { provider = provider, part_type = part_type }
    )
end

local function is_base64(value)
    if type(value) ~= "string" or value == "" or #value % 4 ~= 0 then
        return false
    end
    -- Padding is only valid as the final one or two characters.
    local body = value:gsub("=+$", "")
    if #value - #body > 2 then
        return false
    end
    return body:match("^[A-Za-z0-9+/]+$") ~= nil
end

local function decoded_size(base64)
    local padding = #(base64:match("=*$") or "")
    return (#base64 // 4) * 3 - padding
end

local function validate_inline_media(part, label, media_types)
    if not media_types[part.media_type] then
        raise(
            "invalid_content",
            label .. " media_type is not supported: "
                .. tostring(part.media_type),
            { part_type = part.type }
        )
    end
    if not is_base64(part.data) then
        raise(
            "invalid_content",
            label .. " data must be non-empty base64",
            { part_type = part.type }
        )
    end
    if decoded_size(part.data) > Content.MAX_INLINE_BYTES then
        raise(
            "content_too_large",
            label .. " inline data exceeds the "
                .. Content.MAX_INLINE_BYTES .. " byte limit",
            { part_type = part.type }
        )
    end
end

local SECRET_KEY_PARTS = {
    "api_key", "apikey", "authorization", "credential", "credentials",
    "password", "secret", "token"
}

local function is_secret_key(key)
    local normalized = key:lower()
    for _, part in ipairs(SECRET_KEY_PARTS) do
        if normalized == part
            or normalized:sub(1, #part + 1) == part .. "_"
            or normalized:sub(-#part - 1) == "_" .. part then
            return true
        end
    end
    return false
end

-- Provider state must stay JSON-compatible, bounded, and free of
-- credential-shaped keys so it can persist in session history safely.
local function validate_provider_state(state, label)
    local total_bytes = 0
    local function walk(value, depth, seen)
        local value_type = type(value)
        if value_type == "string" then
            total_bytes = total_bytes + #value
            if total_bytes > Content.MAX_PROVIDER_STATE_BYTES then
                raise(
                    "content_too_large",
                    label .. " provider_state exceeds the "
                        .. Content.MAX_PROVIDER_STATE_BYTES .. " byte limit",
                    { part_type = "reasoning" }
                )
            end
            return
        end
        if value_type == "number" then
            if not Validation.is_finite_number(value) then
                raise(
                    "invalid_content",
                    label .. " provider_state must be JSON-compatible",
                    { part_type = "reasoning" }
                )
            end
            return
        end
        if value_type == "boolean" then
            return
        end
        if value_type ~= "table" or depth > 8 or seen[value] then
            raise(
                "invalid_content",
                label .. " provider_state must be JSON-compatible",
                { part_type = "reasoning" }
            )
        end
        seen[value] = true
        local is_array = Validation.is_dense_array(value)
        for key, entry in pairs(value) do
            if is_array then
                if not Validation.is_positive_integer(key) then
                    raise(
                        "invalid_content",
                        label .. " provider_state must be JSON-compatible",
                        { part_type = "reasoning" }
                    )
                end
            else
                if type(key) ~= "string" or is_secret_key(key) then
                    raise(
                        "invalid_content",
                        label .. " provider_state must not carry "
                            .. "credential-shaped keys",
                        { part_type = "reasoning" }
                    )
                end
                total_bytes = total_bytes + #key
            end
            walk(entry, depth + 1, seen)
        end
        seen[value] = nil
    end
    walk(state, 0, {})
end

local function validate_part(part, role, label)
    if type(part) ~= "table" or type(part.type) ~= "string"
        or not PART_FIELDS[part.type] then
        raise(
            "invalid_content",
            label .. " must be a typed content part "
                .. "(text, image, audio, or reasoning)"
        )
    end
    for key in pairs(part) do
        if not PART_FIELDS[part.type][key] then
            raise(
                "invalid_content",
                label .. " (" .. part.type .. ") has an unsupported field: "
                    .. tostring(key),
                { part_type = part.type }
            )
        end
    end

    if part.type == "text" then
        if type(part.text) ~= "string" then
            raise(
                "invalid_content",
                label .. " text part requires a text string",
                { part_type = "text" }
            )
        end
    elseif part.type == "image" then
        if role ~= "user" then
            Content.unsupported(
                "chat", "image", "image parts are user-only")
        end
        local has_data = part.data ~= nil
        local has_url = part.url ~= nil
        if has_data == has_url then
            raise(
                "invalid_content",
                label .. " image part requires exactly one of data or url",
                { part_type = "image" }
            )
        end
        if has_data then
            validate_inline_media(part, label, IMAGE_MEDIA_TYPES)
        else
            if part.media_type ~= nil then
                raise(
                    "invalid_content",
                    label .. " image url part must not set media_type",
                    { part_type = "image" }
                )
            end
            if type(part.url) ~= "string"
                or not part.url:match("^https://[^%s]+$")
                or #part.url > 8192 then
                raise(
                    "invalid_content",
                    label .. " image url must be an https URL",
                    { part_type = "image" }
                )
            end
        end
    elseif part.type == "audio" then
        if role ~= "user" then
            Content.unsupported(
                "chat", "audio", "audio parts are user-only")
        end
        validate_inline_media(part, label, AUDIO_MEDIA_TYPES)
    elseif part.type == "reasoning" then
        if role ~= "assistant" then
            Content.unsupported(
                "chat", "reasoning", "reasoning parts are assistant-only")
        end
        if part.text ~= nil and type(part.text) ~= "string" then
            raise(
                "invalid_content",
                label .. " reasoning text must be a string",
                { part_type = "reasoning" }
            )
        end
        if part.text ~= nil and #part.text > Content.MAX_REASONING_BYTES then
            raise(
                "content_too_large",
                label .. " reasoning text exceeds the "
                    .. Content.MAX_REASONING_BYTES .. " byte limit",
                { part_type = "reasoning" }
            )
        end
        if part.provider ~= nil
            and not Validation.is_non_empty_string(part.provider) then
            raise(
                "invalid_content",
                label .. " reasoning provider must be a non-empty string",
                { part_type = "reasoning" }
            )
        end
        if part.provider_state ~= nil then
            if part.provider == nil then
                raise(
                    "invalid_content",
                    label .. " reasoning provider_state requires provider",
                    { part_type = "reasoning" }
                )
            end
            if type(part.provider_state) ~= "table" then
                raise(
                    "invalid_content",
                    label .. " reasoning provider_state must be a table",
                    { part_type = "reasoning" }
                )
            end
            validate_provider_state(part.provider_state, label)
        end
        if part.text == nil and part.provider_state == nil then
            raise(
                "invalid_content",
                label .. " reasoning part requires text or provider_state",
                { part_type = "reasoning" }
            )
        end
    end
end

--- Validate one message content value for its role.
---
--- Plain strings always pass. A dense array must be typed parts. A
--- non-array table is only valid as structured tool-result JSON.
---@param content any
---@param role string
---@param label string? Location label for error messages.
function Content.validate(content, role, label)
    label = label or "content"
    if type(content) == "string" then
        return
    end
    if type(content) ~= "table" then
        raise(
            "invalid_content",
            label .. " must be a string or an array of typed parts")
    end
    local is_dense, count = Validation.is_dense_array(content)
    if not is_dense then
        if role == "tool" then
            return
        end
        raise(
            "invalid_content",
            label .. " must be a string or an array of typed parts")
    end
    if count == 0 then
        if role == "tool" then
            return
        end
        raise(
            "invalid_content",
            label .. " must contain at least one typed part")
    end
    if count > Content.MAX_PARTS then
        raise(
            "content_too_large",
            label .. " exceeds the " .. Content.MAX_PARTS .. " part limit")
    end
    for index = 1, count do
        validate_part(
            content[index], role, label .. " part " .. index)
    end
end

--- Typed parts for a content value; plain strings become one text part.
--- Structured tool-result tables have no parts and return nil.
---@param content any
---@return table[]?
function Content.parts(content)
    if type(content) == "string" then
        return { { type = "text", text = content } }
    end
    if type(content) == "table" then
        local is_dense, count = Validation.is_dense_array(content)
        if is_dense and count > 0 then
            return content
        end
    end
    return nil
end

--- Whether the content carries any non-text part.
---@param content any
---@return boolean
function Content.has_non_text(content)
    local parts = Content.parts(content)
    if not parts then
        return false
    end
    for _, part in ipairs(parts) do
        if part.type ~= "text" then
            return true
        end
    end
    return false
end

--- User-visible text of a content value. Reasoning, image, and audio
--- parts contribute nothing, so summaries and structured-output parsing
--- never see reasoning as assistant text.
---@param content any
---@return string
function Content.text_of(content)
    if type(content) == "string" then
        return content
    end
    local parts = Content.parts(content)
    if not parts then
        return ""
    end
    local texts = {}
    for _, part in ipairs(parts) do
        if part.type == "text" and type(part.text) == "string" then
            texts[#texts + 1] = part.text
        end
    end
    return table.concat(texts)
end

--- Collapse provider response parts to the wire content value: text-only
--- responses stay a plain string exactly as before, while any non-text
--- part keeps the typed array so order and provider state survive.
---@param parts table[]
---@return string|table
function Content.collapse(parts)
    local only_text = true
    for _, part in ipairs(parts) do
        if part.type ~= "text" then
            only_text = false
            break
        end
    end
    if only_text then
        return Content.text_of(parts)
    end
    return parts
end

--- Fail explicitly when a provider cannot represent any part type in
--- the messages, using its declared `supported_content_types` set.
--- Providers that declare nothing (custom Lua providers) keep the
--- historical pass-through behavior and validate for themselves.
---@param provider table
---@param messages table[]
---@param provider_name string? Identifier for error messages.
function Content.validate_provider_support(provider, messages, provider_name)
    local supported = type(provider) == "table"
        and provider.supported_content_types or nil
    if type(supported) ~= "table" then
        return
    end
    for _, message in ipairs(messages) do
        if type(message.content) == "string" then
            -- Plain text is one text part; avoid allocating the parts
            -- table for the common text-only turn.
            if supported.text ~= true then
                Content.unsupported(
                    provider_name
                        or provider.provider_name
                        or provider.name
                        or "provider",
                    "text")
            end
        else
            local parts = Content.parts(message.content)
            if parts then
                for _, part in ipairs(parts) do
                    if supported[part.type] ~= true then
                        Content.unsupported(
                            provider_name
                                or provider.provider_name
                                or provider.name
                                or "provider",
                            part.type)
                    end
                end
            end
        end
    end
end

--- Guard replaying a reasoning part to a provider: opaque state and
--- reasoning text belong to the issuing provider only.
---@param part table Reasoning part.
---@param provider string Target provider identifier.
function Content.validate_reasoning_target(part, provider)
    if part.provider ~= provider then
        Content.unsupported(
            provider,
            "reasoning",
            "reasoning state was issued by "
                .. tostring(part.provider or "another provider")
                .. " and cannot be replayed here")
    end
end

return Content
