import {
  AITHER_ERROR_CODES,
  AitherError,
  AitherRuntime,
  ChatStream,
  createRuntime,
  fakeProvider,
  generateExtensionTypes,
  replayProvider,
  resolveErrorCode,
  type AgentStopReason,
  type AitherErrorCategory,
  type AitherErrorCode,
  type ChatMessage,
  type ExtensionDeclarationDocument,
  type ExtensionFunctionDeclaration,
  type PersistenceRetryResult,
  type PersistenceStatus,
  type RuntimeAdapter
} from "@aither-runtime/sdk-js";

const adapter: RuntimeAdapter<{ id: number }> = {
  create: async () => ({ id: 1 }),
  invoke: async (_handle, method, args) => ({ method, args }),
  close: async () => {}
};

const cancelledStopReason: AgentStopReason = "cancelled";
void cancelledStopReason;

const messages: ChatMessage[] = [
  { role: "user", content: "Hello" },
  {
    role: "user",
    content: [
      { type: "text", text: "What is this?" },
      { type: "image", media_type: "image/png", data: "aGVsbG8=" },
      { type: "image", url: "https://example.com/cat.png" },
      { type: "audio", media_type: "audio/wav", data: "aGVsbG8=" }
    ]
  },
  {
    role: "assistant",
    content: [
      {
        type: "reasoning",
        text: "looking",
        provider: "anthropic",
        provider_state: { signature: "sig" }
      },
      { type: "text", text: "a cat" }
    ]
  }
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
      vector_store: { provider: "memory" },
      observability: {
        max_events: 256,
        prices: {
          currency: "USD",
          models: [{
            provider: "openai_compatible",
            model: "fake",
            prompt_per_million: 2000,
            completion_per_million: 4000
          }]
        }
      }
    },
    { adapter, onEvent: (event) => void event.trace_id }
  );
  await runtime.indexDocuments(
    [{ id: "doc-1", text: "hello", metadata: { tenant: "acme" } }],
    { chunking: { max_chars: 100, overlap_chars: 10 } }
  );
  await runtime.retrieve("hello", {
    limit: 3,
    filter: { tenant: "acme" },
    min_score: 0.5
  });
  // @ts-expect-error unknown retrieve options are rejected, not ignored
  await runtime.retrieve("hello", { limit: 3, hybrid: true });
  // @ts-expect-error the retrieve limit is required, as in the Runtime
  await runtime.retrieve("hello", {});
  // @ts-expect-error retrieve options are required, as in the Runtime
  await runtime.retrieve("hello");
  // @ts-expect-error native options cannot combine with a supplied adapter
  await createRuntime({}, { adapter, nativeAddonPath: "/tmp/aither_napi.node" });
  const controller = new AbortController();
  await runtime.embed("hello", { signal: controller.signal });
  await runtime.embedMany(["hello"], { signal: controller.signal });
  await runtime.indexDocuments(
    [{ id: "doc-2", text: "hello" }],
    {},
    { signal: controller.signal }
  );
  await runtime.deleteDocuments(["doc-2"], { signal: controller.signal });
  await runtime.retrieve(
    "hello", { limit: 1 }, { signal: controller.signal });
  await runtime.embeddingIndexStatus({}, { signal: controller.signal });
  await runtime.reindexEmbeddings({}, { signal: controller.signal });
  const embeddingStatus = await runtime.embeddingIndexStatus();
  const staleCount: number = embeddingStatus.stale;
  void staleCount;
  const reindexResult = await runtime.reindexEmbeddings({
    source: { provider: "memory" },
    delete_stale: true
  });
  const reindexedCount: number = reindexResult.reindexed;
  void reindexedCount;
  const explicitCoreRuntime = await AitherRuntime.create(
    { embedding: { provider: "test", model: "fake" } },
    { adapter }
  );
  const fakeRuntime = await createRuntime(
    {
      chat: fakeProvider([
        { content: "", tool_calls: [{ name: "get_time", arguments: { zone: "UTC" } }] },
        { deltas: ["12:", "00"], content: "12:00" },
        { reasoning: "checking", content: "12:00" },
        { reasoning_deltas: ["check", "ing"], content: "12:00" },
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
  for await (const event of stream) {
    if (event.type === "reasoning_delta") {
      const reasoning: string = event.content;
      void reasoning;
    } else if (event.type === "delta") {
      const text: string = event.content;
      void text;
    }
    break;
  }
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
  const resident = await runtime.createAitheron({
    name: "support",
    instructions: "Answer briefly.",
    sessionId: "user-42",
    contextBudget: 32000,
    compaction: { summarization: "deterministic", keepRecentTurns: 4 },
    memory: { writePolicy: "explicit", retrieveLimit: 5 }
  });
  const documentId: string = await resident.remember(
    "The customer deploys on Friday afternoons");
  void documentId;
  void resident.compaction?.summarization;
  void resident.memory?.retrieveLimit;
  const snapshot = await resident.contextUsageSnapshot();
  void snapshot.compaction?.keep_recent_turns;
  void snapshot.memory?.write_policy;
  void snapshot.compaction_stats.tokens_saved;
  void snapshot.memory_stats.retrieved;
  for (const event of snapshot.context_events) {
    if (event.type === "compaction") void event.tokens_saved;
    if (event.type === "memory_write") void event.document_id;
  }
  void snapshot.usage?.total_tokens;
  const persistenceStatuses: Record<string, PersistenceStatus> =
    await runtime.persistenceStatus();
  const sessionStatus: PersistenceStatus | undefined =
    persistenceStatuses.session_store;
  const statusLastError: string | null | undefined = sessionStatus?.last_error;
  void statusLastError;
  const minimalStatus: PersistenceStatus = { pending: 0, failed: 0, bytes: 0 };
  const nullOptionalStatus: PersistenceStatus = {
    pending: 1,
    failed: 1,
    oldest_pending_sequence: null,
    last_error: null,
    bytes: 64,
    max_bytes: null
  };
  void minimalStatus;
  void nullOptionalStatus;
  const retryResults: Record<string, PersistenceRetryResult> =
    await runtime.retryPersistence({ force: true });
  const sessionRetry: PersistenceRetryResult | undefined =
    retryResults.session_store;
  const retryAttempted: number | undefined = sessionRetry?.attempted;
  const retryLastError: string | null | undefined = sessionRetry?.last_error;
  void retryAttempted;
  void retryLastError;
  const minimalRetry: PersistenceRetryResult = {
    attempted: 0,
    delivered: 0,
    remaining: 0
  };
  void minimalRetry;
  const unsubscribe = runtime.onEvent((event) => void event.cost?.amount);
  unsubscribe();
  const drained = await runtime.pollObservabilityEvents();
  void drained.dropped;
  const usage = await runtime.usageSnapshot();
  void usage.totals.cost?.currency;
  void usage.by_provider_model[0]?.provider;
  await resident.close();
  await runtime.close();
  await explicitCoreRuntime.close();
  return response.model;
}

const extensionDeclaration: ExtensionFunctionDeclaration = {
  greet: {
    description: "Greets by name",
    params: {
      event: {
        type: "table",
        name: "EventCost",
        fields: { amount: { type: "float", optional: true } }
      },
      count: { type: "integer", min: 0, max: 10 }
    },
    returns: { type: "string", optional: true }
  }
};
const generatedTypes: string = generateExtensionTypes(
  "example.greeting",
  extensionDeclaration,
  "GreetingExtension"
);
void generatedTypes;

const declarationDocument: ExtensionDeclarationDocument = {
  name: "example.greeting",
  version: "1.0.0",
  aither_version: "0.8.0",
  compatibility: 1,
  deprecated: false,
  functions: extensionDeclaration
};
void declarationDocument.functions?.greet;

void verifyPublicTypes;

const errorCode: AitherErrorCode = resolveErrorCode("transport");
const errorCategory: AitherErrorCategory =
  AITHER_ERROR_CODES[errorCode].category;
const typedError = new AitherError("down", "rate_limited");
const retryable: boolean = typedError.retryable;
void errorCategory;
void retryable;
// @ts-expect-error error codes are a closed registry, not free strings
const invalidCode: AitherErrorCode = "transport";
// @ts-expect-error the constructor only accepts registered codes
new AitherError("down", "some_future_code");
// @ts-expect-error runtimes are created through createRuntime or create
new AitherRuntime();
// @ts-expect-error streams are created by the runtime, not directly
new ChatStream();
void invalidCode;
