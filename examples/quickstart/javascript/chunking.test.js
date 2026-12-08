import assert from 'node:assert/strict'
import { test } from 'node:test'
import { chunkDocument } from './chunking.js'

test('short documents produce one chunk', () => {
  const text = 'Aither embeds AI in host applications.'
  const chunks = chunkDocument('doc-1', 'overview.md', text)

  assert.equal(chunks.length, 1)
  assert.equal(chunks[0].text, text)
})

test('long documents stop after the final overlapping chunk', () => {
  const chunks = chunkDocument('doc-1', 'large.txt', 'x'.repeat(2500))

  assert.equal(chunks.length, 3)
  assert.deepEqual(chunks.map((chunk) => chunk.id), [
    'doc-1:0',
    'doc-1:1',
    'doc-1:2',
  ])
  assert.equal(chunks[2].text.length, 340)
})
