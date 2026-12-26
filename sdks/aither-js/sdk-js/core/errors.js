export class AitherError extends Error {
  constructor(message, code = "RUNTIME_ERROR", options = {}) {
    super(message, options);
    this.name = "AitherError";
    this.code = code;
  }
}

// Structured Runtime error kinds that are a single word. The boundary
// message is "<operation>: <kind>: <message>", so these must be named
// explicitly: a generic single-word match would also catch ordinary
// message text after a colon.
const singleWordErrorKinds = new Set([
  "busy",
  "cancelled",
  "provider",
  "timeout",
  "transport"
]);

// Default provider endpoints, mirroring the bundled provider adapters.
// Only used to name the host in a connection error when the host
// configuration does not set base_url explicitly.
const defaultProviderHosts = new Map([
  ["anthropic", "api.anthropic.com"],
  ["openai", "api.openai.com"],
  ["postgres", "127.0.0.1:5432"],
  ["qdrant", "127.0.0.1:6333"]
]);

function isRecord(value) {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

function hostOf(baseUrl) {
  try {
    // URL.host drops credentials, path, and query, so a base_url that
    // embeds a secret never leaks into an error message.
    return new URL(baseUrl).host || null;
  } catch {
    return null;
  }
}

function collectProviderEndpoints(configuration, endpoints, seen) {
  if (!isRecord(configuration)
      || typeof configuration.provider !== "string"
      || configuration.provider === "") {
    return;
  }
  const provider = configuration.provider;
  let host = typeof configuration.base_url === "string"
    ? hostOf(configuration.base_url)
    : null;
  if (host === null && typeof configuration.host === "string"
      && configuration.host !== "") {
    host = Number.isSafeInteger(configuration.port)
      ? `${configuration.host}:${configuration.port}`
      : configuration.host;
  }
  if (host === null && provider === "ollama") {
    const cloud = configuration.mode === "cloud"
      || (typeof configuration.base_url === "string"
        && configuration.base_url.startsWith("https://"));
    host = cloud ? "ollama.com" : "127.0.0.1:11434";
  }
  if (host === null) {
    host = defaultProviderHosts.get(provider) ?? null;
  }
  if (host !== null) {
    const label = `${provider} at ${host}`;
    if (!seen.has(label)) {
      seen.add(label);
      endpoints.push(label);
    }
  }
  if (Array.isArray(configuration.fallbacks)) {
    for (const fallback of configuration.fallbacks) {
      collectProviderEndpoints(fallback, endpoints, seen);
    }
  }
}

/**
 * Provider endpoints named by a host configuration, as
 * "<provider> at <host>" labels. The Runtime error that crosses the
 * native boundary carries no host, so the SDK keeps these to name
 * where a failed connection was headed.
 */
export function providerEndpoints(hostConfiguration) {
  const endpoints = [];
  const seen = new Set();
  if (!isRecord(hostConfiguration)) {
    return endpoints;
  }
  for (const slot of ["chat", "embedding", "vector_store", "session_store"]) {
    collectProviderEndpoints(hostConfiguration[slot], endpoints, seen);
  }
  if (isRecord(hostConfiguration.chat_providers)) {
    for (const configuration of Object.values(
      hostConfiguration.chat_providers)) {
      collectProviderEndpoints(configuration, endpoints, seen);
    }
  }
  return endpoints;
}

function connectionGuidance(message, endpoints) {
  const normalized = message.toLowerCase();
  const isConnectionFailure = normalized.includes("connection failed")
    || normalized.includes("name resolution failed");
  if (!isConnectionFailure) {
    return "";
  }
  const target = endpoints.length === 1
    ? ` to provider ${endpoints[0]}`
    : endpoints.length > 1
      ? ` to a configured provider (${endpoints.join(", ")})`
      : " to the configured provider";
  return `. Could not connect${target}. Check that the provider is `
    + "running and reachable, and that base_url in the host "
    + "configuration points at it, then retry.";
}

export function normalizeError(error, endpoints = []) {
  if (error instanceof AitherError) {
    return error;
  }
  const message = error instanceof Error ? error.message : String(error);
  let code = error !== null && typeof error === "object"
      && typeof error.code === "string" && error.code
    ? error.code
    : "RUNTIME_ERROR";
  if (code === "LUA_ERROR") {
    // Structured runtime errors lead the boundary message with their
    // stable code, after the operation prefix: surface it as the
    // error code so hosts branch without string matching.
    const matches = [...message.matchAll(
      /: ([a-z][a-z0-9]*(?:_[a-z0-9]+)+)(?=: )/g)];
    if (matches.length > 0) {
      code = matches[matches.length - 1][1];
    } else {
      const kind = /^[^:]+: ([a-z]+): /.exec(message)?.[1];
      if (kind !== undefined && singleWordErrorKinds.has(kind)) {
        code = kind;
      }
    }
  }
  return new AitherError(
    message + connectionGuidance(message, endpoints),
    code,
    { cause: error }
  );
}

export function createAbortError(reason) {
  const error = new Error("The operation was aborted", { cause: reason });
  error.name = "AbortError";
  error.code = "ABORT_ERR";
  return error;
}
