import { useEffect, useState } from 'react'
import { AlertCircle, Check, PanelLeftClose, X } from 'lucide-react'
import { ChatPage } from './components/ChatPage'
import { KnowledgePage } from './components/KnowledgePage'
import { Sidebar } from './components/Sidebar'
import { api } from './lib/api'
import type {
  ChatSession,
  KnowledgeDocument,
  SessionSummary,
  ViewId,
} from './types'
import './App.css'

function App() {
  const [activeView, setActiveView] = useState<ViewId>('chat')
  const [sidebarOpen, setSidebarOpen] = useState(
    () => !window.matchMedia('(max-width: 700px)').matches,
  )
  const [sessions, setSessions] = useState<SessionSummary[]>([])
  const [documents, setDocuments] = useState<KnowledgeDocument[]>([])
  const [activeSession, setActiveSession] = useState<ChatSession>()
  const [isSending, setIsSending] = useState(false)
  const [indexingCount, setIndexingCount] = useState(0)
  const [error, setError] = useState<string>()
  const [notice, setNotice] = useState<string>()

  useEffect(() => {
    void refreshWorkspace()
  }, [])

  useEffect(() => {
    if (!notice) return
    const timer = window.setTimeout(() => setNotice(undefined), 3500)
    return () => window.clearTimeout(timer)
  }, [notice])

  async function refreshWorkspace() {
    try {
      const overview = await api.overview()
      setSessions(overview.sessions)
      setDocuments(overview.documents)
      setError(undefined)
    } catch (caught) {
      setError(errorMessage(caught))
    }
  }

  async function startNewChat() {
    try {
      const session = await api.createSession()
      setSessions((current) => [summaryOf(session), ...current])
      setActiveSession(session)
      setActiveView('chat')
      closeMobileNavigation()
      setError(undefined)
    } catch (caught) {
      setError(errorMessage(caught))
    }
  }

  async function openSession(id: string) {
    try {
      const session = await api.openSession(id)
      setActiveSession(session)
      setActiveView('chat')
      closeMobileNavigation()
      setError(undefined)
    } catch (caught) {
      setError(errorMessage(caught))
    }
  }

  async function removeSession(id: string) {
    try {
      const result = await api.deleteSession(id)
      if (!result.deleted) throw new Error('The session was not deleted.')
      setSessions((current) => current.filter((session) => session.id !== id))
      setActiveSession((current) => current?.id === id ? undefined : current)
      setNotice('Session deleted.')
      setError(undefined)
    } catch (caught) {
      setError(errorMessage(caught))
    }
  }

  async function sendMessage(content: string) {
    setIsSending(true)
    setError(undefined)
    try {
      let session = activeSession
      if (!session) {
        session = await api.createSession()
        setSessions((current) => [summaryOf(session!), ...current])
        setActiveSession(session)
      }
      const result = await api.sendMessage(session.id, content)
      setActiveSession(result.session)
      setSessions((current) => upsertSession(current, result.session))
    } catch (caught) {
      setError(errorMessage(caught))
    } finally {
      setIsSending(false)
    }
  }

  async function uploadFile(file: File) {
    const extension = file.name.split('.').pop()?.toLowerCase()
    if (!extension || !['txt', 'md', 'csv'].includes(extension)) {
      setError('Only .txt, .md, and .csv files can be indexed.')
      return
    }
    if (file.size > 1024 * 1024) {
      setError('Files must be 1 MB or smaller.')
      return
    }

    setIndexingCount((count) => count + 1)
    setError(undefined)
    try {
      const text = await file.text()
      if (!text.trim()) throw new Error('The selected file is empty.')
      const document = await api.uploadDocument(file.name, text)
      setDocuments((current) => [document, ...current.filter((item) => item.id !== document.id)])
      setNotice(`${file.name} indexed and ready for chat.`)
    } catch (caught) {
      setError(errorMessage(caught))
    } finally {
      setIndexingCount((count) => Math.max(0, count - 1))
    }
  }

  async function removeDocument(id: string) {
    try {
      const result = await api.deleteDocument(id)
      if (!result.deleted) throw new Error('The document was not removed.')
      setDocuments((current) => current.filter((document) => document.id !== id))
      setNotice('Document removed from the knowledge catalog.')
      setError(undefined)
    } catch (caught) {
      setError(errorMessage(caught))
    }
  }

  const page = activeView === 'chat'
    ? <ChatPage
          sessions={sessions}
          activeSession={activeSession}
          isSending={isSending}
          isIndexing={indexingCount > 0}
          onNewChat={startNewChat}
          onSelectSession={openSession}
          onDeleteSession={removeSession}
          onSend={sendMessage}
          onUpload={uploadFile}
        />
    : <KnowledgePage
          documents={documents}
          isIndexing={indexingCount > 0}
          onUpload={uploadFile}
          onDelete={removeDocument}
        />

  function navigate(view: ViewId) {
    setActiveView(view)
    closeMobileNavigation()
  }

  function closeMobileNavigation() {
    if (window.matchMedia('(max-width: 700px)').matches) {
      setSidebarOpen(false)
    }
  }

  return (
    <div className={`app-shell ${sidebarOpen ? '' : 'sidebar-collapsed'}`}>
      {sidebarOpen && (
        <button
          type="button"
          className="mobile-backdrop"
          aria-label="Close navigation"
          onClick={() => setSidebarOpen(false)}
        />
      )}
      <Sidebar
        activeView={activeView}
        onNavigate={navigate}
        onNewChat={startNewChat}
      />
      <div className="app-main">
        {error && (
          <div className="app-alert" role="alert">
            <AlertCircle size={16} />
            <span>{error}</span>
            <button type="button" aria-label="Dismiss error" onClick={() => setError(undefined)}>
              <X size={15} />
            </button>
          </div>
        )}
        {notice && (
          <div className="app-toast" role="status">
            <Check size={15} />
            <span>{notice}</span>
          </div>
        )}
        <main className={`page-content ${activeView === 'chat' ? 'chat-content' : ''}`}>
          <div className="mobile-nav-control">
            <button
              className="icon-button"
              type="button"
              aria-label="Toggle navigation"
              onClick={() => setSidebarOpen((open) => !open)}
            >
              <PanelLeftClose size={17} />
            </button>
            <span>Aither</span>
          </div>
          {page}
        </main>
      </div>
    </div>
  )
}

function summaryOf(session: ChatSession): SessionSummary {
  const { id, title, createdAt, updatedAt } = session
  return { id, title, createdAt, updatedAt }
}

function upsertSession(
  current: SessionSummary[],
  session: ChatSession,
): SessionSummary[] {
  return [
    summaryOf(session),
    ...current.filter((item) => item.id !== session.id),
  ]
}

function errorMessage(error: unknown) {
  return error instanceof Error ? error.message : 'An unexpected error occurred.'
}

export default App
