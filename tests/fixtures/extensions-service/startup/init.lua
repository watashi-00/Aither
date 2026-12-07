local marker_path

return {
    initialize = function(_, config)
        marker_path = config.marker_path
        return {
            ping = function()
                return true
            end
        }
    end,
    start = function()
        local marker, open_error = io.open(marker_path, "wb")
        if not marker then
            error("could not write startup marker: " .. tostring(open_error))
        end
        local written, write_error = marker:write("started")
        local closed, close_error = marker:close()
        if not written then
            error("could not write startup marker: " .. tostring(write_error))
        end
        if not closed then
            error("could not close startup marker: " .. tostring(close_error))
        end
    end
}
