local Errors = require("aither.errors")

local ProviderError = {}

function ProviderError.new(provider, message)
    return Errors.new("provider", {
        provider = provider,
        message = message,
        retryable = false
    })
end

return ProviderError
