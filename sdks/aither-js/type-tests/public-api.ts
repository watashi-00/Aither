import {
  AitherRuntime,
  createRuntime,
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
    { chat: { provider: "test", model: "fake" } },
    { adapter }
  );
  const explicitCoreRuntime = await AitherRuntime.create(
    { embedding: { provider: "test", model: "fake" } },
    { adapter }
  );
  const response = await runtime.chat(messages);
  const stream = await runtime.chatStream(messages, {}, {
    signal: AbortSignal.timeout(1000)
  });
  await stream.cancel();
  await runtime.close();
  await explicitCoreRuntime.close();
  return response.model;
}

void verifyPublicTypes;
