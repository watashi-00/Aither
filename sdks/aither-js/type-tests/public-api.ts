import {
  AitherRuntime,
  createRuntime,
  fakeProvider,
  replayProvider,
  type ChatMessage,
  type RuntimeAdapter
} from "@aither-runtime/sdk-js";

const adapter: RuntimeAdapter<{ id: number }> = {
  create: async () => ({ id: 1 }),
  invoke: async (_handle, method, args) => ({ method, args }),
  close: async () => {}
};

const messages: ChatMessage[] = [
  { role: "user", content: "Hello" }
];

async function verifyPublicTypes() {
  const runtime = await createRuntime(
    {
      chat: {
        provider: "openai_compatible",
        model: "fake",
        base_url: "http://127.0.0.1:1234/v1",
        api_key: "test-key"
      },
      embedding: { provider: "test", model: "fake" },
      vector_store: { provider: "memory" }
    },
    { adapter }
  );
  await runtime.indexDocuments(
    [{ id: "doc-1", text: "hello", metadata: { tenant: "acme" } }],
    { chunking: { max_chars: 100, overlap_chars: 10 } }
  );
  await runtime.retrieve("hello", { limit: 3, filter: { tenant: "acme" } });
  const explicitCoreRuntime = await AitherRuntime.create(
    { embedding: { provider: "test", model: "fake" } },
    { adapter }
  );
  const fakeRuntime = await createRuntime(
    {
      chat: fakeProvider([
        { content: "", tool_calls: [{ name: "get_time", arguments: { zone: "UTC" } }] },
        { deltas: ["12:", "00"], content: "12:00" },
        { error: { message: "rate limited", status: 429, retryable: true } }
      ])
    },
    { adapter }
  );
  const replayRuntime = await createRuntime(
    { chat: replayProvider("tests/fixtures/recorded/support-chat.json") },
    { adapter }
  );
  await fakeRuntime.close();
  await replayRuntime.close();
  const response = await runtime.chat(messages);
  const stream = await runtime.chatStream(messages, {}, {
    signal: AbortSignal.timeout(1000)
  });
  await stream.cancel();
  const agentResult = await runtime.runAgent(messages, {
    maxSteps: 4,
    maxToolCalls: 6,
    approval: {
      tools: ["refund_order"],
      timeoutMs: 1000,
      handler: async (request) => request.name === "refund_order"
    },
    toolRetries: { get_order: 1 },
    onEvent: (event) => void event.type
  });
  const agentStream = await runtime.agentStream(messages, { maxSteps: 2 });
  for await (const event of agentStream) {
    void event.type;
  }
  void agentResult.stopReason;
  await runtime.close();
  await explicitCoreRuntime.close();
  return response.model;
}

void verifyPublicTypes;
