import { AgentStream } from "./agent-stream.js";
import { ChatStream } from "./chat-stream.js";
import {
  normalizeError,
  providerEndpoints,
  AITHER_ERROR_CODES,
  resolveErrorCode
} from "./errors.js";
import {
  createExtensionInterface,
  declarationFromLoadMetadata
} from "./extension-functions.js";

const methods = {
  chat: "chat",
  embed: "embed",
  embedMany: "embed_many",
  indexDocuments: "index_documents",
  deleteDocuments: "delete_documents",
  embeddingIndexStatus: "embedding_index_status",
  reindexEmbeddings: "reindex_embeddings",
  pruneTombstones: "prune_tombstones",
  retrieve: "retrieve",
  persistenceStatus: "persistence_status",
  retryPersistence: "retry_persistence",
  createAitheron: "create_aitheron",
  aitheronChat: "aitheron_chat",
  clearAitheronHistory: "clear_aitheron_history",
  aitheronRemember: "aitheron_remember",
  deleteAitheronSession: "delete_aitheron_session",
  destroyAitheron: "destroy_aitheron",
  loadExtension: "load_extension",
  loadExtensions: "load_extensions",
  readExtensionDeclaration: "read_extension_declaration",
  invokeDeclaredExtension: "invoke_declared_extension",
  invokeUndeclaredExtension: "invoke_undeclared_extension",
  extensionCapabilities: "extension_capabilities",
  invokeUndeclaredExtensionCapability:
    "invoke_undeclared_extension_capability",
  submitAsyncTool: "submit_async_tool",
  submitAsyncStorage: "submit_async_storage",
  cancelAsyncTool: "cancel_async_tool",
  completeAsyncTool: "complete_async_tool",
  pollAsyncTools: "poll_async_tools",
  aitheronContextUsage: "aitheron_context_usage",
  pollObservabilityEvents: "poll_observability_events",
  usageSnapshot: "usage_snapshot"
};

const extensionDispatchMethods = new Set([
  "load_extension",
  "load_extensions",
  "read_extension_declaration",
  "invoke_extension",
  "invoke_declared_extension",
  "invoke_undeclared_extension",
  "invoke_extension_capability",
  "invoke_undeclared_extension_capability"
]);

const hostConfigurationKeys = new Set([
  "chat",
  "chat_providers",
  "embedding",
  "vector_store",
  "session_store",
  "aitherons_enabled",
  "max_resident_aitherons",
  "max_aitheron_history_turns",
  "timeout",
  "total_timeout",
  "concurrency",
  "limits",
  "max_tool_steps",
  "max_tool_result_bytes",
  "token_counter",
  "observability"
]);

export class AitherRuntime {
  #adapter;
  #handle;
  #hostTools;
  #providerEndpoints;
  #state = "created";
  #queue = Promise.resolve();
  #streams = new Set();
  #activeTokens = new Set();
  #retainedTokens = new Set();
  #closing = false;
  #eventHandlers = new Set();
  #extensionDeclarations = new Map();
  #drainingEvents = false;
  #closePromise;
  #startPromise;
  #stopPromise;

  constructor(adapter, handle, hostTools = new Map(), endpoints = []) {
    this.#adapter = adapter;
    this.#handle = handle;
    this.#hostTools = hostTools;
    this.#providerEndpoints = endpoints;
  }

