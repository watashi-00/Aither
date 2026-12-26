// First success with no API key and no Ollama: the scripted
// fake provider drives the same Runtime tool loop a real provider would.
// Swap `fakeProvider([...])` for a real provider configuration (for
// example `{ provider: "ollama", model: "llama3.2:latest" }`) to talk to
// a model; nothing else in this file changes.
import { pathToFileURL } from "node:url";
import { createRuntime, fakeProvider } from "@aither-runtime/sdk-js";

export async function hello() {
  const runtime = await createRuntime({
    chat: fakeProvider([
      {
        content: "",
        tool_calls: [{ name: "get_weather", arguments: { city: "Springfield" } }],
      },
      { content: "It is 18°C in Springfield.", match_contains: "18°C" },
    ]),
  }, {
    tools: [{
      name: "get_weather",
      description: "Get the current temperature for a city",
      inputSchema: {
        type: "object",
        properties: { city: { type: "string" } },
        required: ["city"],
      },
      handler: async () => "18°C",
    }],
  });

  try {
    await runtime.start();
    const response = await runtime.chat([
      { role: "user", content: "What is the weather in Springfield?" },
    ]);
    return response.message.content;
  } finally {
    await runtime.close();
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  console.log(await hello());
}
