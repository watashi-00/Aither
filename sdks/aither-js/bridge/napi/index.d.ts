import type {
  RuntimeAdapter,
  RuntimeHostConfiguration
} from "../../sdk-ts/core.js";

export interface NapiAdapterOptions {
  nativeAddonPath?: string;
  bootstrapPath?: string;
  luaPath?: string;
  luaCPath?: string;
  runtimeSourcePath?: string;
  luaNativePath?: string;
}

export class NapiAdapter implements RuntimeAdapter<object, object> {
  constructor(options?: NapiAdapterOptions);
  create(configuration: RuntimeHostConfiguration): object;
  invoke(handle: object, method: string, args: unknown[]): Promise<unknown>;
  close(handle: object): Promise<void>;
  createCancellationToken(handle: object): object;
  registerCancellationToken(handle: object, token: object): void;
  unregisterCancellationToken(handle: object, token: object): void;
  cancelCancellationToken(token: object): void;
  destroyCancellationToken(token: object): void;
}