  // Internal: streams normalize through the Runtime so a connection
  // error names the configured provider host wherever it surfaces.
  _normalizeError(error) {
    return normalizeError(error, this.#providerEndpoints);
  }

  static async create(hostConfiguration, { adapter, tools, onEvent } = {}) {
    if (!isRecord(hostConfiguration)) {
      throw new TypeError("hostConfiguration must be an object");
    }
    for (const key of Object.keys(hostConfiguration)) {
      if (key === "tools") {
        throw new TypeError(
          "Host tools are registered through the second createRuntime "
            + "argument ({ tools: [...] }), not the host configuration"
        );
      }
      if (!hostConfigurationKeys.has(key)) {
        throw new TypeError(
          `Unknown host configuration option: ${key}. Supported options: `
            + [...hostConfigurationKeys].join(", ")
        );
      }
    }
    if (!adapter || typeof adapter.create !== "function"
        || typeof adapter.invoke !== "function"
        || typeof adapter.close !== "function") {
      throw new TypeError("adapter must implement create, invoke, and close");
    }
    validateToolLimit(
      hostConfiguration.max_tool_steps,
      "max_tool_steps",
      65536
    );
    validateToolLimit(
      hostConfiguration.max_tool_result_bytes,
      "max_tool_result_bytes",
      16777216
    );
    const hostTools = normalizeHostTools(tools);
    const normalizedConfiguration = { ...hostConfiguration };
    if (hostConfiguration.observability !== undefined) {
      normalizedConfiguration.observability = normalizeObservability(
        hostConfiguration.observability
      );
    }
    if (hostConfiguration.token_counter !== undefined) {
      normalizedConfiguration.token_counter = normalizeTokenCounter(
        hostConfiguration.token_counter,
        "token_counter"
      );
    }
    if (hostTools.size > 0) {
      normalizedConfiguration.tools = {
        allow: [...hostTools.keys()],
        host: [...hostTools.values()].map((tool) => tool.descriptor)
      };
    }
    const endpoints = providerEndpoints(hostConfiguration);
    let handle;
    try {
      handle = await adapter.create(normalizedConfiguration);
    } catch (error) {
      throw normalizeError(error, endpoints);
    }
    const runtime = new AitherRuntime(adapter, handle, hostTools, endpoints);
    if (onEvent !== undefined) {
      runtime.onEvent(onEvent);
    }
    return runtime;
  }

  get status() {
    return this.#state;
  }

  async start() {
    if (this.#state !== "created" || this.#closing) {
      throw new Error(`Runtime cannot start from ${this.#state}`);
    }
    this.#state = "starting";
    this.#startPromise = (async () => {
      try {
        await this.#enqueue(() => this.#adapter.invoke(this.#handle, "start", []));
        this.#state = "running";
        return this;
      } catch (error) {
        this.#state = "created";
        throw this._normalizeError(error);
      } finally {
        this.#startPromise = undefined;
      }
    })();
    return this.#startPromise;
  }

  /**
   * Stop the Runtime with a bounded drain/cancel contract.
   *
   * Modes:
   *   * "drain" (default): let in-flight executions run to completion, reject
   *     new submissions, cancel queued executions. Stops once the scheduler is
   *     idle or the deadline expires.
   *   * "cancel": cancel every queued and in-flight execution immediately, then
   *     stop.
   *
   * @param options { mode?: "drain" | "cancel", timeout?: number }
   *   timeout in seconds; when the deadline expires the Runtime stops anyway,
   *   cancelling any remaining in-flight work.
   */
  async stop(options = {}) {
    if (this.#stopPromise) {
      return this.#stopPromise;
    }
    if (this.#state === "created" || this.#state === "stopped"
        || this.#state === "closed") {
      return;
    }
    this.#stopPromise = (async () => {
      try {
        if (this.#state === "starting" && this.#startPromise) {
          // Wait for startup to settle; a failed start leaves the Runtime
          // in "created", where stop is already a no-op.
          await this.#startPromise.catch(() => {});
          if (this.#state !== "running") {
            return;
          }
        }
        this.#ensureRunning();
        this.#state = "stopping";
        if (options.mode === "cancel") {
          this.#cancelActiveTokens();
        }
        const cleanupErrors = await this.#closeStreams();
        let stopError;
        try {
          await this.#enqueue(() =>
            this.#adapter.invoke(this.#handle, "stop", [options])
          );
        } catch (error) {
          stopError = this._normalizeError(error);
        } finally {
          this.#state = "stopped";
        }
        await this.#drainEvents();
        throwCollectedErrors(
          [stopError, ...cleanupErrors],
          "Runtime shutdown failed"
        );
      } finally {
        this.#stopPromise = undefined;
      }
    })();
    return this.#stopPromise;
  }

  async close(options = {}) {
    if (this.#closePromise) {
      return this.#closePromise;
    }
    if (this.#state === "closed") {
      return;
    }

    this.#closing = true;
    this.#closePromise = (async () => {
      if (options.mode !== "drain") {
        this.#cancelActiveTokens();
      }
      const errors = await this.#closeStreams();
      await this.#queue;
      errors.push(...await this.#closeStreams());
      if (this.#state === "running") {
        this.#state = "stopping";
        try {
          await this.#enqueue(() =>
            this.#adapter.invoke(this.#handle, "stop", [options])
          );
        } catch (error) {
          errors.push(this._normalizeError(error));
        }
      }
      await this.#drainEvents();
      this.#state = "closed";
      let handleClosed = false;
      try {
        await this.#enqueue(() => this.#adapter.close(this.#handle));
        handleClosed = true;
      } catch (error) {
        errors.push(this._normalizeError(error));
      }
      if (handleClosed) {
        for (const token of this.#retainedTokens) {
          try {
            this.#adapter.destroyCancellationToken(token);
            this.#retainedTokens.delete(token);
          } catch (error) {
            errors.push(this._normalizeError(error));
          }
        }
      }
      throwCollectedErrors(errors, "Runtime close failed");
    })();
    return this.#closePromise;
  }

  // Advanced escape hatch for Runtime methods by name. Extension
  // loading and invocation are managed by the SDK, so declared
  // extension functions cannot bypass the typed interface here.
  async invoke(method, args = []) {
    this.#ensureRunning();
    if (typeof method !== "string" || method.length === 0 || !Array.isArray(args)) {
      throw new TypeError("invoke requires a method name and argument array");
    }
    if (extensionDispatchMethods.has(method)) {
      throw new Error(
        "Extension loading and invocation are managed by the SDK; " +
          "use loadExtension, loadExtensions, extensionInterface, " +
          "or invokeUndeclaredExtensionOperation"
      );
    }
    return this.#invoke(method, args);
  }

  /**
   * Register an observability event handler. The SDK drains the
   * Runtime's bounded event buffer after each operation and delivers
   * events in emission order; a throwing or rejecting handler never
   * fails the operation that produced the event. Returns an
   * unsubscribe function. Registering a handler consumes the buffer,
   * so pollObservabilityEvents then only sees events no handler took.
   */
  onEvent(handler) {
    if (typeof handler !== "function") {
      throw new TypeError("onEvent requires a handler function");
    }
    if (this.#eventHandlers.size >= 64) {
      throw new Error("observability handler limit exceeded: at most 64");
    }
    this.#eventHandlers.add(handler);
    return () => {
      this.#eventHandlers.delete(handler);
    };
  }

  /**
   * Drain pending observability events: provider, tool, retrieval,
   * embedding, agent step and run spans with trace correlation, usage,
   * and cost when a host price table priced the call. The dropped count
   * reports bounded-buffer overflow since the last drain.
   */
  async pollObservabilityEvents() {
    const result = await this.#call(methods.pollObservabilityEvents, []);
    if (!result || typeof result !== "object"
        || !Array.isArray(result.events)) {
      throw new Error("Runtime returned invalid observability events");
    }
    return {
      events: result.events.map((event) => event && typeof event === "object"
          && typeof event.error_code === "string"
        ? { ...event, error_code: resolveErrorCode(event.error_code) }
        : event),
      dropped: result.dropped ?? 0
    };
  }

  /**
   * Aggregated token usage and cost for this Runtime: totals, a bounded
   * provider/model breakdown, and a bounded per-Aitheron breakdown.
   * Cost is absent, not zero, when no host price table priced a call.
   */
  async usageSnapshot() {
    const result = await this.#call(methods.usageSnapshot, []);
    if (!result || typeof result !== "object" || !result.totals) {
      throw new Error("Runtime returned an invalid usage snapshot");
    }
    return result;
  }

  /**
   * Send a stateless chat request. The optional `signal` mirrors
   * chatStream: aborting it interrupts the in-flight provider call and
   * rejects with an AbortError; a cancelled call is never retried or
   * fallen back.
   */
  async chat(messages, options = {}, { signal } = {}) {
    if (this.#hostTools.size > 0) {
      const stream = await this.chatStream(messages, options, { signal });
      try {
        for await (const event of stream) {
          if (event.type === "completed") {
            return event.response;
          }
        }
        throw new Error("Aither chat stream ended without a completion event");
      } finally {
        await stream.return();
      }
    }
    return this.#invokeCancellable(methods.chat, [messages, options], signal, 0);
  }

  /**
   * Embedding, indexing, and retrieval calls accept the same optional
   * `signal` as chat: aborting it interrupts the in-flight provider
   * or VectorStore request and stops the call at the next batch or
   * stage boundary, rejecting with an AbortError. Indexing and
   * reindexing are not atomic across batches; batches already
   * persisted stay persisted when a later batch is aborted.
   */
  async embed(input, { signal } = {}) {
    return this.#invokeCancellable(methods.embed, [input, {}], signal, 0);
  }

  async embedMany(inputs, { signal } = {}) {
    return normalizeResultList(
      await this.#invokeCancellable(
        methods.embedMany, [inputs, {}], signal, 0),
      "embedMany");
  }

  async indexDocuments(documents, options = {}, { signal } = {}) {
    return this.#invokeCancellable(
      methods.indexDocuments, [documents, options], signal, 0);
  }

  async deleteDocuments(documentIds, { signal } = {}) {
    return this.#invokeCancellable(
      methods.deleteDocuments, [documentIds, {}], signal, 0);
  }

  async embeddingIndexStatus(options = {}, { signal } = {}) {
    return this.#invokeCancellable(
      methods.embeddingIndexStatus, [options], signal, 0);
  }

  async reindexEmbeddings(options = {}, { signal } = {}) {
    return this.#invokeCancellable(
      methods.reindexEmbeddings, [options], signal, 0);
  }

  async pruneTombstones(options = {}, { signal } = {}) {
    return this.#invokeCancellable(
      methods.pruneTombstones, [options], signal, 0);
  }

  async persistenceStatus() {
    return this.#call(methods.persistenceStatus, []);
  }

  async retryPersistence(options = {}) {
    return this.#call(methods.retryPersistence, [options]);
  }

  async createAitheron(configuration) {
    this.#ensureRunning();
    const { normalized, publicConfiguration } = normalizeAitheronConfiguration(
      configuration
    );
    const id = await this.#invoke(methods.createAitheron, [normalized]);
    if (!Number.isSafeInteger(id) || id <= 0) {
      throw new Error("Runtime returned an invalid Aitheron identifier");
    }
    return new Aitheron(id, publicConfiguration, {
      chat: async (aitheronId, message, options, signal) => {
        if (this.#hostTools.size === 0) {
          return this.#invokeCancellable(
            methods.aitheronChat,
            [aitheronId, message, options],
            signal,
            aitheronId
          );
        }
        const stream = await this.#openChatStream(
          "open_aitheron_chat_stream",
          [aitheronId, message, options],
          { signal },
          undefined,
          undefined,
          aitheronId
        );
        try {
          for await (const event of stream) {
            if (event.type === "completed") {
              return event.response;
            }
          }
          throw new Error("Aitheron chat stream ended without a completion event");
        } finally {
          await stream.return();
        }
      },
      chatStream: (aitheronId, message, options, streamOptions, onClose) =>
        this.#openChatStream(
          "open_aitheron_chat_stream",
          [aitheronId, message, options],
          streamOptions,
          onClose,
          undefined,
          aitheronId
        ),
      agentStream: (aitheronId, message, options, onClose) => {
        const agent = normalizeAgentOptions(options);
        return this.#openChatStream(
          "open_aitheron_agent_stream",
          [aitheronId, message, agent.runtimeOptions],
          { signal: agent.signal },
          onClose,
          (streamId, token, signal, closeCallback) => new AgentStream(
            this, streamId, token, signal, closeCallback, agent
          ),
          aitheronId
        );
      },
      cancelActive: (aitheronId) => this.#cancelActiveTokens(aitheronId),
      remember: async (aitheronId, text, signal) => {
        const result = await this.#invokeCancellable(
          methods.aitheronRemember,
          [aitheronId, text, {}],
          signal,
          aitheronId
        );
        if (typeof result !== "string" || !result.trim()) {
          throw new Error(
            "Runtime returned an invalid memory document identifier");
        }
        return result;
      },
      clearHistory: (aitheronId) => this.#call(
        methods.clearAitheronHistory,
        [aitheronId]
      ),
      destroy: (aitheronId) => this.#call(
        methods.destroyAitheron,
        [aitheronId]
      ),
      contextUsage: async (aitheronId) => {
        const result = await this.#call(methods.aitheronContextUsage, [
          aitheronId
        ]);
        if (!result || typeof result !== "object") {
          throw new Error("Runtime returned an invalid Aitheron context usage");
        }
        return result.context_usage;
      },
      contextUsageSnapshot: async (aitheronId) => {
        const result = await this.#call(methods.aitheronContextUsage, [
          aitheronId
        ]);
        if (!result || typeof result !== "object") {
          throw new Error("Runtime returned an invalid Aitheron context usage");
        }
        return result;
      }
    });
  }

  async deleteAitheronSession(sessionId) {
    return this.#call(methods.deleteAitheronSession, [sessionId]);
  }

  async retrieve(query, options, { signal } = {}) {
    // RetrieveOptions.limit is required in the TypeScript declarations
    // and in the Runtime; fail here with the same contract instead of
    // forwarding an empty options table for the Runtime to reject.
    if (!isRecord(options)) {
      throw new TypeError(
        "retrieve options are required and must include limit, "
          + "a positive integer");
    }
    for (const key of Object.keys(options)) {
      if (key !== "limit" && key !== "filter" && key !== "min_score") {
        throw new TypeError(
          `Unknown retrieve option: ${key}. `
            + "Supported options: limit, filter, min_score");
      }
    }
    if (!Number.isSafeInteger(options.limit) || options.limit <= 0) {
      throw new TypeError(
        "retrieve options.limit is required and must be a positive integer");
    }
    return normalizeResultList(
      await this.#invokeCancellable(
        methods.retrieve, [query, options], signal, 0),
      "retrieve");
  }

  async chatStream(messages, options = {}, { signal } = {}) {
    return this.#openChatStream(
      "open_chat_stream",
      [messages, options],
      { signal }
    );
  }

  /**
   * Run a bounded agent loop to its stop reason. The result always
   * resolves for provider, tool, approval, budget, and deadline stops;
   * it rejects only for invalid options or Runtime misuse.
   */
  async runAgent(messages, options = {}) {
    const stream = await this.agentStream(messages, options);
    try {
      for await (const event of stream) {
        if (event.type === "completed" || event.type === "stopped") {
          return event.result;
        }
      }
      throw new Error("Aither agent stream ended without a terminal event");
    } finally {
      await stream.return();
    }
  }

  async agentStream(messages, options = {}) {
    const agent = normalizeAgentOptions(options);
    return this.#openChatStream(
      "open_agent_stream",
      [messages, agent.runtimeOptions],
      { signal: agent.signal },
      undefined,
      (streamId, token, signal, onClose) => new AgentStream(
        this, streamId, token, signal, onClose, agent
      )
    );
  }

  #supportsCancellation() {
    return typeof this.#adapter.createCancellationToken === "function"
      && typeof this.#adapter.registerCancellationToken === "function"
      && typeof this.#adapter.unregisterCancellationToken === "function"
      && typeof this.#adapter.cancelCancellationToken === "function"
      && typeof this.#adapter.destroyCancellationToken === "function";
  }

  // Interrupt every tracked in-flight call and stream opening,
  // optionally only those owned by one Aitheron. Open streams cancel
  // through their own close path and are not tracked here.
  #cancelActiveTokens(ownerId) {
    for (const entry of this.#activeTokens) {
      if (ownerId === undefined || entry.ownerId === ownerId) {
        try {
          this.#adapter.cancelCancellationToken(entry.token);
        } catch {
          // Cancellation is best effort during shutdown; the queued
          // operation still settles through the Runtime queue.
        }
      }
    }
  }

  /**
   * Run one synchronous invocation under a native cancellation
   * token. The abort listener is attached before the invocation is
   * queued, so aborting while it waits or while the provider call is
   * in flight interrupts the transport instead of waiting for the
   * provider to answer. Runtime/Aitheron close cancels the same token.
   */
  async #invokeCancellable(method, args, signal, ownerId) {
    this.#ensureRunning();
    assertAbortSignal(signal);
    if (signal?.aborted) {
      throw createAbortError(signal.reason);
    }
    if (!this.#supportsCancellation()) {
      if (signal) {
        throw new TypeError(
          "The selected adapter does not support cancellation");
      }
      return this.#call(method, args);
    }

    const token = this.#adapter.createCancellationToken(this.#handle);
    const entry = { token, ownerId };
    this.#activeTokens.add(entry);
    const abortListener = () => {
      try {
        this.#adapter.cancelCancellationToken(token);
      } catch {
        // The invocation settles through the Runtime queue either way.
      }
    };
    signal?.addEventListener("abort", abortListener, { once: true });
    let registered = false;
    let result;
    let failure;
    try {
      result = await this.#enqueue(async () => {
        if (signal?.aborted) {
          throw createAbortError(signal.reason);
        }
        await this.#adapter.registerCancellationToken(this.#handle, token);
        registered = true;
        try {
          this.#ensureRunning();
          const chatArguments = [...args];
          const optionsIndex = chatArguments.length - 1;
          chatArguments[optionsIndex] = {
            ...chatArguments[optionsIndex],
            _aither_cancel_token: token.id
          };
          return await this.#adapter.invoke(
            this.#handle, method, chatArguments);
        } finally {
          await this.#adapter.unregisterCancellationToken(
            this.#handle, token);
          registered = false;
        }
      });
    } catch (error) {
      failure = error;
    } finally {
      signal?.removeEventListener("abort", abortListener);
      this.#activeTokens.delete(entry);
      if (registered) {
        this.#retainedTokens.add(token);
      } else {
        try {
          this.#adapter.destroyCancellationToken(token);
        } catch (cleanupError) {
          failure = failure
            ? new AggregateError(
              [this._normalizeError(failure), this._normalizeError(cleanupError)],
              "Chat failed and its cancellation token could not be released")
            : cleanupError;
        }
      }
    }
    await this.#drainEvents();
    if (failure) {
      if (signal?.aborted
          && !(failure instanceof AggregateError)) {
        throw createAbortError(signal.reason);
      }
      throw this._normalizeError(failure);
    }
    return result;
  }

  async #openChatStream(
    method, args, { signal } = {}, onClose, createStream, ownerId = 0
  ) {
    this.#ensureRunning();
    assertAbortSignal(signal);
    if (signal?.aborted) {
      throw createAbortError(signal.reason);
    }
    if (!this.#supportsCancellation()) {
      throw new TypeError("The selected adapter does not support stream cancellation");
    }

    const token = this.#adapter.createCancellationToken(this.#handle);
    const entry = { token, ownerId };
    this.#activeTokens.add(entry);
    // Opening a stream already waits on the provider (response
    // headers), so the abort listener must be live before the stream
    // object exists; the stream attaches its own listener afterwards.
    const abortListener = () => {
      try {
        this.#adapter.cancelCancellationToken(token);
      } catch {
        // The opening settles through the Runtime queue either way.
      }
    };
    signal?.addEventListener("abort", abortListener, { once: true });
    let registered = false;
    try {
      return await this.#enqueue(async () => {
        let streamId;
        try {
          await this.#adapter.registerCancellationToken(this.#handle, token);
          registered = true;
          this.#ensureRunning();
          const streamArguments = [...args];
          const optionsIndex = streamArguments.length - 1;
          streamArguments[optionsIndex] = {
            ...streamArguments[optionsIndex],
            _aither_cancel_token: token.id
          };
          streamId = await this.#adapter.invoke(this.#handle, method, streamArguments);
          this.#ensureRunning();
          if (!Number.isSafeInteger(streamId) || streamId <= 0) {
            throw new Error("Runtime returned an invalid chat stream identifier");
          }
          const stream = createStream
            ? createStream(streamId, token, signal, onClose)
            : new ChatStream(this, streamId, token, signal, onClose);
          this.#streams.add(stream);
          registered = false;
          return stream;
        } catch (error) {
          const cleanupErrors = [];
          if (Number.isSafeInteger(streamId) && streamId > 0) {
            try {
              await this.#adapter.invoke(
                this.#handle,
                "close_chat_stream",
                [streamId]
              );
            } catch (cleanupError) {
              cleanupErrors.push(this._normalizeError(cleanupError));
            }
          }
          if (registered) {
            try {
              await this.#adapter.unregisterCancellationToken(this.#handle, token);
              registered = false;
            } catch (cleanupError) {
              cleanupErrors.push(this._normalizeError(cleanupError));
            }
          }
          if (cleanupErrors.length > 0) {
            throw new AggregateError(
              [this._normalizeError(error), ...cleanupErrors],
              "Could not open chat stream or release its resources"
            );
          }
          throw error;
        }
      });
    } catch (error) {
      const cleanupErrors = [];
      if (registered) {
        this.#retainedTokens.add(token);
      } else {
        try {
          this.#adapter.destroyCancellationToken(token);
        } catch (cleanupError) {
          cleanupErrors.push(this._normalizeError(cleanupError));
        }
      }
      if (cleanupErrors.length > 0) {
        throw new AggregateError(
          [this._normalizeError(error), ...cleanupErrors],
          "Could not open chat stream or release its cancellation token"
        );
      }
      if (signal?.aborted) {
        throw createAbortError(signal.reason);
      }
      throw this._normalizeError(error);
    } finally {
      signal?.removeEventListener("abort", abortListener);
      this.#activeTokens.delete(entry);
    }
  }

  // Extensions may load before start so they can register startup hooks
  // such as observability event callbacks, or after start when they do
  // not need them. Invocation still requires the running state.
  async loadExtension(...args) {
    this.#ensureCanLoadExtensions();
    const metadata = await this.#invoke(methods.loadExtension, args);
    this.#rememberExtensionDeclaration(metadata);
    return metadata;
  }

  // Reads the normalized declaration document of an extension
  // without loading or executing it: the entrypoint is never
  // evaluated and nothing is registered in this Runtime. This is
  // the same document every SDK and build tool consumes to build
  // its typed surface; generateExtensionTypes takes
  // document.functions directly, so TypeScript declarations can be
  // generated at build time without loading the extension first.
  async readExtensionDeclaration(manifestPath) {
    this.#ensureCanLoadExtensions();
    return this.#invoke(methods.readExtensionDeclaration, [manifestPath]);
  }

  async loadExtensions(...args) {
    this.#ensureCanLoadExtensions();
    const metadata = await this.#invoke(methods.loadExtensions, args);
    if (Array.isArray(metadata)) {
      for (const entry of metadata) {
        this.#rememberExtensionDeclaration(entry);
      }
    }
    return metadata;
  }

  #rememberExtensionDeclaration(metadata) {
    const declaration = declarationFromLoadMetadata(metadata);
    if (declaration && typeof metadata.name === "string") {
      this.#extensionDeclarations.set(metadata.name, declaration);
    }
  }

  // Typed function declaration captured when the extension was loaded,
  // or null when it declares none.
  extensionDeclaration(name) {
    return this.#extensionDeclarations.get(name) ?? null;
  }

  // Typed handle for a loaded extension, built automatically from its
  // declared functions. Pair it with the TypeScript declarations from
  // generateExtensionTypes for compile-time types.
  extensionInterface(name) {
    const declaration = this.extensionDeclaration(name);
    if (!declaration) {
      throw new Error(
        `Extension ${name} has no typed function declaration captured at load`
      );
    }
    return createExtensionInterface(
      (extensionName, method, params) =>
        this.#call(methods.invokeDeclaredExtension, [
          extensionName,
          method,
          params
        ]),
      name,
      declaration
    );
  }

  // Escape hatch for extension operations that are not declared
  // functions, such as operations of an extension that ships no
  // declaration. Declared functions are rejected here and in the
  // Runtime; call them through extensionInterface.
  async invokeUndeclaredExtensionOperation(name, method, args = {}) {
    this.#rejectDeclaredFunction(name, method);
    return this.#call(methods.invokeUndeclaredExtension, [name, method, args]);
  }

  async extensionCapabilities() {
    return this.#call(methods.extensionCapabilities, []);
  }

  // Escape hatch for capability operations that are not declared
  // functions. Declared functions are rejected; call them through
  // extensionInterface.
  async invokeUndeclaredExtensionCapabilityOperation(
    capability,
    name,
    operation,
    args = {}
  ) {
    this.#rejectDeclaredFunction(name, operation);
    return this.#call(methods.invokeUndeclaredExtensionCapability, [
      capability,
      name,
      operation,
      args
    ]);
  }

  #rejectDeclaredFunction(name, method) {
    const declaration = this.#extensionDeclarations.get(name);
    if (declaration && Object.hasOwn(declaration, method)) {
      throw new Error(
        `Extension operation ${name}.${method} is a declared function; ` +
          "call it through extensionInterface instead of the " +
          "undeclared operation escape hatch"
      );
    }
  }

  async submitAsyncTool(request) {
    this.#ensureRunning();
    if (!isRecord(request) || typeof request.name !== "string") {
      throw new TypeError("submitAsyncTool requires a request object with a name");
    }
    const normalized = {
      name: request.name,
      ...(request.arguments !== undefined ? { arguments: request.arguments } : {}),
      ...(request.timeoutMs !== undefined ? { timeout_ms: request.timeoutMs } : {})
    };
    const id = await this.#invoke(methods.submitAsyncTool, [normalized]);
    if (!Number.isSafeInteger(id) || id <= 0) {
      throw new Error("Runtime returned an invalid async tool execution identifier");
    }
    return id;
  }

  async submitAsyncStorage(request) {
    this.#ensureRunning();
    if (!isRecord(request)
        || typeof request.capability !== "string"
        || typeof request.operation !== "string") {
      throw new TypeError(
        "submitAsyncStorage requires capability and operation strings"
      );
    }
    const normalized = {
      capability: request.capability,
      operation: request.operation,
      ...(request.arguments !== undefined ? { arguments: request.arguments } : {}),
      ...(request.timeoutMs !== undefined ? { timeout_ms: request.timeoutMs } : {})
    };
    const id = await this.#invoke(methods.submitAsyncStorage, [normalized]);
    if (!Number.isSafeInteger(id) || id <= 0) {
      throw new Error("Runtime returned an invalid async storage execution identifier");
    }
    return id;
  }

  async cancelAsyncTool(id) {
    this.#ensureRunning();
    if (!Number.isSafeInteger(id) || id <= 0) {
      throw new TypeError("cancelAsyncTool requires a positive integer id");
    }
    return this.#invoke(methods.cancelAsyncTool, [id]);
  }

  async completeAsyncTool(id, result, failure) {
    this.#ensureRunning();
    if (!Number.isSafeInteger(id) || id <= 0) {
      throw new TypeError("completeAsyncTool requires a positive integer id");
    }
    return this.#invoke(methods.completeAsyncTool, [id, result, failure]);
  }

  async pollAsyncTools() {
    this.#ensureRunning();
    const result = await this.#invoke(methods.pollAsyncTools, []);
    if (result === null || result === undefined) {
      return [];
    }
    if (Array.isArray(result)) {
      return result;
    }
    // Lua returns { completions: [...], cancellations: [...] }
    return Array.isArray(result.completions) ? result.completions : [];
  }

  async _nextStream(streamId) {
    this.#ensureRunning();
    return this.#invoke("next_chat_stream", [streamId]);
  }

  async _dispatchHostToolStreamEvent(streamId, event) {
    if (!event || event.type !== "tool_call_requested") {
      return false;
    }
    const envelope = await this.#executeHostTool(event);
    await this.#invoke("submit_tool_result", [streamId, event.id, envelope]);
    return true;
  }

  async _dispatchAgentStreamEvent(streamId, event, approvalHandler, signal) {
    if (event.type === "tool_calls_requested") {
      if (!Array.isArray(event.calls)) {
        throw new Error("Host tool batch request has invalid calls");
      }
      // Host handlers run in parallel; each result is submitted as it
      // completes and the Runtime appends tool messages in call order.
      await Promise.all(event.calls.map(async (call) => {
        const envelope = await this.#executeHostTool(call);
        await this.#invoke("submit_tool_result", [streamId, call.id, envelope]);
      }));
      return true;
    }
    if (event.type === "approval_requested") {
      if (!Array.isArray(event.approvals)) {
        throw new Error("Tool approval request has invalid approvals");
      }
      for (const approval of event.approvals) {
        const decision = await decideApproval(
          approvalHandler, approval, event.step, signal
        );
        await this.#invoke(
          "submit_tool_approval", [streamId, approval.id, decision]
        );
      }
      return true;
    }
    return false;
  }

  _normalizeAgentEvent(event) {
    return normalizeAgentEvent(event);
  }

  async #executeHostTool(event) {
    if (typeof event.id !== "string" || !event.id.trim()) {
      throw new Error("Host tool request has an invalid call identifier");
    }
    if (typeof event.name !== "string" || !event.name.trim()) {
      throw new Error("Host tool request has an invalid tool name");
    }
    if (!isRecord(event.arguments)) {
      throw new Error("Host tool request has invalid arguments");
    }

    const tool = this.#hostTools.get(event.name);
    if (!tool) {
      return {
        ok: false,
        error: {
          code: "tool_not_available",
          message: `No JavaScript host tool is registered for ${event.name}`
        }
      };
    }
    try {
      const result = await tool.handler(event.arguments);
      // A handler that returns nothing is a void tool, matching a Java
      // handler returning null. Any other value must cross the native
      // boundary as JSON-compatible data; a value that cannot becomes
      // a structured tool failure the model can recover from, like a
      // handler exception or a timeout, instead of aborting the chat
      // at the serialization boundary.
      if (result === undefined) {
        return { ok: true, result: null };
      }
      if (isSerializableToolResult(result)) {
        return { ok: true, result };
      }
      return {
        ok: false,
        error: {
          code: "invalid_tool_result",
          message: `Host tool ${event.name} returned a result that `
            + "is not JSON-serializable"
        }
      };
    } catch (error) {
      const failure = isRecord(error) ? error : normalizeError(error);
      return {
        ok: false,
        error: {
          // Host tool failure codes are host-defined, not registry
          // codes; they cross verbatim into the tool result.
          code: typeof failure.code === "string" && failure.code
            ? failure.code
            : "tool_failed",
          message: typeof failure.message === "string" && failure.message
            ? failure.message
            : "Aither host tool failed"
        }
      };
    }
  }

  async _closeStream(streamId, token, stream) {
    const errors = [];
    try {
      await this.#enqueue(() => this.#adapter.invoke(
        this.#handle,
        "close_chat_stream",
        [streamId]
      ));
    } catch (error) {
      errors.push(this._normalizeError(error));
    }
    let unregistered = false;
    try {
      await this.#enqueue(() => this.#adapter.unregisterCancellationToken(
        this.#handle,
        token
      ));
      unregistered = true;
    } catch (error) {
      errors.push(this._normalizeError(error));
      this.#retainedTokens.add(token);
    } finally {
      if (unregistered) {
        try {
          this.#adapter.destroyCancellationToken(token);
        } catch (error) {
          errors.push(this._normalizeError(error));
        }
      }
      this.#streams.delete(stream);
    }
    throwCollectedErrors(errors, "Could not close chat stream cleanly");
  }

  _cancelStreamToken(token) {
    this.#adapter.cancelCancellationToken(token);
  }

  async #call(method, args) {
    this.#ensureRunning();
    return this.#invoke(method, args);
  }

  async #invoke(method, args) {
    let result;
    let failure;
    try {
      result = await this.#enqueue(() => this.#adapter.invoke(
        this.#handle,
        method,
        args
      ));
    } catch (error) {
      failure = this._normalizeError(error);
    }
    if (method !== methods.pollObservabilityEvents
        && method !== methods.usageSnapshot) {
      await this.#drainEvents();
    }
    if (failure) {
      throw failure;
    }
    return result;
  }

  async #drainEvents() {
    if (this.#eventHandlers.size === 0 || this.#drainingEvents) {
      return;
    }
    this.#drainingEvents = true;
    try {
      while (this.#eventHandlers.size > 0) {
        let batch;
        try {
          batch = await this.#enqueue(() => this.#adapter.invoke(
            this.#handle,
            methods.pollObservabilityEvents,
            []
          ));
        } catch {
          return;
        }
        const events = Array.isArray(batch?.events) ? batch.events : [];
        if (events.length === 0) {
          return;
        }
        for (const event of events) {
          for (const handler of [...this.#eventHandlers]) {
            try {
              await handler(event);
            } catch {
              // Observability handlers never fail the operation.
            }
          }
        }
      }
    } finally {
      this.#drainingEvents = false;
    }
  }

  #enqueue(operation) {
    const result = this.#queue.then(operation);
    this.#queue = result.catch(() => undefined);
    return result;
  }

  async #closeStreams() {
    const streams = [...this.#streams];
    const results = await Promise.allSettled(streams.map((stream) => stream.return()));
    return results
      .filter((result) => result.status === "rejected")
      .map((result) => this._normalizeError(result.reason));
  }

  #ensureCanLoadExtensions() {
    if ((this.#state !== "created" && this.#state !== "running")
        || this.#closing) {
      throw new Error(
        `Extension loading requires CREATED or RUNNING state; current state is ${this.#state}`);
    }
  }

  #ensureRunning() {
    if (this.#state !== "running" || this.#closing) {
      throw new Error(`Runtime operation requires RUNNING state; current state is ${this.#state}`);
    }
  }
}

