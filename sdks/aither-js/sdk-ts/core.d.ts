export type JsonValue =
  | null
  | boolean
  | number
  | string
  | JsonValue[]
  | { [key: string]: JsonValue };

/** Retry, circuit-breaker, and rate-limit policy for one model provider. */
export interface ProviderResilienceOptions {
  retry?: {
    /** Maximum attempts including the first (default 3, maximum 10). */
    max_attempts?: number;
    /** Initial exponential-backoff delay in seconds (default 1). */
    base_delay?: number;
    /** Backoff cap in seconds (default 30). */
    max_delay?: number;
    /** Symmetric jitter ratio from 0 to 1 (default 0.2). */
    jitter?: number;
  };
  circuit_breaker?: {
    /** Consecutive retryable failures that open the circuit (default 5). */
    failure_threshold?: number;
    /** Seconds before a half-open probe is allowed (default 30). */
    reset_timeout?: number;
    /** Concurrent half-open probes (default 1). */
    half_open_max_calls?: number;
  };
  rate_limit?: {
    /** Token refill rate; one token is charged per attempt. */
    requests_per_second: number;
    /** Token-bucket capacity (default ceil(requests_per_second)). */
    burst?: number;
  };
}

export interface ProviderConfiguration {
  provider: string;
  /** Model name for chat/embedding providers. */
  model?: string;
  /** API key for hosted providers; keep it in the host secret manager. */
  api_key?: string;
  /** Provider endpoint, e.g. an OpenAI-compatible base URL. */
  base_url?: string;
  /** Trusted Lua provider module path; cannot combine with a bundled provider. */
  module_path?: string;
  /** Vector dimensions for vector store providers that require them. */
  dimensions?: number;
  /** Collection name for vector store providers such as Qdrant. */
  collection?: string;
  /** Table name for PostgreSQL-backed providers. */
  table_name?: string;
  /**
   * Record chat exchanges to a replayable fixture file (chat providers
   * only). Secrets are redacted on record; replay with `replayProvider`.
   */
  record?: {
    path: string;
    redact_strings?: string[];
  };
  /** Per-provider attempt timeout budget in seconds (chat/embedding). */
  timeout?: number;
  /** Retry, circuit-breaker, and rate-limit policy (chat/embedding). */
  resilience?: ProviderResilienceOptions;
  /**
   * Ordered fallback providers tried after retryable failure, an open
   * circuit, or a local rate-limit rejection (chat/embedding, max 8).
   * Fallback configurations cannot declare nested fallbacks.
   */
  fallbacks?: ProviderConfiguration[];
  [option: string]: JsonValue | ProviderResilienceOptions
    | ProviderConfiguration[] | undefined;
}

/** One scripted step for the deterministic fake provider. */
export interface FakeScriptStep {
  /** Assistant content (default ""). */
  content?: string;
  /** Reasoning text returned as a reasoning part before the content. */
  reasoning?: string;
  /** Streaming reasoning deltas; derived from `reasoning` when omitted. */
  reasoning_deltas?: string[];
  /** Opaque provider state attached to the reasoning part. */
  provider_state?: Record<string, JsonValue>;
  /** Fail unless some reasoning part carries this provider-state text. */
  match_history_provider_state?: string;
  /** Tool calls for the Runtime tool loop to execute. */
  tool_calls?: Array<{
    id?: string;
    name: string;
    arguments?: Record<string, JsonValue>;
  }>;
  finish_reason?: string;
  usage?: {
    prompt_tokens?: number;
    completion_tokens?: number;
    total_tokens?: number;
  };
  /** Streaming deltas; derived from `content` when omitted. */
  deltas?: string[];
  /** Split `content` into fixed-size streaming deltas. */
  delta_size?: number;
  /** Simulated latency for this step, in milliseconds. */
  latency_ms?: number;
  /** Fail unless the last message contains this substring. */
  match_contains?: string;
  /** Fail if the last message contains this substring. */
  match_not_contains?: string;
  /** Fail unless some message in the conversation contains this substring. */
  match_history_contains?: string;
  /** Fail if any message in the conversation contains this substring. */
  match_history_not_contains?: string;
  /** Fail this attempt instead of answering. Retryable errors consume one
   * step per attempt under the shared retry policy. With `deltas`, the
   * failure surfaces mid-stream and is never retried. */
  error?: string | {
    message: string;
    kind?: string;
    status?: number;
    retryable?: boolean;
    retry_after?: number;
    provider?: string;
  };
  [option: string]: JsonValue | undefined;
}

export interface FakeProviderOptions {
  model?: string;
  /** Script exhaustion behavior (default "error"). */
  on_exhausted?: "error" | "repeat_last";
  /** Default simulated latency per call, in milliseconds. */
  latency_ms?: number;
}

