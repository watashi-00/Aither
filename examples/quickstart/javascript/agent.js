const SYSTEM_PROMPT = `You are the Aither workspace assistant. Help the user using the conversation history and available tools.
You may call one of these application tools when it is useful:
- search_knowledge: search uploaded documents. Arguments: {"query":"search phrase"}.
- list_documents: list uploaded document names. Arguments: {}.
- get_local_time: return the current UTC time. Arguments: {}.

Return exactly one JSON object and no markdown:
{"response":"final answer"}
or
{"tool":"tool_name","arguments":{}}
After receiving a tool result, use it to answer or call another tool. Never invent tool results.`

const MAX_TOOL_STEPS = 3
const MAX_CONTEXT_MESSAGES = 20
const MAX_SOURCE_CHARS = 1800

export async function runAgent(runtime, store, session, userContent) {
  const recentMessages = session.messages
    .slice(-MAX_CONTEXT_MESSAGES)
    .map(({ role, content }) => ({ role, content }))
  const messages = [
    { role: 'system', content: SYSTEM_PROMPT },
    ...recentMessages,
    { role: 'user', content: userContent },
  ]
  const toolsUsed = []
  const sourceMap = new Map()

  for (let step = 0; step < MAX_TOOL_STEPS; step += 1) {
    const response = await runtime.chat(messages, {
      format: 'json',
      temperature: 0.2,
    })
    const decision = parseDecision(response.message?.content)
    if (typeof decision.response === 'string') {
      return {
        content: decision.response,
        tools: toolsUsed,
        sources: [...sourceMap.values()],
      }
    }

    if (typeof decision.tool !== 'string' || !decision.tool.trim()) {
      throw new Error('Aither returned neither an agent tool call nor a final response.')
    }
    if (!isRecord(decision.arguments)) {
      throw new Error('Aither returned invalid tool arguments.')
    }
    const result = await executeTool(runtime, store, decision.tool, decision.arguments)
    toolsUsed.push({ name: decision.tool, label: result.label })
    for (const source of result.sources ?? []) sourceMap.set(source.id, source)
    messages.push({ role: 'assistant', content: JSON.stringify(decision) })
    messages.push({
      role: 'user',
      content: `Tool result for ${decision.tool}:\n${JSON.stringify(result.data)}`,
    })
  }

  throw new Error(`The agent exceeded its ${MAX_TOOL_STEPS}-tool step limit.`)
}

async function executeTool(runtime, store, name, args) {
  if (name === 'search_knowledge') {
    if (typeof args.query !== 'string' || !args.query.trim()) {
      throw new Error('search_knowledge requires a non-empty query.')
    }
    const matches = await runtime.retrieve(args.query, { limit: 5 })
    const sources = matches.map(({ document, score }) => ({
      id: String(document.metadata?.source_id ?? document.id),
      name: String(document.metadata?.name ?? document.id),
      score,
    }))
    const snippets = matches.map(({ document }) => ({
      source: String(document.metadata?.name ?? document.id),
      text: String(document.text).slice(0, MAX_SOURCE_CHARS),
    }))
    return {
      label: `Searched knowledge · ${matches.length} result${matches.length === 1 ? '' : 's'}`,
      data: snippets,
      sources,
    }
  }

  if (name === 'list_documents') {
    const documents = store.listDocuments().map(({ id, name }) => ({ id, name }))
    return {
      label: `Listed ${documents.length} document${documents.length === 1 ? '' : 's'}`,
      data: documents,
      sources: [],
    }
  }

  if (name === 'get_local_time') {
    return {
      label: 'Checked local runtime time',
      data: { utc: new Date().toISOString() },
      sources: [],
    }
  }

  throw new Error(`The agent requested an unavailable tool: ${name}`)
}

function parseDecision(content) {
  if (typeof content !== 'string') {
    throw new Error('Aither returned an invalid agent response.')
  }
  let decision
  try {
    decision = JSON.parse(content)
  } catch (error) {
    throw new Error('Aither returned malformed JSON for the app-level agent.', { cause: error })
  }
  if (decision === null || typeof decision !== 'object' || Array.isArray(decision)) {
    throw new Error('Aither returned an invalid agent decision.')
  }
  return decision
}

function isRecord(value) {
  return value !== null && typeof value === 'object' && !Array.isArray(value)
}
