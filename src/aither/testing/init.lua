--- First-party testing tooling: deterministic fake provider, conversation
--- record/replay, and a property-based eval harness. See docs/testing.md.
return {
    FakeChat = require("aither.providers.fake.chat"),
    FakeEmbeddings = require("aither.providers.fake.embeddings"),
    Fixture = require("aither.providers.fake.fixture"),
    Recorder = require("aither.testing.recorder"),
    Eval = require("aither.testing.eval")
}
