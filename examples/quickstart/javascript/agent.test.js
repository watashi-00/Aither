import assert from 'node:assert/strict'
import { test } from 'node:test'
import { runAgent } from './agent.js'

test('agent searches indexed knowledge and cites the matched source', async () => {
  const responses = [
    { message: { content: '{"tool":"search_knowledge","arguments":{"query":"Aither"}}' } },
    { message: { content: '{"response":"Aither embeds AI in host applications."}' } },
  ]
  const requests = []
  const runtime = {
    async chat(messages, options) {
      requests.push({ messages, options })
      return responses.shift()
    },
    async retrieve(query, options) {
      assert.equal(query, 'Aither')
      assert.deepEqual(options, { limit: 5 })
      return [{
        document: {
          id: 'doc-1:0',
          text: 'Aither is an embeddable AI runtime.',
          metadata: { source_id: 'doc-1', name: 'overview.md' },
        },
        score: 0.9,
      }]
    },
  }

  const answer = await runAgent(runtime, { listDocuments: () => [] }, { messages: [] }, 'What is Aither?')

  assert.equal(answer.content, 'Aither embeds AI in host applications.')
  assert.deepEqual(answer.tools.map(({ name }) => name), ['search_knowledge'])
  assert.deepEqual(answer.sources, [{ id: 'doc-1', name: 'overview.md', score: 0.9 }])
  assert.equal(requests[0].options.format, 'json')
  assert.match(requests[1].messages.at(-1).content, /embeddable AI runtime/)
})

test('agent rejects tool calls with non-object arguments', async () => {
  const runtime = {
    async chat() {
      return { message: { content: '{"tool":"list_documents","arguments":[]}' } }
    },
  }

  await assert.rejects(
    runAgent(runtime, { listDocuments: () => [] }, { messages: [] }, 'List documents'),
    /invalid tool arguments/,
  )
})