export class Aitheron {
  #id;
  #configuration;
  #dispatch;
  #streams = new Set();
  #pendingStreams = new Set();
  #closed = false;
  #closing = false;
  #eventHandlers = new Set();
  #drainingEvents = false;
  #closePromise;
  #startPromise;
  #stopPromise;

  constructor(id, configuration, dispatch) {
    this.#id = id;
    this.#configuration = configuration;
    this.#dispatch = dispatch;
  }

  get id() {
    return this.#id;
  }

  get name() {
    return this.#configuration.name;
  }

  get instructions() {
    return this.#configuration.instructions;
  }

  get sessionId() {
    return this.#configuration.sessionId;
  }

  get contextBudget() {
    return this.#configuration.contextBudget;
  }

  get tokenCounter() {
    return this.#configuration.tokenCounter;
  }

  get compaction() {
    return this.#configuration.compaction;
  }

  get memory() {
    return this.#configuration.memory;
  }

  /**
   * Reads the accumulated estimated token usage for this Aitheron from the
   * Runtime. Resolves to null when usage is not available.
   */
  async contextUsage() {
    this.#ensureOpen();
    return this.#dispatch.contextUsage(this.#id);
  }

  /**
   * Reads the full context budget snapshot for this Aitheron: the budget,
   * accumulated usage and history, the compaction and memory
   * configuration and statistics, recent context events, the configured
   * token counter, and any recorded token counter failures. Optional
   * fields are absent when the Runtime has no value for them.
   */
  async contextUsageSnapshot() {
    this.#ensureOpen();
    return this.#dispatch.contextUsageSnapshot(this.#id);
  }

