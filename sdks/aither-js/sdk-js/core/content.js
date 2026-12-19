/**
 * Typed content helpers mirroring the Java SDK's ChatMessage parts and
 * textContent accessors. The Runtime owns content semantics; these only
 * read the wire shape hosts already hold.
 */

/** Typed parts of a message; plain text becomes one text part. */
export function contentParts(message) {
  const content = message?.content;
  if (typeof content === "string") {
    return [{ type: "text", text: content }];
  }
  if (Array.isArray(content)) {
    return content;
  }
  return [];
}

/** User-visible text, excluding reasoning and media parts. */
export function textContent(message) {
  if (typeof message?.content === "string") {
    return message.content;
  }
  return contentParts(message)
    .filter((part) => part?.type === "text" && typeof part.text === "string")
    .map((part) => part.text)
    .join("");
}