/** A recorded conversation fixture, as written by the `record` option. */
export interface RecordedConversation {
  version: 1;
  kind: "aither.recorded_conversation";
  provider?: string;
  model?: string;
  exchanges: Array<{
    request: { messages: ChatMessage[]; options?: Record<string, JsonValue> };
    response?: ChatResponse;
    error?: {
      kind: string;
      message: string;
      status?: number;
      retryable?: boolean;
      retry_after?: number;
      provider?: string;
    };
    stream?: {
      deltas: string[];
      /** Reasoning delta placeholders; recorded text is redacted. */
      reasoning_deltas?: string[];
      response?: ChatResponse;
      error?: { kind: string; message: string; [field: string]: JsonValue | undefined };
    };
  }>;
}

export interface ReplayProviderOptions {
  model?: string;
  /** Verify each request against the recorded messages (default true). */
  verify_requests?: boolean;
}

/**
 * Build a `chat` provider configuration for the deterministic fake provider:
 * scripted responses, tool calls, streaming deltas, errors, and latency,
 * with zero network access. See docs/testing.md in the repository.
 */
export function fakeProvider(
  script: FakeScriptStep[],
  options?: FakeProviderOptions
): ProviderConfiguration;

/**
 * Build a `chat` provider configuration that replays a recorded
 * conversation fixture (path or parsed object) byte-identically.
 */
export function replayProvider(
  fixture: string | RecordedConversation,
  options?: ReplayProviderOptions
): ProviderConfiguration;

export interface IndexDocumentsOptions {
  chunking?: {
    /** Chunk window size, measured in bytes. */
    max_chars: number;
    overlap_chars?: number;
  };
  embedding_batch_size?: number;
}

export interface EmbeddingMigrationOptions {
  /**
   * Old VectorStore configuration to inspect or migrate from. Omit to
   * inspect or reindex the configured store in place. An outbox source
   * is rejected; drain its queue and pass the plain configuration.
   */
  source?: ProviderConfiguration;
  /** Scan page and embedding batch size (default 32). */
  batch_size?: number;
  /**
   * Expected embedding model and dimensions. Provide both as an
   * assertion the Runtime verifies against the configured embedding
   * provider before scanning or writing.
   */
  model?: string;
  dimensions?: number;
}

export interface ReindexEmbeddingsOptions extends EmbeddingMigrationOptions {
  /**
   * With `source`, delete migrated entries that are still on the old
   * model in the source after the migration succeeds. Entries already
   * on the current model in the source are left alone.
   */
  delete_stale?: boolean;
}

export interface EmbeddingIndexStatus {
  model: string;
  dimensions: number;
  total: number;
  matching: number;
  /** Entries search cannot match with the current embedding model. */
  stale: number;
  /** Tombstoned IDs recorded in the scanned store. */
  tombstones: number;
  stale_models: Array<{ model: string; dimensions: number; count: number }>;
  /** Fixed dimensions of the configured store, when it declares them. */
  store_dimensions?: number;
  target_accepts_dimensions: boolean;
}

export interface PruneTombstonesOptions {
  /**
   * Override the store retention window for this call. Zero prunes
   * every timestamped tombstone. Built-in stores also prune
   * opportunistically on writes past the configured
   * `tombstone_retention_seconds` window (default 30 days).
   */
  retention_seconds?: number;
  /** Pin the clock for this call, for tests and backfill runs. */
  now_epoch_seconds?: number;
}

export interface PruneTombstonesResult {
  /** Tombstones removed for being older than the retention window. */
  pruned: number;
  /**
   * Tombstones recorded before timestamps existed that gained a
   * deletion time instead of being dropped.
   */
  backfilled: number;
}

export interface ReindexEmbeddingsResult {
  model: string;
  dimensions: number;
  scanned: number;
  reindexed: number;
  skipped_matching: number;
  /**
   * Source entries skipped because the ID was deleted from the target
   * store, which recorded a tombstone.
   */
  skipped_tombstoned: number;
  deleted_stale: number;
}

export interface RetrieveOptions {
  /** Maximum number of results; a positive integer, always required. */
  limit: number;
  /** Metadata equality filter; every key must match. */
  filter?: Record<string, string | number | boolean>;
  /**
   * Inclusive minimum score, in the configured store's own score
   * scale (scores are not portable across stores). The store must
   * declare min-score support; retrieval fails explicitly when it
   * does not, and unknown options are rejected instead of ignored.
   */
  min_score?: number;
}

/**
 * Token counter for Aitheron context budgets: the name of a counter
 * registered in the Runtime (for example by an extension wrapping a model
 * tokenizer), or a fixed bytes-per-token ratio.
 */
export type TokenCounter = string | { bytesPerToken: number };

/**
 * History compaction policy for one Aitheron. Declaring it enables
 * compaction unless `enabled` is explicitly false; enabled compaction
 * requires `contextBudget`, because crossing that budget is the trigger.
 */