  /**
   * Send one chat turn. The optional `signal` mirrors chatStream:
   * aborting it interrupts the in-flight provider call, rejects with
   * an AbortError, and discards the incomplete turn.
   */
  async chat(message, options = {}, { signal } = {}) {
    this.#ensureOpen();
    return this.#dispatch.chat(this.#id, message, options, signal);
  }

  async chatStream(message, options = {}, streamOptions = {}) {
    this.#ensureOpen();
    const opening = this.#dispatch.chatStream(
      this.#id,
      message,
      options,
      streamOptions,
      (closedStream) => this.#streams.delete(closedStream)
    );
    this.#pendingStreams.add(opening);
    try {
      const stream = await opening;
      if (this.#closing || this.#closed) {
        await stream.return();
        throw new Error("Aitheron has been closed");
      }
      this.#streams.add(stream);
      return stream;
    } finally {
      this.#pendingStreams.delete(opening);
    }
  }

  /**
   * Run a bounded agent loop for this Aitheron's next turn. History
   * commits only when the run completes.
   */
  async run(message, options = {}) {
    const stream = await this.agentStream(message, options);
    try {
      for await (const event of stream) {
        if (event.type === "completed" || event.type === "stopped") {
          return event.result;
        }
      }
      throw new Error("Aitheron agent stream ended without a terminal event");
    } finally {
      await stream.return();
    }
  }

  async agentStream(message, options = {}) {
    this.#ensureOpen();
    const opening = this.#dispatch.agentStream(
      this.#id,
      message,
      options,
      (closedStream) => this.#streams.delete(closedStream)
    );
    this.#pendingStreams.add(opening);
    try {
      const stream = await opening;
      if (this.#closing || this.#closed) {
        await stream.return();
        throw new Error("Aitheron has been closed");
      }
      this.#streams.add(stream);
      return stream;
    } finally {
      this.#pendingStreams.delete(opening);
    }
  }

  /**
   * Explicitly writes one long-term memory fact for this Aitheron and
   * resolves to the deterministic memory document ID. This is the only
   * way memory is written: chat turns are never remembered silently.
   * Remembering the same fact again upserts the same document instead
   * of duplicating it.
   */
  async remember(text, { signal } = {}) {
    this.#ensureOpen();
    if (typeof text !== "string" || !text.trim()) {
      throw new TypeError("Aitheron memory text must be a non-empty string");
    }
    return this.#dispatch.remember(this.#id, text, signal);
  }

  async clearHistory() {
    this.#ensureOpen();
    return this.#dispatch.clearHistory(this.#id);
  }

  async close() {
    if (this.#closePromise) {
      return this.#closePromise;
    }
    if (this.#closed) {
      return;
    }

    this.#closing = true;
    this.#closePromise = (async () => {
      this.#dispatch.cancelActive?.(this.#id);
      const pendingResults = await Promise.allSettled([...this.#pendingStreams]);
      const results = await Promise.allSettled(
        [...this.#streams].map((stream) => stream.return())
      );
      const errors = results
        .filter((result) => result.status === "rejected")
        .map((result) => normalizeError(result.reason));
      errors.unshift(
        ...pendingResults
          .filter((result) => result.status === "rejected")
          .map((result) => normalizeError(result.reason))
      );
      try {
        await this.#dispatch.destroy(this.#id);
      } catch (error) {
        errors.push(normalizeError(error));
      } finally {
        this.#closed = true;
        this.#streams.clear();
      }
      throwCollectedErrors(errors, "Aitheron shutdown failed");
    })();
    return this.#closePromise;
  }

  #ensureOpen() {
    if (this.#closed || this.#closing) {
      throw new Error("Aitheron has been closed");
    }
  }
}

