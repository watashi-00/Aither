import { existsSync } from "node:fs";
import { createRequire } from "node:module";
import path from "node:path";
import { fileURLToPath } from "node:url";

const require = createRequire(import.meta.url);
const packageRoot = path.resolve(
  path.dirname(fileURLToPath(import.meta.url)),
  "../..",
);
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
      hostConfiguration,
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

// Keep in sync with native/platforms.json (published + packages status).
// linux-arm64 ships in downloadable package artifacts, not yet in the
// published npm tarball; the loader resolves it when the bundle is present.
const supportedPlatforms = new Set(["linux-x64", "win32-x64", "linux-arm64"]);

function resolvePlatformPrebuild() {
  const platform = `${process.platform}-${process.arch}`;
  if (!supportedPlatforms.has(platform)) {
    return null;
  }

  const packageName = `@aither-runtime/sdk-js-${platform}`;

  try {
    const manifestPath = require.resolve(`${packageName}/package.json`);
    const platformPackageRoot = path.dirname(manifestPath);
    return path.join(platformPackageRoot, "prebuilds");
  } catch {
    // Development layout, then the downloadable bundle layout
    // (linux-arm64 ships as a package artifact with prebuilds/<platform>).
    const candidates = [
      path.join(packageRoot, "platforms", platform, "prebuilds"),
      path.join(packageRoot, "prebuilds", platform),
    ];
    return candidates.find((candidate) => existsSync(candidate)) ?? null;
  }
}

function loadNativeAddon(configuredPath) {
  const platform = `${process.platform}-${process.arch}`;
  const platformPrebuild = resolvePlatformPrebuild();

  if (
    !configuredPath &&
    !process.env.AITHER_NODE_ADDON &&
    !supportedPlatforms.has(platform)
  ) {
    throw new Error(
      `Aither JavaScript SDK does not support platform ${platform}. ` +
        "Supported platforms: linux-x64, win32-x64, linux-arm64. " +
        "Set AITHER_NODE_ADDON to a locally built addon to override.",
    );
  }

  const candidates = [
    configuredPath,
    process.env.AITHER_NODE_ADDON,
    platformPrebuild && path.join(platformPrebuild, "aither_napi.node"),
    path.join(repositoryRoot, "build", "native", "aither_napi.node"),
  ].filter(Boolean);

  const addonPath = candidates.find((candidate) => existsSync(candidate));

  if (!addonPath) {
    throw new Error(
      `Aither Node native addon for ${platform} is missing. ` +
        `Install the optional package @aither-runtime/sdk-js-${platform}, ` +
        "or set nativeAddonPath/AITHER_NODE_ADDON to a locally built addon.",
    );
  }

  addWindowsDllSearchDirectory(addonPath);

  try {
    return require(addonPath);
  } catch (error) {
    throw new Error(`Could not load Aither Node native addon at ${addonPath}`, {
      cause: error,
    });
  }
}

function addWindowsDllSearchDirectory(addonPath) {
  if (process.platform !== "win32") {
    return;
  }

  const nativeDirectory = path.dirname(path.resolve(addonPath));
  const pathEntries = (process.env.PATH ?? "").split(path.delimiter);

  if (
    pathEntries.some(
      (entry) =>
        path.resolve(entry).toLowerCase() === nativeDirectory.toLowerCase(),
    )
  ) {
    return;
  }

  process.env.PATH = [nativeDirectory, process.env.PATH]
    .filter(Boolean)
    .join(path.delimiter);
}

function runtimePaths(options) {
  const extension = process.platform === "win32" ? ".dll" : ".so";
  const bundledSource = path.join(packageRoot, "runtime", "src");

  const source =
    options.runtimeSourcePath ??
    (existsSync(path.join(bundledSource, "aither", "host", "bootstrap.lua"))
      ? bundledSource
      : path.join(repositoryRoot, "src"));

  const platformPrebuild = resolvePlatformPrebuild();
  const bundledNative = platformPrebuild
    ? path.join(platformPrebuild, "lua")
    : null;

  const native =
    options.luaNativePath ??
    (bundledNative && existsSync(bundledNative)
      ? bundledNative
      : path.join(repositoryRoot, "build", "native", "lua"));

  return {
    bootstrapPath:
      options.bootstrapPath ??
      path.join(source, "aither", "host", "bootstrap.lua"),
    luaPath:
      options.luaPath ??
      `${path.join(source, "?.lua")};${path.join(source, "?", "init.lua")}`,
    luaCPath: options.luaCPath ?? path.join(native, `?${extension}`),
  };
}