export interface AitheronCompactionConfiguration {
  /** Defaults to true when the policy is declared. */
  enabled?: boolean;
  /**
   * How compacted turns are summarized (default "provider"). "off"
   * drops older turns without adding to the summary.
   */
  summarization?: "provider" | "deterministic" | "off";
  /** Recent turns kept verbatim when compaction runs (default 4). */
  keepRecentTurns?: number;
}

/**
 * Long-term memory policy for one Aitheron, backed by the Runtime
 * VectorStore. Declaring it enables memory unless `enabled` is
 * explicitly false; enabled memory requires a stable `sessionId`, a
 * VectorStore with metadata filter support, and an embedding provider.
 * Memory is only ever written explicitly through `remember`; chat turns
 * are never remembered silently.
 */
export interface AitheronMemoryConfiguration {
  /** Defaults to true when the policy is declared. */
  enabled?: boolean;
  /**
   * "explicit" accepts `remember` writes (the default); "off" refuses
   * them while retrieval of previously written facts still works.
   */
  writePolicy?: "explicit" | "off";
  /** Maximum memory facts retrieved per turn (default 5). */
  retrieveLimit?: number;
}

/** One bounded compaction or memory event in the context usage snapshot. */
export type ContextEvent =
  | {
      type: "compaction";
      /** Effective summarization mode used for this compaction. */
      summarization: "provider" | "deterministic" | "off";
      requested_summarization: "provider" | "deterministic" | "off";
      fallback: boolean;
      fallback_error?: string | null;
      turns_compacted: number;
      tokens_before: number;
      tokens_after: number;
      tokens_saved: number;
    }
  | { type: "memory_write"; document_id: string }
  | { type: "memory_retrieval"; retrieved: number; dropped: number }
  | { type: "memory_retrieval_failed"; error: string };

export interface ContextUsageSnapshot {
  context_budget?: number | null;
  context_usage: number;
  context_usage_history: Array<Record<string, JsonValue>>;
  /** Normalized compaction configuration, absent when not declared. */
  compaction?: {
    enabled: boolean;
    summarization: "provider" | "deterministic" | "off";
    keep_recent_turns: number;
  } | null;
  /** Normalized memory configuration, absent when not declared. */
  memory?: {
    enabled: boolean;
    write_policy: "explicit" | "off";
    retrieve_limit: number;
  } | null;
  compaction_stats: {
    count: number;
    turns_compacted: number;
    tokens_before: number;
    tokens_after: number;
    tokens_saved: number;
    last_tokens_before?: number | null;
    last_tokens_after?: number | null;
    last_tokens_saved?: number | null;
    summarization_failures: number;
  };
  memory_stats: {
    writes: number;
    retrievals: number;
    retrieved: number;
    retrieval_failures: number;
    last_retrieved: number;
  };
  /** Most recent compaction and memory events, bounded to 32. */
  context_events: ContextEvent[];
  token_counter?: {
    kind: "function" | "registered" | "bytes_per_token";
    name?: string | null;
    bytes_per_token?: number | null;
  } | null;
  token_counter_errors: number;
  token_counter_last_error?: string | null;
  /** Aggregated provider usage and cost for this Aitheron. */
  usage?: UsageTotals;
}


/** Host-supplied price for one model, per million tokens. */
export interface ModelPrice {
  /** Provider name this price applies to; absent matches any provider. */
  provider?: string;
  model: string;
  prompt_per_million: number;
  completion_per_million: number;
}

/**
 * Structured observability configuration. Events are emitted by default
 * with payloads redacted; cost is estimated only from the host-supplied
 * price table and is absent, not zero, without one.
 */
export interface ObservabilityConfiguration {
  enabled?: boolean;
  /** Include bounded prompt and tool payloads in events (default false). */
  include_payloads?: boolean;
  /** Maximum buffered events (default 1024, maximum 65536). */
  max_events?: number;
  prices?: {
    currency: string;
    models: ModelPrice[];
  };
}

/** One completed observability span from the Runtime. */
export interface ObservabilityEvent {
  type: string;
  operation?: string;
  id?: string;
  sequence?: number;
  timestamp?: number;
  trace_id?: string;
  span_id?: string;
  parent_span_id?: string;
  aitheron_id?: number;
  step?: number;
  provider?: string;
  model?: string;
  tool_name?: string;
  duration_ms?: number;
  outcome?: "success" | "error" | "timeout" | "cancelled";
  error_code?: AitherErrorCode;
  attempt?: number;
  finish_reason?: string;
  stop_reason?: AgentStopReason;
  steps?: number;
  tool_calls?: number;
  input_count?: number;
  result_count?: number;
  document_count?: number;
  dimensions?: number;
  usage?: {
    prompt_tokens?: number;
    completion_tokens?: number;
    total_tokens?: number;
  };
  cost?: { amount: number; currency: string };
  payload?: Record<string, JsonValue>;
  [field: string]: JsonValue | undefined;
}

