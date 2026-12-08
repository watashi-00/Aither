import type {
  AitherTool,
  AitherRuntime as CoreRuntime,
  RuntimeAdapter,
  RuntimeHostConfiguration
} from "./core.js";
import type { NapiAdapterOptions } from "../bridge/napi/index.js";

export * from "./core.js";
export { NapiAdapter } from "../bridge/napi/index.js";

export interface CreateRuntimeOptions<Handle = object, Token = object>
  extends NapiAdapterOptions {
  adapter?: RuntimeAdapter<Handle, Token>;
  tools?: AitherTool[];
}

export function createRuntime<Handle = object, Token = object>(
  hostConfiguration: RuntimeHostConfiguration,
  options?: CreateRuntimeOptions<Handle, Token>
): Promise<CoreRuntime<Handle, Token>>;
