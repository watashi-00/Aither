import assert from 'node:assert/strict'
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'
import { WorkspaceStore } from './store.js'

test('workspace persists sessions and documents across concurrent updates', async (context) => {
  const directory = await mkdtemp(join(tmpdir(), 'aither-quickstart-'))
  context.after(() => rm(directory, { recursive: true, force: true }))
  const file = join(directory, 'workspace.json')
  const store = await WorkspaceStore.open(file)

  const sessions = await Promise.all(
    Array.from({ length: 5 }, (_, index) => store.createSession(`Chat ${index}`)),
  )
  const updated = await store.appendTurn(
    sessions[0].id,
    'Question',
    'Answer',
    [{ name: 'search_knowledge', label: 'Searched knowledge · 1 result' }],
    [{ id: 'doc-1', name: 'notes.md', score: 0.9 }],
  )
  await store.addDocument({
    id: 'doc-1',
    name: 'notes.md',
    text: 'Aither notes',
    bytes: 12,
    createdAt: new Date().toISOString(),
    chunkIds: ['doc-1:0'],
  })

  const reopened = await WorkspaceStore.open(file)
  assert.equal(reopened.listSessions().length, 5)
  assert.equal(reopened.getSession(updated.id).messages.length, 2)
  assert.equal(reopened.overview().toolCalls, 1)
  assert.equal(reopened.listDocuments()[0].name, 'notes.md')
  assert.equal(JSON.parse(await readFile(file, 'utf8')).version, 1)
})

test('workspace rejects malformed persisted records instead of loading partial state', async (context) => {
  const directory = await mkdtemp(join(tmpdir(), 'aither-quickstart-'))
  context.after(() => rm(directory, { recursive: true, force: true }))
  const file = join(directory, 'workspace.json')
  await writeFile(file, JSON.stringify({
    version: 1,
    sessions: [{ id: 'broken', messages: null }],
    documents: [],
    toolCalls: 0,
  }))

  await assert.rejects(WorkspaceStore.open(file), /invalid session or document/)
})
