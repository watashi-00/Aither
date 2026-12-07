import { ChatStream } from "./chat-stream.js";
import { normalizeError } from "./errors.js";

const methods = {
  chat: "chat",
  embed: "embed",
  embedMany: "embed_many",
  indexDocuments: "index_documents",
  deleteDocuments: "delete_documents",
  retrieve: "retrieve",
  loadExtension: "load_extension",
  loadExtensions: "load_extensions",
  invokeExtension: "invoke_extension",
  extensionCapabilities: "extension_capabilities",
  invokeExtensionCapability: "invoke_extension_capability"
};

export class AitherRuntime {
  #adapter;
  #handle;
  #state = "created";
  #queue = Promise.resolve();
  #streams = new Set();
  #retainedTokens = new Set();
  #closing = false;
  #closePromise;

  constructor(adapter, handle) {
    this.#adapter = adapter;
    this.#handle = handle;
  }

  static async create(hostConfiguration, { adapter } = {}) {
    if (!isRecord(hostConfiguration)) {
      throw new TypeError("hostConfiguration must be an object");
    }
    if (!adapter || typeof adapter.create !== "function"
        || typeof adapter.invoke !== "function"
        || typeof adapter.close !== "function") {
      throw new TypeError("adapter must implement create, invoke, and close");
    }
    const handle = await adapter.create(hostConfiguration);
    return new AitherRuntime(adapter, handle);
  }

  get status() {
    return this.#state;
  }

  async start() {
    if (this.#state !== "created" || this.#closing) {
      throw new Error(`Runtime cannot start from ${this.#state}`);
    }
    this.#state = "starting";
    try {
      await this.#enqueue(() => this.#adapter.invoke(this.#handle, "start", []));
      this.#state = "running";
      return this;
    } catch (error) {
      this.#state = "created";
      throw normalizeError(error);
    }
  }

  async stop() {
    this.#ensureRunning();
    this.#state = "stopping";
    const cleanupErrors = await this.#closeStreams();
    let stopError;
    try {
      await this.#enqueue(() => this.#adapter.invoke(this.#handle, "stop", []));
    } catch (error) {
      stopError = normalizeError(error);
    } finally {
      this.#state = "stopped";
    }
    throwCollectedErrors(
      [stopError, ...cleanupErrors],
      "Runtime shutdown failed"
    );
  }