/**
 * Validates the observability host configuration and returns the Runtime
 * form. Prices are host-supplied only; the Runtime ships no provider
 * pricing, and cost stays absent when no table is configured.
 */
function normalizeObservability(observability) {
  if (!isRecord(observability)) {
    throw new TypeError("observability must be an object");
  }
  for (const key of Object.keys(observability)) {
    if (!["enabled", "include_payloads", "max_events", "prices"]
        .includes(key)) {
      throw new TypeError(
        `observability contains an unsupported option: ${key}. `
          + "Supported options: enabled, include_payloads, max_events, "
          + "prices");
    }
  }
  const normalized = {};
  for (const key of ["enabled", "include_payloads"]) {
    if (observability[key] !== undefined) {
      if (typeof observability[key] !== "boolean") {
        throw new TypeError(`observability.${key} must be a boolean`);
      }
      normalized[key] = observability[key];
    }
  }
  if (observability.max_events !== undefined) {
    validateToolLimit(observability.max_events, "observability.max_events", 65536);
    normalized.max_events = observability.max_events;
  }
  if (observability.prices !== undefined) {
    normalized.prices = normalizePriceTable(observability.prices);
  }
  return normalized;
}

function normalizePriceTable(prices) {
  if (!isRecord(prices)) {
    throw new TypeError("observability.prices must be an object");
  }
  for (const key of Object.keys(prices)) {
    if (key !== "currency" && key !== "models") {
      throw new TypeError(
        `observability.prices contains an unsupported option: ${key}`);
    }
  }
  if (typeof prices.currency !== "string" || !prices.currency.trim()
      || prices.currency.length > 16) {
    throw new TypeError(
      "observability.prices.currency must be a non-empty string "
        + "of at most 16 characters");
  }
  if (!Array.isArray(prices.models) || prices.models.length === 0
      || prices.models.length > 128) {
    throw new TypeError(
      "observability.prices.models must be an array of 1 to 128 entries");
  }
  const seen = new Set();
  const models = prices.models.map((entry, index) => {
    const label = `observability.prices.models[${index}]`;
    if (!isRecord(entry)) {
      throw new TypeError(`${label} must be an object`);
    }
    for (const key of Object.keys(entry)) {
      if (!["provider", "model", "prompt_per_million",
        "completion_per_million"].includes(key)) {
        throw new TypeError(`${label} contains an unsupported option: ${key}`);
      }
    }
    if (entry.provider !== undefined
        && (typeof entry.provider !== "string" || !entry.provider.trim()
          || entry.provider.length > 128)) {
      throw new TypeError(`${label}.provider must be a non-empty string`);
    }
    if (typeof entry.model !== "string" || !entry.model.trim()
        || entry.model.length > 256) {
      throw new TypeError(`${label}.model must be a non-empty string`);
    }
    for (const key of ["prompt_per_million", "completion_per_million"]) {
      if (typeof entry[key] !== "number" || !Number.isFinite(entry[key])
          || entry[key] < 0) {
        throw new TypeError(
          `${label}.${key} must be a finite non-negative number`);
      }
    }
    const identity = `${entry.provider ?? ""}\0${entry.model}`;
    if (seen.has(identity)) {
      throw new TypeError(
        `${label} duplicates an earlier price entry for the same `
          + "provider and model");
    }
    seen.add(identity);
    return {
      ...(entry.provider !== undefined ? { provider: entry.provider } : {}),
      model: entry.model,
      prompt_per_million: entry.prompt_per_million,
      completion_per_million: entry.completion_per_million
    };
  });
  return { currency: prices.currency, models };
}

