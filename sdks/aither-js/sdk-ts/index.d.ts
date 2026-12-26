import type {
  AitherTool,
  AitherRuntime as CoreRuntime,
  ObservabilityEvent,
  RuntimeAdapter,
  RuntimeHostConfiguration
} from "./core.js";
import type { NapiAdapterOptions } from "../bridge/napi/index.js";

export * from "./core.js";
export { NapiAdapter } from "../bridge/napi/index.js";

interface CreateRuntimeBaseOptions {
  tools?: AitherTool[];
  onEvent?: (event: ObservabilityEvent) => void | Promise<void>;
}

/**
 * Native adapter options configure the built-in Node-API adapter, so
 * they cannot be combined with a supplied adapter: the combination
 * is a type error here and a TypeError at runtime, never silently
 * ignored. Pass native options to `new NapiAdapter(...)` instead and
 * supply that adapter.
 */
export type CreateRuntimeOptions<Handle = object, Token = object> =
  | (CreateRuntimeBaseOptions & NapiAdapterOptions & {
      adapter?: undefined;
    })
  | (CreateRuntimeBaseOptions & {
      adapter: RuntimeAdapter<Handle, Token>;
    } & { [Key in keyof NapiAdapterOptions]?: never });

export function createRuntime<Handle = object, Token = object>(
  hostConfiguration: RuntimeHostConfiguration,
  options?: CreateRuntimeOptions<Handle, Token>
): Promise<CoreRuntime<Handle, Token>>;
