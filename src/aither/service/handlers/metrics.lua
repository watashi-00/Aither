local MetricsHandler = {}

function MetricsHandler.new(metrics)
    if type(metrics) ~= "table" or type(metrics.render) ~= "function" then
        error("Metrics handler requires a service metrics collector", 2)
    end

    return function()
        return 200, metrics:render(), {
            ["Content-Type"] = "text/plain; version=0.0.4; charset=utf-8"
        }
    end
end

return MetricsHandler
