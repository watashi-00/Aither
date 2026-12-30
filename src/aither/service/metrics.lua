local Metrics = {}
Metrics.__index = Metrics

local ROUTES = {
    ["/healthz"] = true,
    ["/readyz"] = true,
    ["/metrics"] = true,
    ["/v1/persistence"] = true,
    ["/v1/persistence/retry"] = true,
    ["/v1/agent/run"] = true,
    ["/v1/embeddings"] = true,
    ["/v1/documents/index"] = true,
    ["/v1/documents/delete"] = true,
    ["/v1/documents/embedding-index-status"] = true,
    ["/v1/documents/reindex"] = true,
    ["/v1/documents/prune-tombstones"] = true,
    ["/v1/retrieve"] = true,
    ["/v1/chat"] = true,
    ["/v1/chat/stream"] = true
}

local CHAT_RESULTS = {
    success = true,
    error = true,
    busy = true,
    timed_out = true,
    cancelled = true
}

function Metrics.new()
    return setmetatable({
        requests = {},
        chat_operations = {},
        in_flight = 0,
        rejected_busy_total = 0
    }, Metrics)
end

function Metrics.route_for(request)
    if type(request) == "table" and ROUTES[request.path] then
        return request.path
    end
    return "unmatched"
end

function Metrics:request_started()
    self.in_flight = self.in_flight + 1
end

function Metrics:request_finished()
    self.in_flight = self.in_flight - 1
end

function Metrics:record_request(route, status)
    local route_requests = self.requests[route]
    if not route_requests then
        route_requests = {}
        self.requests[route] = route_requests
    end
    route_requests[status] = (route_requests[status] or 0) + 1
end

function Metrics:record_busy_rejection()
    self.rejected_busy_total = self.rejected_busy_total + 1
end

function Metrics:record_chat_operation(route, result)
    if not ROUTES[route]
        or (route ~= "/v1/chat" and route ~= "/v1/chat/stream"
            and route ~= "/v1/agent/run")
        or not CHAT_RESULTS[result] then
        error("Chat operation metrics require a fixed route and result", 2)
    end
    local route_operations = self.chat_operations[route]
    if not route_operations then
        route_operations = {}
        self.chat_operations[route] = route_operations
    end
    route_operations[result] = (route_operations[result] or 0) + 1
end

function Metrics:render()
    local lines = {
        "# HELP aither_http_requests_total HTTP requests by route and status.",
        "# TYPE aither_http_requests_total counter"
    }
    local routes = {}
    for route in pairs(self.requests) do
        routes[#routes + 1] = route
    end
    table.sort(routes)
    for _, route in ipairs(routes) do
        local statuses = {}
        for status in pairs(self.requests[route]) do
            statuses[#statuses + 1] = status
        end
        table.sort(statuses)
        for _, status in ipairs(statuses) do
            lines[#lines + 1] = string.format(
                'aither_http_requests_total{route="%s",status="%d"} %d',
                route,
                status,
                self.requests[route][status]
            )
        end
    end
    lines[#lines + 1] = "# HELP aither_chat_operations_total Chat operations by route and result."
    lines[#lines + 1] = "# TYPE aither_chat_operations_total counter"
    local chat_routes = {}
    for route in pairs(self.chat_operations) do
        chat_routes[#chat_routes + 1] = route
    end
    table.sort(chat_routes)
    for _, route in ipairs(chat_routes) do
        local results = {}
        for result in pairs(self.chat_operations[route]) do
            results[#results + 1] = result
        end
        table.sort(results)
        for _, result in ipairs(results) do
            lines[#lines + 1] = string.format(
                'aither_chat_operations_total{route="%s",result="%s"} %d',
                route,
                result,
                self.chat_operations[route][result]
            )
        end
    end
    lines[#lines + 1] = "# HELP aither_http_in_flight Current active HTTP requests."
    lines[#lines + 1] = "# TYPE aither_http_in_flight gauge"
    lines[#lines + 1] = "aither_http_in_flight " .. tostring(self.in_flight)
    lines[#lines + 1] = "# HELP aither_http_rejected_busy_total Requests rejected at capacity."
    lines[#lines + 1] = "# TYPE aither_http_rejected_busy_total counter"
    lines[#lines + 1] = "aither_http_rejected_busy_total " .. tostring(self.rejected_busy_total)
    return table.concat(lines, "\n") .. "\n"
end

return Metrics
