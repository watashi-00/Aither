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

export interface RetrieveOptions {
  limit?: number;
  /** Metadata equality filter; every key must match. */
  filter?: Record<string, string | number | boolean>;
  [option: string]: JsonValue | undefined;
}

/**
 * Token counter for Aitheron context budgets: the name of a counter
 * registered in the Runtime (for example by an extension wrapping a model
 * tokenizer), or a fixed bytes-per-token ratio.
 */
export type TokenCounter = string | { bytesPerToken: number };

export interface ContextUsageSnapshot {
  context_budget?: number | null;
  context_usage: number;
  context_usage_history: Array<Record<string, JsonValue>>;
  token_counter?: {
    kind: "function" | "registered" | "bytes_per_token";
    name?: string | null;
    bytes_per_token?: number | null;
  } | null;
  token_counter_errors: number;
  token_counter_last_error?: string | null;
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
  debug?: boolean;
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
}

export interface PersistenceStatus {
  pending: number;
  failed: number;
  oldest_pending_sequence?: number | null;
  bytes: number;
  max_bytes?: number | null;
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

export interface ChatMessage {
  role: "system" | "user" | "assistant" | "tool";
  content: JsonValue;
  [field: string]: JsonValue;
}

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
  | { type: "completed"; response: ChatResponse };

export type AgentStopReason =
  | "completed"
  | "max_steps"
  | "approval_denied"
  | "tool_budget_exhausted"
  | "token_budget_exhausted"
  | "deadline_exceeded"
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
  /** Observe step events, including approval requests before the handler runs. */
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
    code: string;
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
      errorCode: string | null;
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

export class AitherError extends Error {
  constructor(message: string, code?: string, options?: ErrorOptions);
  readonly code: string;
}

export class ChatStream implements AsyncIterableIterator<ChatStreamEvent> {
  [Symbol.asyncIterator](): AsyncIterableIterator<ChatStreamEvent>;
  next(): Promise<IteratorResult<ChatStreamEvent>>;
  return(value?: unknown): Promise<IteratorResult<ChatStreamEvent>>;
  cancel(): Promise<IteratorResult<ChatStreamEvent>>;
}

export class AgentStream implements AsyncIterableIterator<AgentStreamEvent> {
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
  chat(message: ChatMessage, options?: Record<string, JsonValue>): Promise<ChatResponse>;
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
  contextUsage(): Promise<number | null>;
  contextUsageSnapshot(): Promise<ContextUsageSnapshot>;
  close(): Promise<void>;
}

export class AitherRuntime<Handle = unknown, Token = unknown> {
  static create<Handle, Token>(
    hostConfiguration: RuntimeHostConfiguration,
    options: { adapter: RuntimeAdapter<Handle, Token>; tools?: AitherTool[] }
  ): Promise<AitherRuntime<Handle, Token>>;

  readonly status: "created" | "starting" | "running" | "stopping" | "stopped" | "closed";
  start(): Promise<this>;
  stop(options?: { mode?: "drain" | "cancel"; timeout?: number }): Promise<void>;
  close(options?: { mode?: "drain" | "cancel"; timeout?: number }): Promise<void>;
  invoke(method: string, args?: unknown[]): Promise<unknown>;
  chat(messages: ChatMessage[], options?: Record<string, JsonValue>): Promise<ChatResponse>;
  /** Run a bounded agent loop to its typed stop reason. */
  runAgent(
    messages: ChatMessage[],
    options?: AgentRunOptions
  ): Promise<AgentRunResult>;
  agentStream(
    messages: ChatMessage[],
    options?: AgentRunOptions
  ): Promise<AgentStream>;
  embed(input: string): Promise<Embedding>;
  embedMany(inputs: string[]): Promise<Embedding[]>;
  indexDocuments(documents: Document[], options?: IndexDocumentsOptions): Promise<number>;
  deleteDocuments(documentIds: string[]): Promise<number>;
  persistenceStatus(): Promise<Record<string, PersistenceStatus>>;
  retryPersistence(options?: { force?: boolean }): Promise<Record<string, JsonValue>>;
  createAitheron(configuration: AitheronConfiguration): Promise<Aitheron>;
  deleteAitheronSession(sessionId: string): Promise<void>;
  retrieve(
    query: string,
    options?: RetrieveOptions
  ): Promise<VectorSearchResult[]>;
  chatStream(
    messages: ChatMessage[],
    options?: Record<string, JsonValue>,
    streamOptions?: { signal?: AbortSignal }
  ): Promise<ChatStream>;
  loadExtension(manifestPath: string, configuration?: Record<string, JsonValue>): Promise<JsonValue>;
  loadExtensions(options: Record<string, JsonValue>): Promise<JsonValue[]>;
  invokeExtension(name: string, method: string, arguments?: Record<string, JsonValue>): Promise<JsonValue>;
  extensionCapabilities(): Promise<JsonValue>;
  invokeExtensionCapability(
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