/** Aggregated usage counters; cost appears only when priced. */
export interface UsageTotals {
  provider_calls: number;
  tool_calls: number;
  retrieval_calls: number;
  embedding_calls: number;
  agent_runs: number;
  agent_steps: number;
  retries: number;
  errors: number;
  duration_ms: number;
  prompt_tokens: number;
  completion_tokens: number;
  total_tokens: number;
  usage_calls: number;
  unreported_usage_calls: number;
  priced_calls: number;
  unpriced_calls: number;
  cost?: { amount: number; currency: string };
  provider?: string;
  model?: string;
  aitheron_id?: number;
  overflow?: boolean;
}

export interface UsageSnapshot {
  enabled: boolean;
  include_payloads: boolean;
  pricing_configured: boolean;
  currency?: string;
  totals: UsageTotals;
  by_provider_model: UsageTotals[];
  by_aitheron: UsageTotals[];
  buffered_events: number;
  dropped_events: number;
  callback_errors: number;
}

export interface RuntimeHostConfiguration {
  chat?: ProviderConfiguration;
  /**
   * Named chat providers an Aitheron can select through its `provider`
   * field. Each entry has the same shape as `chat`, including resilience
   * and fallbacks. Aitherons without a provider name keep using `chat`.
   */
  chat_providers?: Record<string, ProviderConfiguration>;
  embedding?: ProviderConfiguration;
  vector_store?: ProviderConfiguration;
  session_store?: ProviderConfiguration;
  aitherons_enabled?: boolean;
  max_resident_aitherons?: number;
  max_aitheron_history_turns?: number;
  limits?: {
    max_memory_bytes?: number;
    max_instructions_per_call?: number;
  };
  /**
   * Maximum tool executions in one chat tool loop (default 8, maximum
   * 65536). A chat that requests another tool after the limit fails with
   * `max_steps_exceeded`.
   */
  max_tool_steps?: number;
  /**
   * Maximum size of one tool result sent back to the provider, in bytes
   * (default 65536, maximum 16777216). Longer results are truncated
   * without splitting a UTF-8 sequence.
   */
  max_tool_result_bytes?: number;
  token_counter?: string | { bytes_per_token: number };
  observability?: ObservabilityConfiguration;
  timeout?: number;
  total_timeout?: number;
  concurrency?: {
    max_in_flight: number;
    max_queued: number;
    worker_count?: number;
    max_pending_events?: number;
    provider_limits?: Record<string, number>;
  };
}

export interface AitheronConfiguration {
  name: string;
  instructions?: string;
  sessionId?: string;
  /**
   * Name of a chat provider declared in `chat_providers`. An unknown
   * name fails Aitheron creation; omit to use the Runtime-level `chat`
   * provider.
   */
  provider?: string;
  providerOptions?: Record<string, JsonValue>;
  tools?: string[];
  contextBudget?: number;
  tokenCounter?: TokenCounter;
  compaction?: AitheronCompactionConfiguration;
  memory?: AitheronMemoryConfiguration;
}

export interface PersistenceStatus {
  pending: number;
  failed: number;
  oldest_pending_sequence?: number | null;
  last_error?: string | null;
  bytes: number;
  max_bytes?: number | null;
}

export interface PersistenceRetryResult {
  attempted: number;
  delivered: number;
  remaining: number;
  last_error?: string | null;
}

export interface AsyncToolResult {
  id: number;
  name?: string;
  capability?: string;
  state: "SUCCEEDED" | "FAILED" | "TIMED_OUT" | "CANCELLED";
  result?: JsonValue | null;
}

export interface AitherTool {
  name: string;
  description?: string;
  inputSchema: JsonValue & { type: "object" };
  timeoutMs?: number;
  handler(arguments: Record<string, JsonValue>): JsonValue | Promise<JsonValue>;
}

/**
 * Provider-neutral typed content parts. Plain string content remains the
 * text-only form; an array of parts carries media or reasoning. Image
 * and audio parts are user-only, reasoning parts assistant-only.
 * Inline `data` is base64, at most 5 MiB decoded per part. Audio parts
 * carry wav or mp3 media types only. Reasoning
 * `provider_state` is opaque state issued by `provider` and replays
 * only to that provider; unsupported parts fail with a structured
 * `unsupported_content` error instead of being dropped.
 */
export type ContentPart =
  | { type: "text"; text: string }
  | {
      type: "image";
      media_type: "image/png" | "image/jpeg" | "image/gif" | "image/webp";
      data: string;
    }
  | { type: "image"; url: string }
  | {
      type: "audio";
      media_type:
        | "audio/wav"
        | "audio/x-wav"
        | "audio/mpeg"
        | "audio/mp3";
      data: string;
    }
  | {
      type: "reasoning";
      text?: string;
      provider?: string;
      provider_state?: Record<string, JsonValue>;
    };

