import { spawnSync } from "node:child_process";
import { existsSync } from "node:fs";
import os from "node:os";
import path from "node:path";
import { createRequire } from "node:module";
import { fileURLToPath } from "node:url";

const require = createRequire(import.meta.url);
const packageRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const repositoryRoot = path.resolve(packageRoot, "../..");
const nodeVersion = process.versions.node;

const nodeGypEntry = require.resolve("node-gyp/bin/node-gyp.js");
run(process.execPath, [nodeGypEntry, "install", `--target=${nodeVersion}`, "--ensure"]);

const nodeRoot = findNodeHeaders();
const buildEnvironment = process.platform === "win32"
  ? findVisualStudioEnvironment()
  : process.env;
const cmakeArguments = [
  "-S", path.join(repositoryRoot, "native"),
  "-B", path.join(repositoryRoot, "build", "native"),
  "-DAITHER_BUILD_NODE_API_ADDON=ON",
  `-DAITHER_NODE_INCLUDE_DIR:PATH=${path.join(nodeRoot, "include", "node")}`
];

if (process.platform === "win32") {
  const nodeLibrary = [
    path.join(nodeRoot, "Release", "node.lib"),
    path.join(nodeRoot, "node.lib"),
    path.join(nodeRoot, "x64", "node.lib")
  ].find(existsSync);
  if (!nodeLibrary) {
    throw new Error(`Could not find node.lib under ${nodeRoot}`);
  }
  cmakeArguments.push(`-DAITHER_NODE_LIBRARY:FILEPATH=${nodeLibrary}`);
}

run("cmake", cmakeArguments, buildEnvironment);
run("cmake", [
  "--build",
  path.join(repositoryRoot, "build", "native"),
  "--target",
  "aither_napi",
  "--parallel"
], buildEnvironment);

function findNodeHeaders() {
  const candidates = [
    path.resolve(process.execPath, ".."),
    process.config.variables.nodedir,
    path.join(os.homedir(), ".cache", "node-gyp", nodeVersion),
    path.join(os.homedir(), ".node-gyp", nodeVersion),
    path.join(os.homedir(), "Library", "Caches", "node-gyp", nodeVersion),
    process.env.LOCALAPPDATA
      ? path.join(process.env.LOCALAPPDATA, "node-gyp", "Cache", nodeVersion)
      : undefined,
    process.env.APPDATA
      ? path.join(process.env.APPDATA, "npm-cache", "_npx", nodeVersion)
      : undefined
  ].filter(Boolean);

  const nodeRoot = candidates.find((candidate) =>
    existsSync(path.join(candidate, "include", "node", "node_api.h"))
  );
  if (!nodeRoot) {
    throw new Error(
      `node-gyp installed Node ${nodeVersion} headers, but their location was not found.`
    );
  }
  return nodeRoot;
}

function findVisualStudioEnvironment() {
  if (process.env.INCLUDE && process.env.VSINSTALLDIR) {
    return process.env;
  }

  const programFilesX86 = process.env["ProgramFiles(x86)"] ?? "C:\\Program Files (x86)";
  const vswhere = path.join(
    programFilesX86,
    "Microsoft Visual Studio",
    "Installer",
    "vswhere.exe"
  );
  if (!existsSync(vswhere)) {
    throw new Error("Visual Studio C++ build tools are required to build the Node addon.");
  }
  const locate = spawnSync(vswhere, [
    "-latest",
    "-products", "*",
    "-requires", "Microsoft.VisualStudio.Component.VC.Tools.x86.x64",
    "-property", "installationPath"
  ], { encoding: "utf8" });
  if (locate.status !== 0 || !locate.stdout.trim()) {
    throw new Error("Could not locate Visual Studio C++ build tools.");
  }
  const developerCommand = path.join(
    locate.stdout.trim(),
    "Common7",
    "Tools",
    "VsDevCmd.bat"
  );
  const environment = spawnSync(
    process.env.ComSpec ?? "cmd.exe",
    ["/d", "/c", `call "${developerCommand}" -arch=x64 -host_arch=x64 >nul && set`],
    {
      encoding: "utf8",
      maxBuffer: 10 * 1024 * 1024,
      windowsVerbatimArguments: true
    }
  );
  if (environment.status !== 0) {
    throw new Error(
      "Could not initialize the Visual Studio C++ build environment: "
        + (environment.error?.message ?? environment.stderr.trim() ?? environment.status)
    );
  }

  const variables = { ...process.env };
  for (const line of environment.stdout.split(/\r?\n/)) {
    const separator = line.indexOf("=");
    if (separator > 0) {
      variables[line.slice(0, separator)] = line.slice(separator + 1);
    }
  }
  return variables;
}

function run(command, args, env = process.env) {
  const result = spawnSync(command, args, {
    cwd: repositoryRoot,
    stdio: "inherit",
    env
  });
  if (result.error) {
    throw result.error;
  }
  if (result.status !== 0) {
    throw new Error(`${command} exited with status ${result.status}`);
  }
}
