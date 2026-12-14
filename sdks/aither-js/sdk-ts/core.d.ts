export type JsonValue =
  | null
  | boolean
  | number
  | string
  | JsonValue[]
  | { [key: string]: JsonValue };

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
  [option: string]: JsonValue | undefined;
}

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

export interface RuntimeHostConfiguration {
  chat?: ProviderConfiguration;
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
  provider?: string;
  providerOptions?: Record<string, JsonValue>;
  tools?: string[];
  contextBudget?: number;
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

export class Aitheron {
  private constructor();
  readonly id: number;
  readonly name: string;
  readonly instructions: string;
  readonly sessionId?: string;
  readonly contextBudget?: number;
  chat(message: ChatMessage, options?: Record<string, JsonValue>): Promise<ChatResponse>;
  chatStream(
    message: ChatMessage,
    options?: Record<string, JsonValue>,
    streamOptions?: { signal?: AbortSignal }
  ): Promise<ChatStream>;
  clearHistory(): Promise<void>;
  contextUsage(): Promise<number | null>;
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