export type ChatContent =
  | string
  | ContentPart[]
  | { [key: string]: JsonValue };

export interface ChatMessage {
  role: "system" | "user" | "assistant" | "tool";
  content: ChatContent;
  [field: string]: JsonValue | ContentPart[] | undefined;
}

/** Typed parts of a message; plain text becomes one text part. */
export function contentParts(message: ChatMessage): ContentPart[];

/** User-visible text, excluding reasoning and media parts. */
export function textContent(message: ChatMessage): string;

export interface ChatResponse {
  message: ChatMessage;
  model: string;
  finish_reason?: string | null;
  usage?: {
    prompt_tokens?: number;
    completion_tokens?: number;
    total_tokens?: number;
    [field: string]: JsonValue | undefined;
  } | null;
  /**
   * Schema-validated structured output, present when the request used a
   * `response_format` option. Objects arrive as plain objects, arrays as
   * arrays, and scalars as-is. The textual `message.content` remains
   * available for compatibility. Absent when no structured output was
   * requested.
   */
  parsed?: JsonValue | null;
}

export interface Embedding {
  vector: number[];
  model: string;
  dimensions?: number;
  [field: string]: JsonValue | undefined;
}

export interface Document {
  id: string;
  text: string;
  metadata?: Record<string, JsonValue>;
}

export interface VectorSearchResult {
  document: Document;
  score: number;
}

export type ChatStreamEvent =
  | { type: "delta"; content: string }
  | { type: "reasoning_delta"; content: string }
  | { type: "completed"; response: ChatResponse };

export type AgentStopReason =
  | "completed"
  | "max_steps"
  | "approval_denied"
  | "tool_budget_exhausted"
  | "token_budget_exhausted"
  | "deadline_exceeded"
  | "cancelled"
  | "provider_error";

export interface AgentApprovalRequest {
  id: string;
  name: string;
  arguments: Record<string, JsonValue>;
  step: number;
  timeoutMs: number;
}

export type AgentApprovalDecision =
  | boolean
  | { approved: boolean; reason?: string };

export interface AgentRunOptions {
  /** Maximum provider calls (default 8). */
  maxSteps?: number;
  /** Maximum tool executions including retries (default: Runtime max_tool_steps). */
  maxToolCalls?: number;
  /** Maximum summed provider-reported tokens; providers must report usage. */
  maxTotalTokens?: number;
  /** Run deadline in milliseconds; caps the Runtime total_timeout. */
  maxDurationMs?: number;
  approval?: {
    /** Tools that require host approval before execution. */
    tools: string[];
    /** Approval decision deadline in milliseconds (default 30000). */
    timeoutMs?: number;
    /** Decide one approval; exceptions, invalid decisions, and timeouts deny. */
    handler: (
      request: AgentApprovalRequest
    ) => AgentApprovalDecision | Promise<AgentApprovalDecision>;
  };
  /** Per-tool retry budget for execution failures (default 0; idempotent tools only). */
  toolRetries?: Record<string, number>;
  /**
   * Observe step events, including approval requests before the handler
   * runs. A throwing observer never fails the run or destroys its
   * terminal result.
   */
  onEvent?: (event: AgentStreamEvent) => void;
  /** Provider generation options, in the same shape as chat options. */
  chatOptions?: Record<string, JsonValue>;
  signal?: AbortSignal;
}

export interface AgentRunResult {
  stopReason: AgentStopReason;
  /** Provider calls made. */
  steps: number;
  /** Tool executions attempted, including retries. */
  toolCalls: number;
  /** Final response when the run completed, otherwise null. */
  response: ChatResponse | null;
  /** Most recent provider response, when any step ran. */
  lastResponse: ChatResponse | null;
  toolMessages: ChatMessage[];
  /** Full working transcript at the stop point. */
  messages: ChatMessage[];
  usage: ChatResponse["usage"];
  error: {
    code: AitherErrorCode;
    rawCode: string;
    category: AitherErrorCategory;
    retryable: boolean;
    message: string;
    tool: string | null;
    callId: string | null;
  } | null;
}

export type AgentStreamEvent =
  | { type: "step_started"; step: number }
  | {
      type: "step_completed";
      step: number;
      toolCalls: number;
      finishReason: string | null;
    }
  | {
      type: "tool_call_started";
      step: number;
      id: string;
      name: string;
      attempt: number;
    }
  | {
      type: "tool_call_finished";
      step: number;
      id: string;
      name: string;
      attempt: number;
      ok: boolean;
      durationMs: number;
      errorCode: AitherErrorCode | null;
    }
  | {
      type: "approval_requested";
      step: number;
      approvals: Array<Omit<AgentApprovalRequest, "step">>;
    }
  | { type: "completed"; response: ChatResponse; result: AgentRunResult }
  | { type: "stopped"; result: AgentRunResult };

