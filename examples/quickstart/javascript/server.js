import { randomUUID } from 'node:crypto'
import { createReadStream } from 'node:fs'
import { access, readFile, stat } from 'node:fs/promises'
import { createServer } from 'node:http'
import { extname, resolve, sep } from 'node:path'
import { fileURLToPath } from 'node:url'
import { createRuntime } from '@aither-runtime/sdk-js'
import { runAgent } from './agent.js'
import { WorkspaceStore } from './store.js'

const currentDirectory = fileURLToPath(new URL('.', import.meta.url))
const workspaceFile = process.env.AITHER_DATA_FILE
  ? resolve(process.env.AITHER_DATA_FILE)
  : resolve(currentDirectory, 'data', 'workspace.json')
const webDirectory = process.env.AITHER_WEB_DIST
  ? resolve(process.env.AITHER_WEB_DIST)
  : resolve(currentDirectory, '..', 'web', 'dist')
const maximumUploadBytes = 1024 * 1024
const maximumRequestBytes = maximumUploadBytes + 16 * 1024
const port = readPort(process.env.AITHER_PORT)

const store = await WorkspaceStore.open(workspaceFile)
const runtime = await createRuntime({
  chat: { provider: 'ollama', model: 'llama3.2:latest' },
  embedding: { provider: 'ollama', model: 'nomic-embed-text:latest' },
  vector_store: { provider: 'memory' },
  limits: { max_instructions_per_call: 100_000_000 },
  timeout: 90,
})

try {
  await runtime.start()
  await reindexSavedDocuments()
} catch (error) {
  await runtime.close()
  throw error
}

const server = createServer((request, response) => {
  void handleRequest(request, response).catch((error) => {
    const status = error instanceof HttpError ? error.status : 500
    if (status >= 500) console.error(error)
    if (!response.headersSent) {
      sendJson(response, status, { error: errorMessage(error) })
    } else {
      response.destroy(error)
    }
  })
})

server.listen(port, '127.0.0.1', () => {
  console.log(`Aither JavaScript quickstart listening on http://127.0.0.1:${port}`)
  console.log(`Chat model: Ollama llama3.2:latest`)
  console.log(`Embedding model: Ollama nomic-embed-text:latest`)
})

for (const signal of ['SIGINT', 'SIGTERM']) {
  process.on(signal, () => {
    server.close(async (error) => {
      try {
        await runtime.close()
      } catch (closeError) {
        console.error(closeError)
        process.exitCode = 1
      }
      if (error) {
        console.error(error)
        process.exitCode = 1
      }
    })
  })
}

async function handleRequest(request, response) {
  const url = new URL(request.url ?? '/', `http://${request.headers.host ?? 'localhost'}`)
  if (url.pathname === '/api/overview' && request.method === 'GET') {
    const workspace = store.overview()
    sendJson(response, 200, {
      runtime: {
        status: 'running',
        chatProvider: 'Ollama',
        chatModel: 'llama3.2:latest',
        embeddingProvider: 'Ollama',
        embeddingModel: 'nomic-embed-text:latest',
        toolCalls: workspace.toolCalls,
      },
      sessions: workspace.sessions,
      documents: workspace.documents,
    })
    return
  }

  if (url.pathname === '/api/sessions' && request.method === 'GET') {
    sendJson(response, 200, store.listSessions())
    return
  }
  if (url.pathname === '/api/sessions' && request.method === 'POST') {
    const body = await readJson(request)
    const title = body.title ?? 'New conversation'
    if (typeof title !== 'string') throw new HttpError(400, 'Session title must be a string.')
    sendJson(response, 201, await store.createSession(title))
    return
  }

  const messageMatch = url.pathname.match(/^\/api\/sessions\/([^/]+)\/messages$/)
  if (messageMatch && request.method === 'POST') {
    const sessionId = decodePathPart(messageMatch[1])
    const body = await readJson(request)
    const content = requireText(body.content, 'Message', 12_000)
    const session = store.getSession(sessionId)
    if (!session) throw new HttpError(404, 'Chat session not found.')
    const answer = await runAgent(runtime, store, session, content)
    const updatedSession = await store.appendTurn(
      sessionId,
      content,
      answer.content,
      answer.tools,
      answer.sources,
    )
    sendJson(response, 200, { session: updatedSession })
    return
  }

  const sessionMatch = url.pathname.match(/^\/api\/sessions\/([^/]+)$/)
  if (sessionMatch && request.method === 'GET') {
    const session = store.getSession(decodePathPart(sessionMatch[1]))
    if (!session) throw new HttpError(404, 'Chat session not found.')
    sendJson(response, 200, session)
    return
  }
  if (sessionMatch && request.method === 'DELETE') {
    sendJson(response, 200, {
      deleted: await store.deleteSession(decodePathPart(sessionMatch[1])),
    })
    return
  }

  if (url.pathname === '/api/documents' && request.method === 'GET') {
    sendJson(response, 200, store.listDocuments())
    return
  }
  if (url.pathname === '/api/documents' && request.method === 'POST') {
    const body = await readJson(request)
    const name = requireText(body.name, 'File name', 240)
    const text = requireText(body.text, 'File content', maximumUploadBytes)
    validateFileName(name)
    const id = randomUUID()
    const chunks = chunkDocument(id, name, text)
    const indexedCount = await runtime.indexDocuments(chunks)
    if (indexedCount !== chunks.length) {
      throw new Error(`Aither indexed ${indexedCount} of ${chunks.length} file chunks.`)
    }
    const document = {
      id,
      name,
      text,
      bytes: Buffer.byteLength(text, 'utf8'),
      createdAt: new Date().toISOString(),
      chunkIds: chunks.map((chunk) => chunk.id),
    }
    sendJson(response, 201, await store.addDocument(document))
    return
  }

  const documentMatch = url.pathname.match(/^\/api\/documents\/([^/]+)$/)
  if (documentMatch && request.method === 'DELETE') {
    const documentId = decodePathPart(documentMatch[1])
    const document = store.getDocument(documentId)
    if (!document) {
      sendJson(response, 200, { deleted: false })
      return
    }
    const deletedCount = await runtime.deleteDocuments(document.chunkIds)
    if (deletedCount !== document.chunkIds.length) {
      throw new Error(`Aither removed ${deletedCount} of ${document.chunkIds.length} file chunks.`)
    }
    sendJson(response, 200, { deleted: await store.deleteDocument(documentId) })
    return
  }

  if (url.pathname.startsWith('/api/')) {
    throw new HttpError(404, 'API endpoint not found.')
  }
  await serveFrontend(url.pathname, response)
}