// Mirrors the Runtime configuration validation so an invalid tool limit
// fails at createRuntime instead of inside the native boundary.
function validateToolLimit(value, fieldName, maximum) {
  if (value !== undefined
      && (!Number.isSafeInteger(value) || value <= 0 || value > maximum)) {
    throw new TypeError(
      `${fieldName} must be a positive integer no greater than ${maximum}`
    );
  }
}

/**
 * Validates a token counter spec and returns the Runtime form: a registered
 * counter name, or `{ bytes_per_token }` for a fixed byte ratio. A host
 * function cannot cross the native boundary; register a Lua counter through
 * an extension and select it by name instead. Accepts both the camelCase
 * Aitheron form (`{ bytesPerToken }`) and the snake_case host configuration
 * form (`{ bytes_per_token }`).
 */
function normalizeTokenCounter(tokenCounter, fieldName) {
  if (typeof tokenCounter === "string") {
    if (!tokenCounter.trim()) {
      throw new TypeError(`Aitheron ${fieldName} name must be a non-empty string`);
    }
    return tokenCounter;
  }
  if (isRecord(tokenCounter)) {
    const bytesPerToken = tokenCounter.bytesPerToken
      ?? tokenCounter.bytes_per_token;
    const keys = Object.keys(tokenCounter);
    if (keys.length !== 1
        || (keys[0] !== "bytesPerToken" && keys[0] !== "bytes_per_token")) {
      throw new TypeError(
        `Aitheron ${fieldName} must be a registered counter name or { bytesPerToken }`
      );
    }
    if (typeof bytesPerToken !== "number"
        || !Number.isFinite(bytesPerToken)
        || bytesPerToken <= 0) {
      throw new TypeError(
        `Aitheron ${fieldName}.bytesPerToken must be a finite positive number`
      );
    }
    return { bytes_per_token: bytesPerToken };
  }
  throw new TypeError(
    `Aitheron ${fieldName} must be a registered counter name or { bytesPerToken }`
  );
}

const compactionSummarizationModes = new Set([
  "provider",
  "deterministic",
  "off"
]);

const memoryWritePolicies = new Set(["explicit", "off"]);

/**
 * Validates a compaction policy and returns the Runtime form. Declaring
 * the policy enables compaction unless `enabled` is explicitly false;
 * unknown keys are rejected here instead of reaching the Runtime, which
 * rejects unsupported options.
 */
function normalizeCompaction(compaction) {
  if (!isRecord(compaction)) {
    throw new TypeError("Aitheron compaction must be an object");
  }
  for (const key of Object.keys(compaction)) {
    if (key !== "enabled" && key !== "summarization"
        && key !== "keepRecentTurns") {
      throw new TypeError(
        `Aitheron compaction contains an unsupported option: ${key}. `
          + "Supported options: enabled, summarization, keepRecentTurns");
    }
  }
  const normalized = {};
  if (compaction.enabled !== undefined) {
    if (typeof compaction.enabled !== "boolean") {
      throw new TypeError("Aitheron compaction.enabled must be a boolean");
    }
    normalized.enabled = compaction.enabled;
  }
  if (compaction.summarization !== undefined) {
    if (!compactionSummarizationModes.has(compaction.summarization)) {
      throw new TypeError(
        'Aitheron compaction.summarization must be "provider", '
          + '"deterministic", or "off"');
    }
    normalized.summarization = compaction.summarization;
  }
  if (compaction.keepRecentTurns !== undefined) {
    if (!Number.isSafeInteger(compaction.keepRecentTurns)
        || compaction.keepRecentTurns < 0) {
      throw new TypeError(
        "Aitheron compaction.keepRecentTurns must be a non-negative integer");
    }
    normalized.keep_recent_turns = compaction.keepRecentTurns;
  }
  return normalized;
}

/**
 * Validates a long-term memory policy and returns the Runtime form.
 * Declaring the policy enables memory unless `enabled` is explicitly
 * false; unknown keys are rejected here instead of reaching the
 * Runtime, which rejects unsupported options.
 */