export interface RuntimeAdapter<Handle = unknown, Token = unknown> {
  create(configuration: RuntimeHostConfiguration): Handle | Promise<Handle>;
  invoke(handle: Handle, method: string, args: unknown[]): Promise<unknown>;
  close(handle: Handle): void | Promise<void>;
  createCancellationToken?(handle: Handle): Token;
  registerCancellationToken?(handle: Handle, token: Token): void;
  unregisterCancellationToken?(handle: Handle, token: Token): void;
  cancelCancellationToken?(token: Token): void;
  destroyCancellationToken?(token: Token): void;
}

/**
 * Closed registry of stable error codes, mirroring the Java
 * AitherErrorCode registry code for code. Wire names never change
 * in 1.x; a code newer than this SDK resolves to "unknown" with the
 * original string preserved as AitherError.rawCode.
 */
export type AitherErrorCode =
  | "invalid_input"
  | "invalid_agent_options"
  | "unsupported_content"
  | "invalid_content"
  | "invalid_structured_output"
  | "invalid_configuration"
  | "provider_factory_invalid_entry"
  | "registry_duplicate"
  | "registry_frozen"
  | "registry_invalid_entry"
  | "registry_invalid_name"
  | "registry_unknown"
  | "runtime_not_started"
  | "runtime_closed"
  | "runtime_already_started"
  | "busy"
  | "provider_connection_failed"
  | "provider_auth_failed"
  | "rate_limited"
  | "provider_error"
  | "provider_unavailable"
  | "upstream_error"
  | "circuit_open"
  | "usage_unavailable"
  | "timeout"
  | "request_timeout"
  | "deadline_exceeded"
  | "tool_timeout"
  | "approval_timeout"
  | "cancelled"
  | "tool_failed"
  | "tool_not_available"
  | "invalid_tool_result"
  | "host_tool_requires_stream"
  | "invalid_host_tool_result"
  | "host_tool_call_id_mismatch"
  | "host_tool_result_required"
  | "invalid_tool_approval"
  | "approval_denied"
  | "approval_handler_error"
  | "tool_approval_required"
  | "tool_approval_call_id_mismatch"
  | "max_steps_exceeded"
  | "tool_budget_exhausted"
  | "token_budget_exhausted"
  | "limit_exceeded"
  | "hook_failed"
  | "hook_aborted"
  | "persistence_failed"
  | "store_unavailable"
  | "persistence_pending"
  | "capacity_exceeded"
  | "vector_store_capacity_exceeded"
  | "not_found"
  | "retrieval_error"
  | "dimension_mismatch"
  | "vector_dimension_mismatch"
  | "chunking_unsupported"
  | "prune_unsupported"
  | "target_conflict"
  | "extension_error"
  | "extension_declaration_mismatch"
  | "invalid_request"
  | "chat_not_configured"
  | "content_too_large"
  | "headers_too_large"
  | "request_too_large"
  | "invalid_host"
  | "invalid_response_format"
  | "structured_output_unsupported"
  | "tool_definitions_unsupported"
  | "tools_unsupported"
  | "host_tool_unsupported"
  | "unsupported_agent_option"
  | "metadata_filter_unsupported"
  | "min_score_unsupported"
  | "method_not_allowed"
  | "unsupported_media_type"
  | "unauthorized"
  | "insufficient_scope"
  | "service_busy"
  | "not_ready"
  | "readiness_unavailable"
  | "service_unavailable"
  | "service_error"
  | "invalid_runtime_response"
  | "internal_error"
  | "unknown";

/** Coarse failure category hosts branch policy on. */
export type AitherErrorCategory =
  | "invalid_input"
  | "configuration"
  | "lifecycle"
  | "provider_connection"
  | "provider_auth"
  | "provider_rate_limit"
  | "provider"
  | "timeout"
  | "cancellation"
  | "tool"
  | "persistence"
  | "retrieval"
  | "extension"
  | "service"
  | "internal"
  | "unknown";

export interface AitherErrorCodeInfo {
  category: AitherErrorCategory;
  retryable: boolean;
}

/** Every registered code with its category and retryable flag. */
export const AITHER_ERROR_CODES: Readonly<
  Record<AitherErrorCode, AitherErrorCodeInfo>
>;

/** Resolves a wire code to its registered code; never throws. */
export function resolveErrorCode(rawCode: string): AitherErrorCode;

export class AitherError extends Error {
  constructor(
    message: string,
    code?: AitherErrorCode,
    options?: ErrorOptions
  );
  /** Registered code; branch on this, never on message text. */
  readonly code: AitherErrorCode;
  /** Wire code exactly as sent, before alias or unknown resolution. */
  readonly rawCode: string;
  readonly category: AitherErrorCategory;
  /** Whether retrying the same operation unchanged can succeed. */
  readonly retryable: boolean;
}

