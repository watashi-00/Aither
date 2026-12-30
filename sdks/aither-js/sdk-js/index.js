import { AitherRuntime } from "./core/runtime.js";
import { NapiAdapter } from "../bridge/napi/index.js";

export {
  AITHER_ERROR_CODES,
  AitherError,
  Aitheron,
  AitherRuntime,
  AgentStream,
  ChatStream,
  contentParts,
  fakeProvider,
  generateExtensionTypes,
  replayProvider,
  resolveErrorCode,
  textContent
} from "./core/index.js";
export { NapiAdapter } from "../bridge/napi/index.js";

const nativeAdapterOptions = [
  "nativeAddonPath",
  "bootstrapPath",
  "luaPath",
  "luaCPath",
  "runtimeSourcePath",
  "luaNativePath"
];

export async function createRuntime(hostConfiguration, options = {}) {
  if (options === null || typeof options !== "object"
      || Array.isArray(options)) {
    throw new TypeError("createRuntime options must be an object");
  }
  const { adapter, tools, onEvent, ...nodeOptions } = options;
  for (const key of Object.keys(nodeOptions)) {
    if (!nativeAdapterOptions.includes(key)) {
      throw new TypeError(
        `Unknown createRuntime option: ${key}. Supported options: `
          + ["adapter", "tools", "onEvent", ...nativeAdapterOptions]
            .join(", "));
    }
  }
  if (adapter !== undefined && adapter !== null) {
    // A supplied adapter replaces the Node-API adapter, so native
    // options would be silently dropped. Fail naming them instead:
    // an explicit nativeAddonPath must never be ignored.
    const ignored = nativeAdapterOptions.filter(
      (key) => nodeOptions[key] !== undefined);
    if (ignored.length > 0) {
      throw new TypeError(
        `createRuntime option(s) ${ignored.join(", ")} only configure `
          + "the built-in Node-API adapter and cannot be combined with "
          + "a supplied adapter. Remove the adapter to use them, or "
          + "pass them to new NapiAdapter(...) and supply that adapter.");
    }
  }
  return AitherRuntime.create(hostConfiguration, {
    adapter: adapter ?? new NapiAdapter(nodeOptions),
    tools,
    onEvent
  });
}
