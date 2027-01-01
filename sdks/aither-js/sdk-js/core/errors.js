/**
 * Closed registry of stable error codes crossing the SDK public
 * boundary, mirroring the Java AitherErrorCode registry code for
 * code. Wire names never change in 1.x. A code this SDK version does
 * not know resolves to "unknown" and the original string stays
 * available as rawCode, so a newer Runtime degrades to a documented
 * category instead of a secondary failure.
 */
export const AITHER_ERROR_CODES = Object.freeze({
  invalid_input: { category: "invalid_input", retryable: false },
  invalid_agent_options: { category: "invalid_input", retryable: false },
  unsupported_content: { category: "invalid_input", retryable: false },
  invalid_content: { category: "invalid_input", retryable: false },
  invalid_structured_output: { category: "invalid_input", retryable: false },
  invalid_configuration: { category: "configuration", retryable: false },
  provider_factory_invalid_entry: { category: "configuration", retryable: false },
  registry_duplicate: { category: "configuration", retryable: false },
  registry_frozen: { category: "configuration", retryable: false },
  registry_invalid_entry: { category: "configuration", retryable: false },
  registry_invalid_name: { category: "configuration", retryable: false },
  registry_unknown: { category: "configuration", retryable: false },
  runtime_not_started: { category: "lifecycle", retryable: false },
  runtime_closed: { category: "lifecycle", retryable: false },
  runtime_already_started: { category: "lifecycle", retryable: false },
  busy: { category: "lifecycle", retryable: true },
  provider_connection_failed: { category: "provider_connection", retryable: true },
  provider_auth_failed: { category: "provider_auth", retryable: false },
  rate_limited: { category: "provider_rate_limit", retryable: true },
  provider_error: { category: "provider", retryable: true },
  provider_unavailable: { category: "provider", retryable: true },
  upstream_error: { category: "provider", retryable: true },
  circuit_open: { category: "provider", retryable: true },
  usage_unavailable: { category: "provider", retryable: false },
  timeout: { category: "timeout", retryable: true },
  request_timeout: { category: "timeout", retryable: true },
  deadline_exceeded: { category: "timeout", retryable: false },
  tool_timeout: { category: "timeout", retryable: true },
  approval_timeout: { category: "timeout", retryable: false },
  cancelled: { category: "cancellation", retryable: false },
  tool_failed: { category: "tool", retryable: false },
  tool_not_available: { category: "tool", retryable: false },
  invalid_tool_result: { category: "tool", retryable: false },
  host_tool_requires_stream: { category: "tool", retryable: false },
  invalid_host_tool_result: { category: "tool", retryable: false },
  host_tool_call_id_mismatch: { category: "tool", retryable: false },
  host_tool_result_required: { category: "tool", retryable: false },
  invalid_tool_approval: { category: "tool", retryable: false },
  approval_denied: { category: "tool", retryable: false },
  approval_handler_error: { category: "tool", retryable: false },
  tool_approval_required: { category: "tool", retryable: false },
  tool_approval_call_id_mismatch: { category: "tool", retryable: false },
  max_steps_exceeded: { category: "tool", retryable: false },
  tool_budget_exhausted: { category: "tool", retryable: false },
  token_budget_exhausted: { category: "tool", retryable: false },
  limit_exceeded: { category: "tool", retryable: false },
  hook_failed: { category: "tool", retryable: false },
  hook_aborted: { category: "tool", retryable: false },
  persistence_failed: { category: "persistence", retryable: true },
  store_unavailable: { category: "persistence", retryable: true },
  persistence_pending: { category: "persistence", retryable: true },
  capacity_exceeded: { category: "persistence", retryable: false },
  vector_store_capacity_exceeded: { category: "persistence", retryable: false },
  not_found: { category: "persistence", retryable: false },
  retrieval_error: { category: "retrieval", retryable: true },
  dimension_mismatch: { category: "retrieval", retryable: false },
  vector_dimension_mismatch: { category: "retrieval", retryable: false },
  chunking_unsupported: { category: "retrieval", retryable: false },
  prune_unsupported: { category: "retrieval", retryable: false },
  target_conflict: { category: "retrieval", retryable: false },
  extension_error: { category: "extension", retryable: false },
  extension_declaration_mismatch: { category: "extension", retryable: false },
  invalid_request: { category: "service", retryable: false },
  chat_not_configured: { category: "service", retryable: false },
  content_too_large: { category: "service", retryable: false },
  headers_too_large: { category: "service", retryable: false },
  request_too_large: { category: "service", retryable: false },
  invalid_host: { category: "service", retryable: false },
  invalid_response_format: { category: "service", retryable: false },
  structured_output_unsupported: { category: "service", retryable: false },
  tool_definitions_unsupported: { category: "service", retryable: false },
  tools_unsupported: { category: "service", retryable: false },
  host_tool_unsupported: { category: "service", retryable: false },
  unsupported_agent_option: { category: "service", retryable: false },
  metadata_filter_unsupported: { category: "service", retryable: false },
  min_score_unsupported: { category: "service", retryable: false },
  method_not_allowed: { category: "service", retryable: false },
  unsupported_media_type: { category: "service", retryable: false },
  unauthorized: { category: "service", retryable: false },
  insufficient_scope: { category: "service", retryable: false },
  service_busy: { category: "service", retryable: true },
  not_ready: { category: "service", retryable: true },
  readiness_unavailable: { category: "service", retryable: true },
  service_unavailable: { category: "service", retryable: true },
  service_error: { category: "service", retryable: true },
  invalid_runtime_response: { category: "internal", retryable: false },
  internal_error: { category: "internal", retryable: false },
  unknown: { category: "unknown", retryable: false },
});