function normalizeMemory(memory) {
  if (!isRecord(memory)) {
    throw new TypeError("Aitheron memory must be an object");
  }
  for (const key of Object.keys(memory)) {
    if (key !== "enabled" && key !== "writePolicy"
        && key !== "retrieveLimit") {
      throw new TypeError(
        `Aitheron memory contains an unsupported option: ${key}. `
          + "Supported options: enabled, writePolicy, retrieveLimit");
    }
  }
  const normalized = {};
  if (memory.enabled !== undefined) {
    if (typeof memory.enabled !== "boolean") {
      throw new TypeError("Aitheron memory.enabled must be a boolean");
    }
    normalized.enabled = memory.enabled;
  }
  if (memory.writePolicy !== undefined) {
    if (!memoryWritePolicies.has(memory.writePolicy)) {
      throw new TypeError(
        'Aitheron memory.writePolicy must be "explicit" or "off"');
    }
    normalized.write_policy = memory.writePolicy;
  }
  if (memory.retrieveLimit !== undefined) {
    if (!Number.isSafeInteger(memory.retrieveLimit)
        || memory.retrieveLimit <= 0) {
      throw new TypeError(
        "Aitheron memory.retrieveLimit must be a positive integer");
    }
    normalized.retrieve_limit = memory.retrieveLimit;
  }
  return normalized;
}

const aitheronConfigurationKeys = new Set([
  "name",
  "instructions",
  "sessionId",
  "provider",
  "providerOptions",
  "tools",
  "contextBudget",
  "tokenCounter",
  "compaction",
  "memory"
]);

function normalizeAitheronConfiguration(configuration) {
  if (!isRecord(configuration)) {
    throw new TypeError("Aitheron configuration must be an object");
  }
  for (const key of Object.keys(configuration)) {
    if (!aitheronConfigurationKeys.has(key)) {
      throw new TypeError(
        `Unknown Aitheron configuration option: ${key}. `
          + "Supported options: "
          + [...aitheronConfigurationKeys].join(", "));
    }
  }
  if (typeof configuration.name !== "string" || !configuration.name.trim()) {
    throw new TypeError("Aitheron name must be a non-empty string");
  }
  if (configuration.instructions !== undefined
      && typeof configuration.instructions !== "string") {
    throw new TypeError("Aitheron instructions must be a string");
  }
  if (configuration.sessionId !== undefined
      && (typeof configuration.sessionId !== "string"
        || !configuration.sessionId.trim())) {
    throw new TypeError("Aitheron sessionId must be a non-empty string");
  }
  if (configuration.provider !== undefined
      && (typeof configuration.provider !== "string"
        || !configuration.provider.trim())) {
    throw new TypeError("Aitheron provider must be a non-empty string");
  }
  if (configuration.tools !== undefined
      && !Array.isArray(configuration.tools)) {
    throw new TypeError("Aitheron tools must be an array of strings");
  }

  const instructions = configuration.instructions ?? "";
  const normalized = { name: configuration.name, instructions };
  if (configuration.sessionId !== undefined) {
    normalized.session_id = configuration.sessionId;
  }
  if (configuration.provider !== undefined) {
    normalized.provider = configuration.provider;
  }
  if (configuration.providerOptions !== undefined) {
    normalized.provider_options = configuration.providerOptions;
  }
  if (configuration.tools !== undefined) {
    normalized.tools = configuration.tools;
  }
  if (configuration.contextBudget !== undefined) {
    if (typeof configuration.contextBudget !== "number"
        || configuration.contextBudget <= 0) {
      throw new TypeError("Aitheron contextBudget must be a positive number");
    }
    normalized.context_budget = configuration.contextBudget;
  }
  if (configuration.tokenCounter !== undefined) {
    normalized.token_counter = normalizeTokenCounter(
      configuration.tokenCounter,
      "tokenCounter"
    );
  }
  if (configuration.compaction !== undefined) {
    normalized.compaction = normalizeCompaction(configuration.compaction);
    if (normalized.compaction.enabled !== false
        && configuration.contextBudget === undefined) {
      throw new TypeError(
        "Aitheron compaction requires contextBudget when enabled");
    }
  }
  if (configuration.memory !== undefined) {
    normalized.memory = normalizeMemory(configuration.memory);
    if (normalized.memory.enabled !== false
        && configuration.sessionId === undefined) {
      throw new TypeError(
        "Aitheron memory requires a stable sessionId when enabled");
    }
  }
  return {
    normalized,
    publicConfiguration: {
      name: configuration.name,
      instructions,
      sessionId: configuration.sessionId,
      provider: configuration.provider,
      providerOptions: configuration.providerOptions,
      tools: configuration.tools,
      contextBudget: configuration.contextBudget,
      tokenCounter: configuration.tokenCounter,
      compaction: configuration.compaction,
      memory: configuration.memory
    }
  };
}

function normalizeHostTools(tools) {
  if (tools === undefined) {
    return new Map();
  }
  if (!Array.isArray(tools)) {
    throw new TypeError("tools must be an array");
  }
  const normalized = new Map();
  for (const tool of tools) {
    if (!isRecord(tool)
        || typeof tool.name !== "string"
        || !tool.name.trim()) {
      throw new TypeError("Each host tool must have a non-empty name");
    }
    if (typeof tool.handler !== "function") {
      throw new TypeError(`Host tool '${tool.name}' must provide a handler`);
    }
    if (!isRecord(tool.inputSchema)
        || tool.inputSchema.type !== "object") {
      throw new TypeError(`Host tool '${tool.name}' inputSchema must have type 'object'`);
    }
    if (normalized.has(tool.name)) {
      throw new TypeError(`Host tool '${tool.name}' is already registered`);
    }
    const timeoutMs = tool.timeoutMs ?? 30000;
    if (!Number.isSafeInteger(timeoutMs) || timeoutMs <= 0) {
      throw new TypeError(`Host tool '${tool.name}' timeoutMs must be positive`);
    }
    normalized.set(tool.name, {
      handler: tool.handler,
      descriptor: {
        name: tool.name,
        ...(typeof tool.description === "string"
          ? { description: tool.description }
          : {}),
        input_schema: tool.inputSchema,
        timeout_ms: timeoutMs
      }
    });
  }
  return normalized;
}

