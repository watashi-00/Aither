import { existsSync } from "node:fs";
import { createRequire } from "node:module";
import path from "node:path";
import { fileURLToPath } from "node:url";

const require = createRequire(import.meta.url);
const packageRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const repositoryRoot = path.resolve(packageRoot, "../..");

export class NapiAdapter {
  #native;
  #options;

  constructor(options = {}) {
    this.#options = { ...options };
    this.#native = loadNativeAddon(options.nativeAddonPath);
  }

  create(hostConfiguration) {
    const { bootstrapPath, luaPath, luaCPath } = runtimePaths(this.#options);
    return this.#native.create({
      bootstrapPath,
      luaPath,
      luaCPath,
      hostConfiguration
    });
  }

  invoke(handle, method, args) {
    return this.#native.invoke(handle, method, args);
  }

  close(handle) {
    return this.#native.destroy(handle);
  }

  createCancellationToken(handle) {
    return this.#native.createCancellationToken(handle);
  }

  registerCancellationToken(handle, token) {
    this.#native.registerCancellationToken(handle, token.id, token);
  }

  unregisterCancellationToken(handle, token) {
    this.#native.unregisterCancellationToken(handle, token.id, token);
  }

  cancelCancellationToken(token) {
    this.#native.cancelCancellationToken(token);
  }

  destroyCancellationToken(token) {
    this.#native.destroyCancellationToken(token);
  }
}

function loadNativeAddon(configuredPath) {
  const candidates = [
    configuredPath,
    process.env.AITHER_NODE_ADDON,
    path.join(repositoryRoot, "build", "native", "aither_napi.node")
  ].filter(Boolean);
  const addonPath = candidates.find((candidate) => existsSync(candidate));
  if (!addonPath) {
    throw new Error(
      "Aither Node native addon is missing. Build it with `npm run build:native` "
        + "or set AITHER_NODE_ADDON."
    );
  }
  try {
    return require(addonPath);
  } catch (error) {
    throw new Error(`Could not load Aither Node native addon at ${addonPath}`, {
      cause: error
    });
  }
}

function runtimePaths(options) {
  const extension = process.platform === "win32" ? ".dll" : ".so";
  const source = options.runtimeSourcePath ?? path.join(repositoryRoot, "src");
  const native = options.luaNativePath ?? path.join(repositoryRoot, "build", "native", "lua");
  return {
    bootstrapPath: options.bootstrapPath
      ?? path.join(source, "aither", "host", "bootstrap.lua"),
    luaPath: options.luaPath
      ?? `${path.join(source, "?.lua")};${path.join(source, "?", "init.lua")}`,
    luaCPath: options.luaCPath
      ?? path.join(native, `?${extension}`)
  };
}
