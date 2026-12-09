export type ViewId = 'chat' | 'knowledge'

export interface SessionSummary {
  id: string
  title: string
  createdAt: string
  updatedAt: string
  lastMessage?: string
}

export interface ChatMessage {
  id: string
  role: 'user' | 'assistant'
  content: string
  createdAt: string
  tools?: ToolUse[]
  sources?: KnowledgeSource[]
}

export interface ChatSession extends SessionSummary {
  messages: ChatMessage[]
}

export interface KnowledgeDocument {
  id: string
  name: string
  bytes: number
  createdAt: string
}

export interface KnowledgeSource {
  id: string
  name: string
  score: number
}

export interface ToolUse {
  name: string
  label: string
}

export interface RuntimeStatus {
  status: 'online' | 'offline' | 'degraded'
  modelsLoaded: number
  chatProvider: string
  chatModel: string
  embeddingProvider: string
  embeddingModel: string
  toolCalls: number
}

export interface OverviewSnapshot {
  status: 'running'
  chatProvider: string
  chatModel: string
  embeddingProvider: string
  embeddingModel: string
  toolCalls: number
}

export interface ApiOverview {
  runtime: OverviewSnapshot
  sessions: SessionSummary[]
  documents: KnowledgeDocument[]
}

export interface ChatResult {
  session: ChatSession
}