export class ChatStream implements AsyncIterableIterator<ChatStreamEvent> {
  private constructor();
  [Symbol.asyncIterator](): AsyncIterableIterator<ChatStreamEvent>;
  next(): Promise<IteratorResult<ChatStreamEvent>>;
  return(value?: unknown): Promise<IteratorResult<ChatStreamEvent>>;
  cancel(): Promise<IteratorResult<ChatStreamEvent>>;
}

export class AgentStream implements AsyncIterableIterator<AgentStreamEvent> {
  private constructor();
  [Symbol.asyncIterator](): AsyncIterableIterator<AgentStreamEvent>;
  next(): Promise<IteratorResult<AgentStreamEvent>>;
  return(value?: unknown): Promise<IteratorResult<AgentStreamEvent>>;
  cancel(): Promise<IteratorResult<AgentStreamEvent>>;
}

export class Aitheron {
  private constructor();
  readonly id: number;
  readonly name: string;
  readonly instructions: string;
  readonly sessionId?: string;
  readonly contextBudget?: number;
  readonly tokenCounter?: TokenCounter;
  readonly compaction?: AitheronCompactionConfiguration;
  readonly memory?: AitheronMemoryConfiguration;
  chat(
    message: ChatMessage,
    options?: Record<string, JsonValue>,
    chatOptions?: { signal?: AbortSignal }
  ): Promise<ChatResponse>;
  /** Run a bounded agent loop; history commits only on completion. */
  run(message: ChatMessage, options?: AgentRunOptions): Promise<AgentRunResult>;
  agentStream(
    message: ChatMessage,
    options?: AgentRunOptions
  ): Promise<AgentStream>;
  chatStream(
    message: ChatMessage,
    options?: Record<string, JsonValue>,
    streamOptions?: { signal?: AbortSignal }
  ): Promise<ChatStream>;
  clearHistory(): Promise<void>;
  /**
   * Explicitly write one long-term memory fact and resolve to the
   * deterministic memory document ID. This is the only memory write
   * path; remembering the same fact again upserts the same document.
   */
  remember(
    text: string,
    options?: { signal?: AbortSignal }
  ): Promise<string>;
  contextUsage(): Promise<number | null>;
  contextUsageSnapshot(): Promise<ContextUsageSnapshot>;
  close(): Promise<void>;
}

/**
 * One declared extension function parameter or return type.
 *
 * `optional` means the value may be absent and is supported on a
 * parameter, a table field and the return value. It is rejected on
 * array `items` and map `values`, where the transport has no absent
 * item or value to carry.
 */
export type ExtensionDeclaredType =
  | "string"
  | "integer"
  | "float"
  | "number"
  | "boolean"
  | {
      type: "string" | "boolean";
      optional?: boolean;
    }
  | {
      type: "integer" | "float" | "number";
      optional?: boolean;
      min?: number;
      max?: number;
    }
  | {
      type: "table";
      optional?: boolean;
      /** Explicit generated type name, overriding the field name. */
      name?: string;
      fields?: Record<string, ExtensionDeclaredType>;
    }
  | {
      type: "array";
      optional?: boolean;
      items: ExtensionDeclaredType;
    }
  | {
      type: "map";
      optional?: boolean;
      values: ExtensionDeclaredType;
    };

/** One function declared by an extension in its Lua declaration file. */
export interface ExtensionDeclaredFunction {
  description?: string;
  params: Record<string, ExtensionDeclaredType>;
  returns?: ExtensionDeclaredType;
}

/** Typed function declaration of a loaded extension. */
export type ExtensionFunctionDeclaration =
  Record<string, ExtensionDeclaredFunction>;

/**
 * Normalized extension declaration document, read from an extension
 * manifest without loading or executing the extension.
 *
 * This document is the contract every SDK and build tool consumes to
 * build its typed surface: manifest identity and version fields, the
 * compatibility gate result, and the normalized typed function
 * declaration. The Lua Runtime produces it; SDKs do not re-read the
 * extension's Lua files. A future SDK implements its typed interface
 * generation from this document alone, in whatever build tool that
 * language uses.
 */
export interface ExtensionDeclarationDocument {
  name: string;
  version: string;
  aither_version: string;
  compatibility: number;
  deprecated: boolean;
  warning?: string;
  functions?: ExtensionFunctionDeclaration;
}

/**
 * Generates TypeScript declarations for a typed extension interface
 * from the declaration read from the load metadata.
 */
export function generateExtensionTypes(
  extensionName: string,
  declaration: ExtensionFunctionDeclaration,
  interfaceName: string
): string;

export class AitherRuntime<Handle = unknown, Token = unknown> {
  private constructor();
  static create<Handle, Token>(
    hostConfiguration: RuntimeHostConfiguration,
    options: {
      adapter: RuntimeAdapter<Handle, Token>;
      tools?: AitherTool[];
      onEvent?: (event: ObservabilityEvent) => void | Promise<void>;
    }
  ): Promise<AitherRuntime<Handle, Token>>;

