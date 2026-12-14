export class AitherError extends Error {
  constructor(message, code = "RUNTIME_ERROR", options = {}) {
    super(message, options);
    this.name = "AitherError";
    this.code = code;
  }
}

export function normalizeError(error) {
  if (error instanceof AitherError) {
    return error;
  }
  const message = error instanceof Error ? error.message : String(error);
  const code = error !== null && typeof error === "object"
      && typeof error.code === "string" && error.code
    ? error.code
    : "RUNTIME_ERROR";
  return new AitherError(message, code, { cause: error });
}

export function createAbortError(reason) {
  const error = new Error("The operation was aborted", { cause: reason });
  error.name = "AbortError";
  error.code = "ABORT_ERR";
  return error;
}
