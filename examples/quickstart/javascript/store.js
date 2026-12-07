import { randomUUID } from 'node:crypto'
import { mkdir, readFile, rename, rm, writeFile } from 'node:fs/promises'
import { dirname } from 'node:path'

const EMPTY_WORKSPACE = {
  version: 1,
  sessions: [],
  documents: [],
  toolCalls: 0,
}

export class WorkspaceStore {
  #file
  #state
  #queue = Promise.resolve()

  static async open(file) {
    let state
    try {
      state = JSON.parse(await readFile(file, 'utf8'))
    } catch (error) {
      if (error?.code !== 'ENOENT') throw error
      state = structuredClone(EMPTY_WORKSPACE)
    }

    validateWorkspace(state)
    return new WorkspaceStore(file, state)
  }

  constructor(file, state) {
    this.#file = file
    this.#state = state
  }

  overview() {
    return {
      sessions: this.listSessions(),
      documents: this.listDocuments(),
      toolCalls: this.#state.toolCalls,
    }
  }

  listSessions() {
    return structuredClone(
      [...this.#state.sessions]
        .sort((left, right) => right.updatedAt.localeCompare(left.updatedAt))
        .map(({ id, title, createdAt, updatedAt }) => ({ id, title, createdAt, updatedAt })),
    )
  }

  getSession(id) {
    const session = this.#state.sessions.find((item) => item.id === id)
    return session ? structuredClone(session) : undefined
  }

  async createSession(title = 'New conversation') {
    return this.#mutate((state) => {
      const now = new Date().toISOString()
      const session = {
        id: randomUUID(),
        title: normalizeTitle(title),
        createdAt: now,
        updatedAt: now,
        messages: [],
      }
      state.sessions.unshift(session)
      return structuredClone(session)
    })
  }

  async deleteSession(id) {
    return this.#mutate((state) => {
      const index = state.sessions.findIndex((session) => session.id === id)
      if (index < 0) return false
      state.sessions.splice(index, 1)
      return true
    })
  }

  async appendTurn(id, userContent, assistantContent, tools, sources) {
    return this.#mutate((state) => {
      const session = state.sessions.find((item) => item.id === id)
      if (!session) throw new Error('The requested chat session no longer exists.')

      const now = new Date().toISOString()
      const isFirstTurn = session.messages.length === 0
      session.messages.push({
        id: randomUUID(),
        role: 'user',
        content: userContent,
        createdAt: now,
      })
      session.messages.push({
        id: randomUUID(),
        role: 'assistant',
        content: assistantContent,
        createdAt: new Date().toISOString(),
        tools,
        sources,
      })
      if (isFirstTurn) session.title = normalizeTitle(userContent)
      session.updatedAt = new Date().toISOString()
      state.toolCalls += tools.length
      return structuredClone(session)
    })
  }

  listDocuments() {
    return structuredClone(
      [...this.#state.documents]
        .sort((left, right) => right.createdAt.localeCompare(left.createdAt))
        .map(({ id, name, bytes, createdAt }) => ({ id, name, bytes, createdAt })),
    )
  }

  documentRecords() {
    return structuredClone(this.#state.documents)
  }

  getDocument(id) {
    const document = this.#state.documents.find((item) => item.id === id)
    return document ? structuredClone(document) : undefined
  }

  async addDocument(document) {
    return this.#mutate((state) => {
      if (state.documents.some((item) => item.id === document.id)) {
        throw new Error('A document with this identifier already exists.')
      }
      state.documents.unshift(document)
      return {
        id: document.id,
        name: document.name,
        bytes: document.bytes,
        createdAt: document.createdAt,
      }
    })
  }

  async deleteDocument(id) {
    return this.#mutate((state) => {
      const index = state.documents.findIndex((document) => document.id === id)
      if (index < 0) return false
      state.documents.splice(index, 1)
      return true
    })
  }

  async #mutate(change) {
    const operation = this.#queue.then(async () => {
      const nextState = structuredClone(this.#state)
      const result = change(nextState)
      await this.#save(nextState)
      this.#state = nextState
      return result
    })
    this.#queue = operation.then(() => undefined, () => undefined)
    return operation
  }

  async #save(state) {
    await mkdir(dirname(this.#file), { recursive: true })
    const temporaryFile = `${this.#file}.tmp`
    await writeFile(temporaryFile, `${JSON.stringify(state, null, 2)}\n`, 'utf8')
    try {
      await rename(temporaryFile, this.#file)
    } catch (error) {
      await rm(temporaryFile, { force: true })
      throw error
    }
  }
}

function normalizeTitle(value) {
  const title = value.trim().replace(/\s+/g, ' ')
  return title.length > 58 ? `${title.slice(0, 55)}…` : title || 'New conversation'
}

function validateWorkspace(state) {
  if (
    state === null ||
    typeof state !== 'object' ||
    state.version !== 1 ||
    !Array.isArray(state.sessions) ||
    !Array.isArray(state.documents) ||
    !Number.isSafeInteger(state.toolCalls) ||
    state.toolCalls < 0
  ) {
    throw new Error('Workspace data is invalid or uses an unsupported version.')
  }
  if (
    state.sessions.some((session) =>
      session === null ||
      typeof session !== 'object' ||
      typeof session.id !== 'string' ||
      typeof session.title !== 'string' ||
      typeof session.createdAt !== 'string' ||
      typeof session.updatedAt !== 'string' ||
      !Array.isArray(session.messages) ||
      session.messages.some((message) =>
        message === null ||
        typeof message !== 'object' ||
        typeof message.id !== 'string' ||
        !['user', 'assistant'].includes(message.role) ||
        typeof message.content !== 'string' ||
        typeof message.createdAt !== 'string'
      )
    ) ||
    state.documents.some((document) =>
      document === null ||
      typeof document !== 'object' ||
      typeof document.id !== 'string' ||
      typeof document.name !== 'string' ||
      typeof document.text !== 'string' ||
      !Number.isSafeInteger(document.bytes) ||
      document.bytes < 0 ||
      typeof document.createdAt !== 'string' ||
      !Array.isArray(document.chunkIds) ||
      document.chunkIds.some((id) => typeof id !== 'string')
    )
  ) {
    throw new Error('Workspace data contains an invalid session or document.')
  }
}
