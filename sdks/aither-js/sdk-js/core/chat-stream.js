import { createAbortError } from "./errors.js";

export class ChatStream {
  #runtime;
  #streamId;
  #token;
  #signal;
  #onClose;
  #closed = false;
  #abortListener;
  #closePromise;

  constructor(runtime, streamId, token, signal, onClose) {
    this.#runtime = runtime;
    this.#streamId = streamId;
    this.#token = token;
    this.#signal = signal;
    this.#onClose = onClose;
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
      while (event && event.type === "tool_call_requested") {
        await this.#runtime._dispatchHostToolStreamEvent(this.#streamId, event);
        event = await this.#runtime._nextStream(this.#streamId);
      }
      if (event === null || event === undefined) {
        await this.return();
        return { done: true, value: undefined };
      }
      if (event.type === "completed") {
        await this.return();
      }
      return { done: false, value: event };
    } catch (error) {
      await this.return().catch((closeError) => {
        throw new AggregateError(
          [this.#runtime._normalizeError(error), this.#runtime._normalizeError(closeError)],
          "Chat stream failed and cleanup also failed"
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