// Runtime error kinds that predate the registry resolve to the
// canonical code for the same failure, raw code preserved.
const errorCodeAliases = new Map([
  ["transport", "provider_connection_failed"],
  ["upstream_http", "upstream_error"],
  ["provider", "provider_error"],
  ["runtime_error", "internal_error"],
  ["RUNTIME_ERROR", "internal_error"],
  ["LUA_ERROR", "unknown"],
  ["vector_store", "retrieval_error"],
  ["invalid_arguments", "invalid_input"],
  ["http_error", "service_error"]
]);

/** Resolves a wire code to its registered code; never throws. */
export function resolveErrorCode(rawCode) {
  if (typeof rawCode === "string"
      && Object.hasOwn(AITHER_ERROR_CODES, rawCode)) {
    return rawCode;
  }
  return errorCodeAliases.get(rawCode) ?? "unknown";
}

export class AitherError extends Error {
  constructor(message, code = "internal_error", options = {}) {
    super(message, options);
    this.name = "AitherError";
    this.rawCode = typeof code === "string" && code ? code : "unknown";
    this.code = resolveErrorCode(this.rawCode);
    const registered = AITHER_ERROR_CODES[this.code];
    this.category = registered.category;
    this.retryable = registered.retryable;
  }
}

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

// Lua raises coded errors as "code: detail". The Shim prefixes the
// internal method name ("chat: transport: connection failed"), the
// native layer prefixes the boundary operation ("Aither invoke
// failed: chat: ..."), and the interpreter can prefix the raise
// site ("path/to/file.lua:123: code: detail"). The SDK boundary
// keeps the code and the detail and drops every internal prefix,
// exactly like the Java AitherException.fromRuntimeMessage, so the
// same failure carries the same code, category, retryable flag,
// and clean message on both SDKs. Hosts never identify an error by
// matching message text.
const boundaryPrefix = /^Aither (?:invoke|create) failed: ([\s\S]*)$/;
const pathPrefix = /^[^:\s]+\.lua:\d+: ([\s\S]*)$/;
const codeToken = /^[a-z][a-z0-9_]*$/;

function parseRuntimeMessage(message) {
  let text = message;
  text = boundaryPrefix.exec(text)?.[1] ?? text;
  text = pathPrefix.exec(text)?.[1] ?? text;
  const parts = text.split(": ");
  if (parts.length >= 2 && codeToken.test(parts[0])) {
    if (resolveErrorCode(parts[0]) !== "unknown"
        || Object.hasOwn(AITHER_ERROR_CODES, parts[0])) {
      return { code: parts[0], message: parts.slice(1).join(": ") };
    }
    if (parts.length >= 3 && codeToken.test(parts[1])) {
      // "method: code: detail": the first token is the internal
      // Shim method, the second is the code, known or from a
      // newer Runtime.
      return { code: parts[1], message: parts.slice(2).join(": ") };
    }
    // One unknown code-shaped token is the internal Shim method
    // prefix of an uncoded Lua error, not a code.
    return {
      code: "internal_error",
      message: parts.slice(1).join(": ")
    };
  }
  return { code: "internal_error", message: text };
}

export function normalizeError(error, endpoints = []) {
  if (error instanceof AitherError) {
    return error;
  }
  const rawMessage = error instanceof Error
    ? error.message : String(error);
  let code = error !== null && typeof error === "object"
      && typeof error.code === "string" && error.code
    ? error.code
    : "internal_error";
  let message = rawMessage;
  if (code === "LUA_ERROR" || code === "RUNTIME_ERROR") {
    const parsed = parseRuntimeMessage(rawMessage);
    code = parsed.code;
    message = parsed.message;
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
