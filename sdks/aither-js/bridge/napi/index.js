import { existsSync } from "node:fs";
import { createRequire } from "node:module";
import path from "node:path";
import { fileURLToPath } from "node:url";

const require = createRequire(import.meta.url);
const packageRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const repositoryRoot = path.resolve(packageRoot, "../..");
const platformPrebuild = path.join(
  packageRoot,
  "prebuilds",
  `${process.platform}-${process.arch}`
);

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
    path.join(platformPrebuild, "aither_napi.node"),
    path.join(repositoryRoot, "build", "native", "aither_napi.node")
  ].filter(Boolean);
  const addonPath = candidates.find((candidate) => existsSync(candidate));
  if (!addonPath) {
    throw new Error(
      "Aither Node native addon is missing. Build it with `npm run build:native` "
        + "or set AITHER_NODE_ADDON."
    );
  }
  addWindowsDllSearchDirectory(addonPath);
  try {
    return require(addonPath);
  } catch (error) {
    throw new Error(`Could not load Aither Node native addon at ${addonPath}`, {
      cause: error
    });
  }
}

function addWindowsDllSearchDirectory(addonPath) {
  if (process.platform !== "win32") {
    return;
  }

  const nativeDirectory = path.dirname(path.resolve(addonPath));
  const pathEntries = (process.env.PATH ?? "").split(path.delimiter);
  if (pathEntries.some((entry) =>
    path.resolve(entry).toLowerCase() === nativeDirectory.toLowerCase()
  )) {
    return;
  }
  process.env.PATH = [nativeDirectory, process.env.PATH].filter(Boolean).join(path.delimiter);
}

function runtimePaths(options) {
  const extension = process.platform === "win32" ? ".dll" : ".so";
  const bundledSource = path.join(packageRoot, "runtime", "src");
  const source = options.runtimeSourcePath
    ?? (existsSync(path.join(bundledSource, "aither", "host", "bootstrap.lua"))
      ? bundledSource
      : path.join(repositoryRoot, "src"));
  const bundledNative = path.join(platformPrebuild, "lua");
  const native = options.luaNativePath
    ?? (existsSync(bundledNative)
      ? bundledNative
      : path.join(repositoryRoot, "build", "native", "lua"));
  return {
    bootstrapPath: options.bootstrapPath
      ?? path.join(source, "aither", "host", "bootstrap.lua"),
    luaPath: options.luaPath
      ?? `${path.join(source, "?.lua")};${path.join(source, "?", "init.lua")}`,
    luaCPath: options.luaCPath
      ?? path.join(native, `?${extension}`)
  };
}
