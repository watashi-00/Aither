import type {
  ApiOverview,
  ChatResult,
  ChatSession,
  KnowledgeDocument,
  SessionSummary,
} from '../types'

async function request<T>(path: string, init?: RequestInit): Promise<T> {
  let response: Response
  try {
    response = await fetch(path, {
      ...init,
      headers: {
        'Content-Type': 'application/json',
        ...init?.headers,
      },
    })
  } catch (error) {
    throw new Error('Cannot reach the Aither quickstart backend.', { cause: error })
  }

  const body: unknown = await response.json()
  if (!response.ok) {
    const message =
      typeof body === 'object' &&
      body !== null &&
      'error' in body &&
      typeof body.error === 'string'
        ? body.error
        : `Request failed with status ${response.status}.`
    throw new Error(message)
  }
  return body as T
}

export const api = {
  overview: () => request<ApiOverview>('/api/overview'),
  createSession: (title?: string) =>
    request<ChatSession>('/api/sessions', {
      method: 'POST',
      body: JSON.stringify({ title }),
    }),
  openSession: (id: string) => request<ChatSession>(`/api/sessions/${encodeURIComponent(id)}`),
  deleteSession: (id: string) =>
    request<{ deleted: boolean }>(`/api/sessions/${encodeURIComponent(id)}`, {
      method: 'DELETE',
    }),
  sendMessage: (id: string, content: string) =>
    request<ChatResult>(`/api/sessions/${encodeURIComponent(id)}/messages`, {
      method: 'POST',
      body: JSON.stringify({ content }),
    }),
  uploadDocument: (name: string, text: string) =>
    request<KnowledgeDocument>('/api/documents', {
      method: 'POST',
      body: JSON.stringify({ name, text }),
    }),
  deleteDocument: (id: string) =>
    request<{ deleted: boolean }>(`/api/documents/${encodeURIComponent(id)}`, {
      method: 'DELETE',
    }),
}

export function sessionSummaries(sessions: ChatSession[]): SessionSummary[] {
  return sessions.map(({ id, title, createdAt, updatedAt }) => ({
    id,
    title,
    createdAt,
    updatedAt,
  }))
}
