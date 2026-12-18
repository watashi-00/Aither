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
    }
  }
  return new AitherError(message, code, { cause: error });
}

export function createAbortError(reason) {
  const error = new Error("The operation was aborted", { cause: reason });
  error.name = "AbortError";
  error.code = "ABORT_ERR";
  return error;
}
