local Request = {}
local Validation = require("aither.utils.validation")

function Request.parse_url(url)
    if type(url) ~= "string" or url:find("#", 1, true) then
        error("HTTP URL must be a string without a fragment", 3)
    end

    local scheme, authority, path = url:match("^(https?)://([^/?#]+)(.*)$")
    if not scheme or authority:find("@", 1, true) then
        error("HTTP URL must include a scheme and a valid host", 3)
    end

    if path == "" then
        path = "/"
    elseif path:sub(1, 1) == "?" then
        path = "/" .. path
    end
    if path:sub(1, 1) ~= "/" or path:find("[\r\n]") then
        error("HTTP URL contains an invalid request target", 3)
    end

    local host, port_text
    if authority:sub(1, 1) == "[" then
        host, port_text = authority:match("^%[([^%]]+)%]:?(%d*)$")
    else
        host, port_text = authority:match("^([^:]+):?(%d*)$")
    end
    if not host or host == "" then
        error("HTTP URL contains an invalid host", 3)
    end

    local port = port_text ~= "" and tonumber(port_text)
        or (scheme == "https" and 443 or 80)
    if not Validation.is_integer_in_range(port, 1, 65535) then
        error("HTTP URL contains an invalid port", 3)
    end

    return {
        scheme = scheme,
        authority = authority,
        host = host,
        port = port,
        path = path
    }
end

function Request.build(method, path, authority, headers, body)
    if type(method) ~= "string" or not method:match("^[A-Z]+$") then
        error("HTTP method must contain uppercase letters only", 3)
    end
    if type(body) ~= "string" then
        error("HTTP request body must be a string", 3)
    end
    if type(headers) ~= "table" then
        error("HTTP headers must be a table", 3)
    end

    local normalized_headers = {
        ["connection"] = "close",
        ["content-length"] = tostring(#body),
        ["host"] = authority
    }
    local header_names = {}
    for name, value in pairs(headers) do
        if type(name) ~= "string"
            or not name:match("^[%w%-]+$")
            or type(value) ~= "string"
            or value:find("[\r\n]") then
            error("HTTP header names and values must be valid strings", 3)
        end

        local normalized_name = name:lower()
        if normalized_name == "host"
            or normalized_name == "connection"
            or normalized_name == "content-length"
            or normalized_name == "transfer-encoding" then
            error("HTTP framing headers are managed by the protocol module", 3)
        end
        normalized_headers[normalized_name] = value
        header_names[normalized_name] = name
    end

    for name in pairs(normalized_headers) do
        if not header_names[name] then
            header_names[name] = name:gsub("^%l", string.upper)
        end
    end
    local names = {}
    for name in pairs(normalized_headers) do
        names[#names + 1] = name
    end
    table.sort(names)

    local lines = { method .. " " .. path .. " HTTP/1.1" }
    for _, name in ipairs(names) do
        lines[#lines + 1] = header_names[name] .. ": " .. normalized_headers[name]
    end
    return table.concat(lines, "\r\n") .. "\r\n\r\n" .. body
end

return Request
