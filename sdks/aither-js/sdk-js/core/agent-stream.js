import { createAbortError } from "./errors.js";

/**
 * Pull-based stream of agent-loop step events. Host tool batches and
 * approval batches are dispatched internally through the registered
 * handlers, matching ChatStream; consumers see step, tool lifecycle,
 * and terminal events. The terminal event is `completed` or `stopped`
 * and carries the normalized run result.
 */
export class AgentStream {
  #runtime;
  #streamId;
  #token;
  #signal;
  #onClose;
  #onEvent;
  #approvalHandler;
  #closed = false;
  #abortListener;
  #closePromise;

  constructor(runtime, streamId, token, signal, onClose, options = {}) {
    this.#runtime = runtime;
    this.#streamId = streamId;
    this.#token = token;
    this.#signal = signal;
    this.#onClose = onClose;
    this.#onEvent = options.onEvent;
    this.#approvalHandler = options.approvalHandler;
    if (signal) {
      this.#abortListener = () => runtime._cancelStreamToken(token);
      signal.addEventListener("abort", this.#abortListener, { once: true });
      if (signal.aborted) {
        this.#abortListener();
      }
    }
  }

  [Symbol.asyncIterator]() {
    return this;
  }

  // onEvent is an observer, matching observability handlers: a
  // throwing observer never fails the run, blocks an approval or host
  // dispatch, or destroys a terminal event that already exists.
  #notify(event) {
    if (!this.#onEvent) {
      return;
    }
    try {
      this.#onEvent(event);
    } catch {
      // Observer failures are isolated from the run.
    }
  }

  async next() {
    if (this.#closed) {
      return { done: true, value: undefined };
    }
    if (this.#signal?.aborted) {
      await this.return();
      throw createAbortError(this.#signal.reason);
    }

    try {
      let event = await this.#runtime._nextStream(this.#streamId);
      while (event
          && (event.type === "tool_calls_requested"
            || event.type === "approval_requested")) {
        if (event.type === "approval_requested") {
          this.#notify(this.#runtime._normalizeAgentEvent(event));
        }
        await this.#runtime._dispatchAgentStreamEvent(
          this.#streamId,
          event,
          this.#approvalHandler,
          this.#signal
        );
        if (this.#signal?.aborted) {
          throw createAbortError(this.#signal.reason);
        }
        event = await this.#runtime._nextStream(this.#streamId);
      }
      if (event === null || event === undefined) {
        await this.return();
        return { done: true, value: undefined };
      }
      const normalized = this.#runtime._normalizeAgentEvent(event);
      this.#notify(normalized);
      if (event.type === "completed" || event.type === "stopped") {
        await this.return();
      }
      return { done: false, value: normalized };
    } catch (error) {
      await this.return().catch((closeError) => {
        throw new AggregateError(
          [this.#runtime._normalizeError(error), this.#runtime._normalizeError(closeError)],
          "Agent stream failed and cleanup also failed"
        );
      });
      if (this.#signal?.aborted) {
        throw createAbortError(this.#signal.reason);
      }
      throw this.#runtime._normalizeError(error);
    }
  }

  async return() {
    if (this.#closePromise) {
      await this.#closePromise;
      return { done: true, value: undefined };
    }
    this.#closed = true;
    this.#signal?.removeEventListener("abort", this.#abortListener);
    this.#runtime._cancelStreamToken(this.#token);
    this.#closePromise = (async () => {
      try {
        await this.#runtime._closeStream(
          this.#streamId,
          this.#token,
          this
        );
      } finally {
        this.#onClose?.(this);
      }
    })();
    await this.#closePromise;
    return { done: true, value: undefined };
  }

  async cancel() {
    this.#runtime._cancelStreamToken(this.#token);
    return this.return();
  }
}
