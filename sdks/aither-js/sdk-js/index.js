import { AitherRuntime } from "./core/runtime.js";
import { NapiAdapter } from "../bridge/napi/index.js";

export {
  AitherError,
  Aitheron,
  AitherRuntime,
  AgentStream,
  ChatStream,
  contentParts,
  fakeProvider,
  generateExtensionTypes,
  replayProvider,
  textContent
} from "./core/index.js";
export { NapiAdapter } from "../bridge/napi/index.js";

export async function createRuntime(hostConfiguration, options = {}) {
  const { adapter, tools, onEvent, ...nodeOptions } = options;
  return AitherRuntime.create(hostConfiguration, {
    adapter: adapter ?? new NapiAdapter(nodeOptions),
    tools,
    onEvent
  });
}