function isRecord(value) {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

// An empty Lua table crosses the native boundary as an empty object,
// so an empty result list arrives here as {} instead of [].
function normalizeResultList(result, operation) {
  if (Array.isArray(result)) {
    return result;
  }
  if (isRecord(result) && Object.keys(result).length === 0) {
    return [];
  }
  throw new Error(`Runtime returned an invalid ${operation} result`);
}

// Mirrors what the native boundary accepts: null, booleans, finite
// numbers, strings without NUL, arrays, and objects with string keys,
// nested at most 60 levels without cycles (the native boundary allows
// 64 including the result envelope). Getters that throw make the result
// invalid rather than propagating into the dispatch path.
function isSerializableToolResult(value, ancestors = new Set(), depth = 0) {
  if (value === null || typeof value === "boolean") {
    return true;
  }
  if (typeof value === "number") {
    return Number.isFinite(value);
  }
  if (typeof value === "string") {
    return !value.includes("\0");
  }
  if (typeof value !== "object" || depth > 60 || ancestors.has(value)) {
    return false;
  }
  ancestors.add(value);
  try {
    if (Array.isArray(value)) {
      for (let index = 0; index < value.length; index += 1) {
        if (!isSerializableToolResult(value[index], ancestors, depth + 1)) {
          return false;
        }
      }
      return true;
    }
    return Object.entries(value).every(([key, item]) =>
      !key.includes("\0")
      && isSerializableToolResult(item, ancestors, depth + 1));
  } catch {
    return false;
  } finally {
    ancestors.delete(value);
  }
}

function throwCollectedErrors(errors, message) {
  const failures = errors.filter(Boolean);
  if (failures.length === 1) {
    throw failures[0];
  }
  if (failures.length > 1) {
    throw new AggregateError(failures, message);
  }
}

function assertAbortSignal(signal) {
  if (signal !== undefined
      && (signal === null
        || typeof signal.addEventListener !== "function"
        || typeof signal.removeEventListener !== "function"
        || typeof signal.aborted !== "boolean")) {
    throw new TypeError("signal must be an AbortSignal");
  }
}

function createAbortError(reason) {
  const error = new Error("The operation was aborted", { cause: reason });
  error.name = "AbortError";
  error.code = "ABORT_ERR";
  return error;
}

const agentOptionKeys = new Set([
  "maxSteps",
  "maxToolCalls",
  "maxTotalTokens",
  "maxDurationMs",
  "approval",
  "toolRetries",
  "onEvent",
  "chatOptions",
  "signal"
]);

// Runtime names of the agent policy keys. A chatOptions entry using one
// would silently overwrite the declared agent policy when both merge
// into the Runtime options table, so it is rejected instead.
const agentRuntimeOptionKeys = new Set([
  "max_steps",
  "max_tool_calls",
  "max_total_tokens",
  "max_duration_ms",
  "approval",
  "tool_retries",
  "on_event"
]);

/**
 * Validate agent-loop options and split host callbacks from the policy
 * that crosses into the Runtime. Unknown keys fail fast so a typo in a
 * limit cannot silently widen the run.
 */
function normalizeAgentOptions(options) {
  if (options === undefined) {
    options = {};
  }
  if (!isRecord(options)) {
    throw new TypeError("Agent run options must be an object");
  }
  for (const key of Object.keys(options)) {
    if (!agentOptionKeys.has(key)) {
      throw new TypeError(
        `Unknown agent run option: ${key}. Supported options: `
          + [...agentOptionKeys].join(", ")
      );
    }
  }
  const runtimeOptions = {};
  const integerOption = (name, runtimeName, minimum) => {
    const value = options[name];
    if (value === undefined) {
      return;
    }
    if (!Number.isSafeInteger(value) || value < minimum) {
      throw new TypeError(
        `Agent run ${name} must be an integer no less than ${minimum}`
      );
    }
    runtimeOptions[runtimeName] = value;
  };
  integerOption("maxSteps", "max_steps", 1);
  integerOption("maxToolCalls", "max_tool_calls", 0);
  integerOption("maxTotalTokens", "max_total_tokens", 1);
  integerOption("maxDurationMs", "max_duration_ms", 1);

  let approvalHandler;
  if (options.approval !== undefined) {
    const approval = options.approval;
    if (!isRecord(approval)) {
      throw new TypeError("Agent run approval must be an object");
    }
    for (const key of Object.keys(approval)) {
      if (key !== "tools" && key !== "timeoutMs" && key !== "handler") {
        throw new TypeError(`Unknown approval option: ${key}`);
      }
    }
    const tools = approval.tools ?? [];
    if (!Array.isArray(tools)
        || tools.some((name) => typeof name !== "string" || !name.trim())) {
      throw new TypeError("approval.tools must be an array of tool names");
    }
    if (approval.timeoutMs !== undefined
        && (!Number.isSafeInteger(approval.timeoutMs)
          || approval.timeoutMs < 1)) {
      throw new TypeError("approval.timeoutMs must be a positive integer");
    }
    if (approval.handler !== undefined
        && typeof approval.handler !== "function") {
      throw new TypeError("approval.handler must be a function");
    }
    if (tools.length > 0 && typeof approval.handler !== "function") {
      throw new TypeError(
        "approval.tools requires an approval.handler in the JavaScript SDK"
      );
    }
    approvalHandler = approval.handler;
    runtimeOptions.approval = {
      tools,
      ...(approval.timeoutMs !== undefined
        ? { timeout_ms: approval.timeoutMs }
        : {})
    };
  }
  if (options.toolRetries !== undefined) {
    if (!isRecord(options.toolRetries)) {
      throw new TypeError(
        "toolRetries must be an object mapping tool names to retry counts"
      );
    }
    for (const [name, retries] of Object.entries(options.toolRetries)) {
      if (!Number.isSafeInteger(retries) || retries < 0) {
        throw new TypeError(
          `toolRetries.${name} must be a non-negative integer`
        );
      }
    }
    runtimeOptions.tool_retries = options.toolRetries;
  }
  if (options.onEvent !== undefined
      && typeof options.onEvent !== "function") {
    throw new TypeError("Agent run onEvent must be a function");
  }
  if (options.chatOptions !== undefined) {
    if (!isRecord(options.chatOptions)) {
      throw new TypeError("Agent run chatOptions must be an object");
    }
    for (const [key, value] of Object.entries(options.chatOptions)) {
      if (key.startsWith("_aither_")) {
        throw new TypeError(`Chat option ${key} is reserved for the Runtime`);
      }
      if (agentRuntimeOptionKeys.has(key)) {
        throw new TypeError(
          `Chat option ${key} is an agent run option; `
            + "set it on the agent run options, not in chatOptions");
      }
      runtimeOptions[key] = value;
    }
  }
  return {
    runtimeOptions,
    approvalHandler,
    onEvent: options.onEvent,
    signal: options.signal
  };
}

/**
 * Ask the host approval handler for one tool call, bounded by the
 * approval timeout. A handler exception, an invalid decision, or a
 * timeout denies the tool; approval is never granted by default.
 */
async function decideApproval(handler, approval, step, signal) {
  if (typeof handler !== "function") {
    return {
      approved: false,
      code: "approval_handler_error",
      reason: `No approval handler is registered for tool ${approval.name}`
    };
  }
  const request = {
    id: approval.id,
    name: approval.name,
    arguments: approval.arguments,
    step,
    timeoutMs: approval.timeout_ms
  };
  let timer;
  try {
    const decision = await Promise.race([
      Promise.resolve().then(() => handler(request)),
      new Promise((resolve) => {
        timer = setTimeout(() => resolve({
          approved: false,
          code: "approval_timeout",
          reason: `Approval for tool ${approval.name} timed out`
        }), approval.timeout_ms);
      })
    ]);
    if (signal?.aborted) {
      return {
        approved: false,
        code: "approval_denied",
        reason: "Agent run was aborted during approval"
      };
    }
    if (typeof decision === "boolean") {
      return { approved: decision };
    }
    if (isRecord(decision) && typeof decision.approved === "boolean") {
      return {
        approved: decision.approved,
        ...(typeof decision.reason === "string"
          ? { reason: decision.reason }
          : {})
      };
    }
    return {
      approved: false,
      code: "approval_handler_error",
      reason: `Approval handler for tool ${approval.name} returned `
        + "an invalid decision"
    };
  } catch (error) {
    const failure = normalizeError(error);
    return {
      approved: false,
      code: "approval_handler_error",
      reason: `Approval handler failed for tool ${approval.name}: `
        + failure.message
    };
  } finally {
    clearTimeout(timer);
  }
}

function normalizeAgentResult(result) {
  if (!isRecord(result) || typeof result.stop_reason !== "string") {
    throw new Error("Runtime returned an invalid agent run result");
  }
  return {
    stopReason: result.stop_reason,
    steps: result.steps,
    toolCalls: result.tool_calls,
    response: result.response ?? null,
    lastResponse: result.last_response ?? null,
    toolMessages: result.tool_messages ?? [],
    messages: result.messages ?? [],
    usage: result.usage ?? null,
    error: result.error
      ? {
          code: resolveErrorCode(result.error.code),
          rawCode: typeof result.error.code === "string"
            ? result.error.code
            : "unknown",
          category: AITHER_ERROR_CODES[
            resolveErrorCode(result.error.code)].category,
          retryable: AITHER_ERROR_CODES[
            resolveErrorCode(result.error.code)].retryable,
          message: result.error.message,
          tool: result.error.tool ?? null,
          callId: result.error.call_id ?? null
        }
      : null
  };
}

function normalizeAgentEvent(event) {
  switch (event.type) {
    case "step_started":
      return { type: event.type, step: event.step };
    case "step_completed":
      return {
        type: event.type,
        step: event.step,
        toolCalls: event.tool_calls,
        finishReason: event.finish_reason ?? null
      };
    case "tool_call_started":
      return {
        type: event.type,
        step: event.step,
        id: event.id,
        name: event.name,
        attempt: event.attempt
      };
    case "tool_call_finished":
      return {
        type: event.type,
        step: event.step,
        id: event.id,
        name: event.name,
        attempt: event.attempt,
        ok: event.ok,
        durationMs: event.duration_ms,
        errorCode: event.error_code == null
          ? null
          : resolveErrorCode(event.error_code)
      };
    case "approval_requested":
      return {
        type: event.type,
        step: event.step,
        approvals: (event.approvals ?? []).map((approval) => ({
          id: approval.id,
          name: approval.name,
          arguments: approval.arguments,
          timeoutMs: approval.timeout_ms
        }))
      };
    case "completed":
      return {
        type: event.type,
        response: event.response,
        result: normalizeAgentResult(event.result)
      };
    case "stopped":
      return { type: event.type, result: normalizeAgentResult(event.result) };
    default:
      throw new Error(`Unsupported agent stream event type: ${event.type}`);
  }
}