  readonly status: "created" | "starting" | "running" | "stopping" | "stopped" | "closed";
  start(): Promise<this>;
  stop(options?: { mode?: "drain" | "cancel"; timeout?: number }): Promise<void>;
  close(options?: { mode?: "drain" | "cancel"; timeout?: number }): Promise<void>;
  invoke(method: string, args?: unknown[]): Promise<unknown>;
  /**
   * Register an observability handler; returns an unsubscribe function.
   * Handlers receive drained events after each operation and their
   * failures never fail the operation.
   */
  onEvent(
    handler: (event: ObservabilityEvent) => void | Promise<void>
  ): () => void;
  pollObservabilityEvents(): Promise<{
    events: ObservabilityEvent[];
    dropped: number;
  }>;
  usageSnapshot(): Promise<UsageSnapshot>;
  chat(
    messages: ChatMessage[],
    options?: Record<string, JsonValue>,
    chatOptions?: { signal?: AbortSignal }
  ): Promise<ChatResponse>;
  /** Run a bounded agent loop to its typed stop reason. */
  runAgent(
    messages: ChatMessage[],
    options?: AgentRunOptions
  ): Promise<AgentRunResult>;
  agentStream(
    messages: ChatMessage[],
    options?: AgentRunOptions
  ): Promise<AgentStream>;
  /**
   * Embedding, indexing, and retrieval calls accept an optional
   * AbortSignal: aborting interrupts the in-flight provider or
   * VectorStore request and stops at the next batch or stage
   * boundary. Indexing and reindexing are not atomic across batches.
   */
  embed(
    input: string,
    options?: { signal?: AbortSignal }
  ): Promise<Embedding>;
  embedMany(
    inputs: string[],
    options?: { signal?: AbortSignal }
  ): Promise<Embedding[]>;
  indexDocuments(
    documents: Document[],
    options?: IndexDocumentsOptions,
    callOptions?: { signal?: AbortSignal }
  ): Promise<number>;
  deleteDocuments(
    documentIds: string[],
    options?: { signal?: AbortSignal }
  ): Promise<number>;
  embeddingIndexStatus(
    options?: EmbeddingMigrationOptions,
    callOptions?: { signal?: AbortSignal }
  ): Promise<EmbeddingIndexStatus>;
  reindexEmbeddings(
    options?: ReindexEmbeddingsOptions,
    callOptions?: { signal?: AbortSignal }
  ): Promise<ReindexEmbeddingsResult>;
  pruneTombstones(
    options?: PruneTombstonesOptions,
    callOptions?: { signal?: AbortSignal }
  ): Promise<PruneTombstonesResult>;
  persistenceStatus(): Promise<Record<string, PersistenceStatus>>;
  retryPersistence(
    options?: { force?: boolean }
  ): Promise<Record<string, PersistenceRetryResult>>;
  createAitheron(configuration: AitheronConfiguration): Promise<Aitheron>;
  deleteAitheronSession(sessionId: string): Promise<void>;
  retrieve(
    query: string,
    options: RetrieveOptions,
    callOptions?: { signal?: AbortSignal }
  ): Promise<VectorSearchResult[]>;
  chatStream(
    messages: ChatMessage[],
    options?: Record<string, JsonValue>,
    streamOptions?: { signal?: AbortSignal }
  ): Promise<ChatStream>;
  loadExtension(manifestPath: string, configuration?: Record<string, JsonValue>): Promise<JsonValue>;
  loadExtensions(options: Record<string, JsonValue>): Promise<JsonValue[]>;
  readExtensionDeclaration(
    manifestPath: string
  ): Promise<ExtensionDeclarationDocument>;
  extensionDeclaration(name: string): ExtensionFunctionDeclaration | null;
  extensionInterface<T extends object>(name: string): T;
  invokeUndeclaredExtensionOperation(
    name: string,
    method: string,
    arguments?: Record<string, JsonValue>
  ): Promise<JsonValue>;
  extensionCapabilities(): Promise<JsonValue>;
  invokeUndeclaredExtensionCapabilityOperation(
    capability: string,
    name: string,
    operation: string,
    arguments?: Record<string, JsonValue>
  ): Promise<JsonValue>;
  submitAsyncTool(request: {
    name: string;
    arguments?: Record<string, JsonValue>;
    timeoutMs?: number;
  }): Promise<number>;
  submitAsyncStorage(request: {
    capability: string;
    operation: string;
    arguments?: Record<string, JsonValue>;
    timeoutMs?: number;
  }): Promise<number>;
  cancelAsyncTool(id: number): Promise<boolean>;
  completeAsyncTool(
    id: number,
    result?: JsonValue | null,
    failure?: { code: string; message: string } | null
  ): Promise<boolean>;
  pollAsyncTools(): Promise<AsyncToolResult[]>;
}
