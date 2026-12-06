local Metrics = {}
Metrics.__index = Metrics

local ROUTES = {
    ["/healthz"] = true,
    ["/readyz"] = true,
    ["/metrics"] = true,
    ["/v1/persistence"] = true,
    ["/v1/embeddings"] = true,
    ["/v1/documents/index"] = true,
    ["/v1/retrieve"] = true
}

function Metrics.new()
    return setmetatable({
        requests = {},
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
    lines[#lines + 1] = "# HELP aither_http_in_flight Current active HTTP requests."
    lines[#lines + 1] = "# TYPE aither_http_in_flight gauge"
    lines[#lines + 1] = "aither_http_in_flight " .. tostring(self.in_flight)
    lines[#lines + 1] = "# HELP aither_http_rejected_busy_total Requests rejected at capacity."
    lines[#lines + 1] = "# TYPE aither_http_rejected_busy_total counter"
    lines[#lines + 1] = "aither_http_rejected_busy_total " .. tostring(self.rejected_busy_total)
    return table.concat(lines, "\n") .. "\n"
end

return Metrics
