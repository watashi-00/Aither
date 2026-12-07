local JSON = require("aither.codecs.json")
local Schema = require("aither.schema")
local Validation = require("aither.utils.validation")

local is_dense, length = Validation.is_dense_array({ "first", "second" })
assert(is_dense and length == 2)
assert(not Validation.is_dense_array({ [1] = "first", [3] = "third" }))
assert(not Validation.is_dense_array({ key = "value" }))
local is_empty_dense, empty_length = Validation.is_dense_array({})
assert(is_empty_dense and empty_length == 0)

local schema = {
    type = "object",
    properties = {
        answer = { type = "string", enum = { "yes", "no" } },
        confidence = {
            type = "number",
            minimum = 0,
            maximum = 1
        },
        tags = {
            type = "array",
            items = { type = "string" }
        }
    },
    required = { "answer", "confidence" },
    additionalProperties = false
}

assert(Schema.validate(schema))
assert(Schema.matches({
    answer = "yes",
    confidence = 0.75,
    tags = JSON.array({ "safe", "useful" })
}, schema))
assert(not Schema.matches({
    answer = "maybe",
    confidence = 0.75
}, schema))
assert(not Schema.matches({
    answer = "yes",
    confidence = -0.1
}, schema))
assert(not Schema.matches({
    answer = "yes",
    confidence = 0.75,
    extra = true
}, schema))
assert(not Schema.matches({
    answer = "yes",
    confidence = 0.75,
    tags = JSON.array({ "valid", 42 })
}, schema))
assert(not Schema.matches({
    answer = "yes"
}, schema))

local invalid_schema = {
    type = "object",
    properties = {
        score = { type = "integer", minimum = 2, maximum = 1 }
    }
}
local valid, err = Schema.validate(invalid_schema)
assert(not valid)
assert(err:find("must not exceed", 1, true))

print("Schema validation tests passed")
