export function chunkDocument(id, name, text) {
  const chunkSize = 1200
  const overlap = 120
  const chunks = []
  let start = 0

  while (start < text.length) {
    let end = Math.min(start + chunkSize, text.length)
    if (end < text.length) {
      const boundary = Math.max(
        text.lastIndexOf('\n', end),
        text.lastIndexOf(' ', end),
      )
      if (boundary > start + chunkSize * 0.6) end = boundary
    }
    const chunk = text.slice(start, end).trim()
    if (chunk) {
      chunks.push({
        id: `${id}:${chunks.length}`,
        text: chunk,
        metadata: { source_id: id, name },
      })
    }
    if (end === text.length) break
    start = Math.max(end - overlap, start + 1)
  }
  return chunks
}