async function reindexSavedDocuments() {
  for (const document of store.documentRecords()) {
    const chunks = chunkDocument(document.id, document.name, document.text)
    if (chunks.length !== document.chunkIds.length) {
      throw new Error(`Saved document ${document.name} has an invalid chunk index.`)
    }
    const indexedCount = await runtime.indexDocuments(chunks)
    if (indexedCount !== chunks.length) {
      throw new Error(`Aither could not restore all chunks for ${document.name}.`)
    }
  }
}

function chunkDocument(id, name, text) {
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
    start = Math.max(end - overlap, start + 1)
  }
  return chunks
}

async function serveFrontend(pathname, response) {
  try {
    await access(webDirectory)
  } catch (error) {
    if (error?.code !== 'ENOENT') throw error
    sendText(response, 503, 'Frontend is not built. Run npm install and npm run build in examples/quickstart/web.')
    return
  }

  let requestPath
  try {
    requestPath = decodeURIComponent(pathname)
  } catch {
    throw new HttpError(400, 'Invalid URL path.')
  }
  const candidate = resolve(webDirectory, `.${requestPath}`)
  if (candidate !== webDirectory && !candidate.startsWith(`${webDirectory}${sep}`)) {
    throw new HttpError(404, 'File not found.')
  }

  let file = candidate
  try {
    const information = await stat(file)
    if (information.isDirectory()) file = resolve(file, 'index.html')
    await access(file)
  } catch (error) {
    if (error?.code !== 'ENOENT') throw error
    if (extname(requestPath)) throw new HttpError(404, 'File not found.')
    file = resolve(webDirectory, 'index.html')
    await access(file)
  }

  const contentType = contentTypeFor(file)
  response.writeHead(200, {
    'Content-Type': contentType,
    'Cache-Control': file.endsWith('.html') ? 'no-cache' : 'public, max-age=3600',
  })
  const stream = createReadStream(file)
  stream.on('error', (error) => {
    if (!response.headersSent) sendJson(response, 500, { error: errorMessage(error) })
    else response.destroy(error)
  })
  stream.pipe(response)
}

async function readJson(request) {
  const contentLength = Number(request.headers['content-length'] ?? 0)
  if (contentLength > maximumRequestBytes) {
    throw new HttpError(413, 'Request body is too large.')
  }
  const chunks = []
  let length = 0
  for await (const chunk of request) {
    length += chunk.length
    if (length > maximumRequestBytes) throw new HttpError(413, 'Request body is too large.')
    chunks.push(chunk)
  }
  let body
  try {
    body = JSON.parse(Buffer.concat(chunks).toString('utf8'))
  } catch (error) {
    throw new HttpError(400, 'Request body must be valid JSON.', { cause: error })
  }
  if (body === null || typeof body !== 'object' || Array.isArray(body)) {
    throw new HttpError(400, 'Request body must be a JSON object.')
  }
  return body
}

function requireText(value, label, maximumLength) {
  if (typeof value !== 'string' || !value.trim()) {
    throw new HttpError(400, `${label} must not be empty.`)
  }
  if (Buffer.byteLength(value, 'utf8') > maximumLength) {
    throw new HttpError(413, `${label} exceeds the ${maximumLength}-byte limit.`)
  }
  return value.trim()
}

function validateFileName(name) {
  if (!/\.(txt|md|csv)$/i.test(name)) {
    throw new HttpError(400, 'Only .txt, .md, and .csv files can be indexed.')
  }
}

function decodePathPart(value) {
  try {
    return decodeURIComponent(value)
  } catch (error) {
    throw new HttpError(400, 'Invalid URL path.', { cause: error })
  }
}

function sendJson(response, status, body) {
  response.writeHead(status, { 'Content-Type': 'application/json; charset=utf-8' })
  response.end(JSON.stringify(body))
}

function sendText(response, status, body) {
  response.writeHead(status, { 'Content-Type': 'text/plain; charset=utf-8' })
  response.end(body)
}

function contentTypeFor(file) {
  const extension = extname(file).toLowerCase()
  return {
    '.css': 'text/css; charset=utf-8',
    '.html': 'text/html; charset=utf-8',
    '.js': 'text/javascript; charset=utf-8',
    '.json': 'application/json; charset=utf-8',
    '.svg': 'image/svg+xml',
    '.woff': 'font/woff',
    '.woff2': 'font/woff2',
  }[extension] ?? 'application/octet-stream'
}

function readPort(value) {
  const parsed = Number(value ?? 3001)
  if (!Number.isInteger(parsed) || parsed < 1 || parsed > 65535) {
    throw new Error('AITHER_PORT must be an integer from 1 through 65535.')
  }
  return parsed
}

function errorMessage(error) {
  return error instanceof Error ? error.message : 'Unexpected server error.'
}

class HttpError extends Error {
  constructor(status, message, options) {
    super(message, options)
    this.status = status
  }
}