  async close() {
    if (this.#closePromise) {
      return this.#closePromise;
    }
    if (this.#state === "closed") {
      return;
    }

    this.#closing = true;
    this.#closePromise = (async () => {
      const errors = await this.#closeStreams();
      await this.#queue;
      errors.push(...await this.#closeStreams());
      if (this.#state === "running") {
        this.#state = "stopping";
        try {
          await this.#enqueue(() => this.#adapter.invoke(this.#handle, "stop", []));
        } catch (error) {
          errors.push(normalizeError(error));
        }
      }
      this.#state = "closed";
      let handleClosed = false;
      try {
        await this.#enqueue(() => this.#adapter.close(this.#handle));
        handleClosed = true;
      } catch (error) {
        errors.push(normalizeError(error));
      }
      if (handleClosed) {
        for (const token of this.#retainedTokens) {
          try {
            this.#adapter.destroyCancellationToken(token);
            this.#retainedTokens.delete(token);
          } catch (error) {
            errors.push(normalizeError(error));
          }
        }
      }
      throwCollectedErrors(errors, "Runtime close failed");
    })();
    return this.#closePromise;
  }

  async invoke(method, args = []) {
    this.#ensureRunning();
    if (typeof method !== "string" || method.length === 0 || !Array.isArray(args)) {
      throw new TypeError("invoke requires a method name and argument array");
    }
    return this.#invoke(method, args);
  }

  async chat(messages, options = {}) {
    return this.#call(methods.chat, [messages, options]);
  }

  async embed(input) {
    return this.#call(methods.embed, [input]);
  }

  async embedMany(inputs) {
    return this.#call(methods.embedMany, [inputs]);
  }

  async indexDocuments(documents) {
    return this.#call(methods.indexDocuments, [documents]);
  }

  async deleteDocuments(documentIds) {
    return this.#call(methods.deleteDocuments, [documentIds]);
  }

  async retrieve(query, options = {}) {
    return this.#call(methods.retrieve, [query, options]);
  }

  async chatStream(messages, options = {}, { signal } = {}) {
    this.#ensureRunning();
    if (signal?.aborted) {
      throw createAbortError(signal.reason);
    }
    if (typeof this.#adapter.createCancellationToken !== "function"
        || typeof this.#adapter.registerCancellationToken !== "function"
        || typeof this.#adapter.unregisterCancellationToken !== "function"
        || typeof this.#adapter.cancelCancellationToken !== "function"
        || typeof this.#adapter.destroyCancellationToken !== "function") {
      throw new TypeError("The selected adapter does not support stream cancellation");
    }

    const token = this.#adapter.createCancellationToken(this.#handle);
    let registered = false;
    try {
      return await this.#enqueue(async () => {
        let streamId;
        try {
          await this.#adapter.registerCancellationToken(this.#handle, token);
          registered = true;
          this.#ensureRunning();
          const streamOptions = { ...options, _aither_cancel_token: token.id };
          streamId = await this.#adapter.invoke(
            this.#handle,
            "open_chat_stream",
            [messages, streamOptions]
          );
          this.#ensureRunning();
          if (!Number.isSafeInteger(streamId) || streamId <= 0) {
            throw new Error("Runtime returned an invalid chat stream identifier");
          }
          const stream = new ChatStream(this, streamId, token, signal);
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
              cleanupErrors.push(normalizeError(cleanupError));
            }
          }
          if (registered) {
            try {
              await this.#adapter.unregisterCancellationToken(this.#handle, token);
              registered = false;
            } catch (cleanupError) {
              cleanupErrors.push(normalizeError(cleanupError));
            }
          }
          if (cleanupErrors.length > 0) {
            throw new AggregateError(
              [normalizeError(error), ...cleanupErrors],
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
          cleanupErrors.push(normalizeError(cleanupError));
        }
      }
      if (cleanupErrors.length > 0) {
        throw new AggregateError(
          [normalizeError(error), ...cleanupErrors],
          "Could not open chat stream or release its cancellation token"
        );
      }
      throw normalizeError(error);
    }
  }

  async loadExtension(...args) {
    return this.#call(methods.loadExtension, args);
  }

  async loadExtensions(...args) {
    return this.#call(methods.loadExtensions, args);
  }

  async invokeExtension(...args) {
    return this.#call(methods.invokeExtension, args);
  }

  async extensionCapabilities() {
    return this.#call(methods.extensionCapabilities, []);
  }

  async invokeExtensionCapability(...args) {
    return this.#call(methods.invokeExtensionCapability, args);
  }

  async _nextStream(streamId) {
    this.#ensureRunning();
    return this.#invoke("next_chat_stream", [streamId]);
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
      errors.push(normalizeError(error));
    }
    let unregistered = false;
    try {
      await this.#enqueue(() => this.#adapter.unregisterCancellationToken(
        this.#handle,
        token
      ));
      unregistered = true;
    } catch (error) {
      errors.push(normalizeError(error));
      this.#retainedTokens.add(token);
    } finally {
      if (unregistered) {
        try {
          this.#adapter.destroyCancellationToken(token);
        } catch (error) {
          errors.push(normalizeError(error));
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
    try {
      return await this.#enqueue(() => this.#adapter.invoke(
        this.#handle,
        method,
        args
      ));
    } catch (error) {
      throw normalizeError(error);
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
      .map((result) => normalizeError(result.reason));
  }

  #ensureRunning() {
    if (this.#state !== "running" || this.#closing) {
      throw new Error(`Runtime operation requires RUNNING state; current state is ${this.#state}`);
    }
  }
}

function isRecord(value) {
  return value !== null && typeof value === "object" && !Array.isArray(value);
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

function createAbortError(reason) {
  const error = new Error("The operation was aborted", { cause: reason });
  error.name = "AbortError";
  error.code = "ABORT_ERR";
  return error;
}
