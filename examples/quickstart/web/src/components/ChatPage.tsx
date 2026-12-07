import { useRef, useState } from 'react'
import type { KeyboardEvent } from 'react'
import {
  ArrowUp,
  Bot,
  Check,
  ChevronDown,
  FileText,
  LoaderCircle,
  MessageSquareText,
  Plus,
  Search,
  Sparkles,
  X,
} from 'lucide-react'
import type { ChatMessage, ChatSession, SessionSummary } from '../types'

interface ChatPageProps {
  sessions: SessionSummary[]
  activeSession?: ChatSession
  isSending: boolean
  isIndexing: boolean
  onNewChat: () => void
  onSelectSession: (id: string) => void
  onDeleteSession: (id: string) => void
  onSend: (content: string) => void
  onUpload: (file: File) => void
}

export function ChatPage({
  sessions,
  activeSession,
  isSending,
  isIndexing,
  onNewChat,
  onSelectSession,
  onDeleteSession,
  onSend,
  onUpload,
}: ChatPageProps) {
  const [filter, setFilter] = useState('')
  const messageEnd = useRef<HTMLDivElement>(null)
  const filteredSessions = sessions.filter((session) =>
    session.title.toLowerCase().includes(filter.toLowerCase()),
  )

  function send(content: string) {
    onSend(content)
    window.setTimeout(() => messageEnd.current?.scrollIntoView({ behavior: 'smooth' }), 40)
  }

  return (
    <div className="chat-page">
      <aside className="conversation-rail">
        <div className="conversation-rail-top">
          <div>
            <p className="eyebrow">Conversations</p>
            <h2>Sessions</h2>
          </div>
          <button
            type="button"
            className="icon-button"
            aria-label="Create new session"
            onClick={onNewChat}
          >
            <Plus size={16} />
          </button>
        </div>
        <button type="button" className="button new-chat-button" onClick={onNewChat}>
          <Plus size={15} />
          New chat
          <span>Ctrl K</span>
        </button>
        <label className="session-search">
          <Search size={14} />
          <input
            type="search"
            placeholder="Search sessions"
            value={filter}
            onChange={(event) => setFilter(event.target.value)}
          />
        </label>
        <div className="session-list-heading">
          <span>Recent</span>
          <span>{filteredSessions.length}</span>
        </div>
        <div className="conversation-list">
          {filteredSessions.length === 0 ? (
            <p className="conversation-empty">No sessions found.</p>
          ) : (
            filteredSessions.map((session) => (
              <div
                className={`conversation-row ${
                  activeSession?.id === session.id ? 'is-selected' : ''
                }`}
                key={session.id}
              >
                <button
                  type="button"
                  className="conversation-select"
                  onClick={() => onSelectSession(session.id)}
                  title={session.title}
                >
                  <MessageSquareText size={14} />
                  <span>{session.title}</span>
                </button>
                <button
                  type="button"
                  className="conversation-delete"
                  aria-label={`Delete ${session.title}`}
                  onClick={() => onDeleteSession(session.id)}
                >
                  <X size={13} />
                </button>
              </div>
            ))
          )}
        </div>
        <div className="conversation-rail-footer">
          <span className="tiny-blue-dot" />
          <span>Sessions stored in this workspace</span>
        </div>
      </aside>

      <section className="chat-panel">
        <header className="chat-panel-header">
          <div className="chat-title-group">
            <span className="chat-avatar"><Sparkles size={15} /></span>
            <div>
              <strong>{activeSession?.title ?? 'New conversation'}</strong>
              <small><span className="online-dot" /> Aither assistant</small>
            </div>
          </div>
          <div className="chat-header-actions">
            <span className="model-badge"><span className="tiny-blue-dot" /> Ollama · llama3.2</span>
            <button type="button" className="icon-button" aria-label="Start a new chat" onClick={onNewChat}>
              <Plus size={16} />
            </button>
          </div>
        </header>

        <div className="chat-messages">
          {activeSession?.messages.length ? (
            <div className="message-stack">
              {activeSession.messages.map((message) => (
                <MessageRow key={message.id} message={message} />
              ))}
              {isSending && <TypingIndicator />}
              <div ref={messageEnd} />
            </div>
          ) : (
            <div className="chat-welcome">
              <span className="welcome-mark"><Sparkles size={22} /></span>
              <p className="eyebrow">Aither workspace</p>
              <h1>What can I help you with?</h1>
              <p className="welcome-description">
                Ask a question, explore your files, or let the agent work through a task.
              </p>
              <div className="prompt-suggestions">
                <button type="button" onClick={() => send('What is Aither and how does it work?')}>
                  <span><Sparkles size={14} /></span>
                  Explain how Aither works
                </button>
                <button type="button" onClick={() => send('Search my knowledge base and summarize the most relevant information.')}>
                  <span><Search size={14} /></span>
                  Search my knowledge base
                </button>
                <button type="button" onClick={() => send('List the documents available in my knowledge base.')}>
                  <span><FileText size={14} /></span>
                  Explore indexed files
                </button>
              </div>
            </div>
          )}
        </div>

        <div className="composer-dock">
          <ChatComposer
            disabled={isSending}
            isIndexing={isIndexing}
            onSend={send}
            onUpload={onUpload}
          />
          <p className="composer-disclaimer">
            Aither can make mistakes. Uploaded files are processed by your local runtime.
          </p>
        </div>
      </section>
    </div>
  )
}

function MessageRow({ message }: { message: ChatMessage }) {
  const isUser = message.role === 'user'
  return (
    <article className={`message-row ${isUser ? 'message-user' : 'message-assistant'}`}>
      {!isUser && <span className="message-avatar"><Bot size={15} /></span>}
      <div className="message-content-wrap">
        <div className="message-meta">
          <strong>{isUser ? 'You' : 'Aither'}</strong>
          <time dateTime={message.createdAt}>{formatTime(message.createdAt)}</time>
        </div>
        <div className="message-content">{message.content}</div>
        {!!message.tools?.length && (
          <div className="message-tool-list">
            {message.tools.map((tool) => (
              <span className="tool-chip" key={`${tool.name}-${tool.label}`}>
                <Check size={11} /> {tool.label}
              </span>
            ))}
          </div>
        )}
        {!!message.sources?.length && (
          <div className="source-list">
            <span className="source-label">Sources</span>
            {message.sources.map((source) => (
              <span className="source-chip" key={source.id}>
                <FileText size={11} /> {source.name}
              </span>
            ))}
          </div>
        )}
      </div>
    </article>
  )
}

function TypingIndicator() {
  return (
    <div className="typing-row" aria-live="polite">
      <span className="message-avatar"><Bot size={15} /></span>
      <span className="typing-copy"><LoaderCircle className="spin" size={14} /> Aither is thinking…</span>
    </div>
  )
}

function ChatComposer({
  disabled,
  isIndexing,
  onSend,
  onUpload,
}: {
  disabled: boolean
  isIndexing: boolean
  onSend: (content: string) => void
  onUpload: (file: File) => void
}) {
  const [value, setValue] = useState('')
  const [modeOpen, setModeOpen] = useState(false)
  const fileInput = useRef<HTMLInputElement>(null)

  function submit() {
    const content = value.trim()
    if (!content || disabled) return
    onSend(content)
    setValue('')
  }

  function onKeyDown(event: KeyboardEvent<HTMLTextAreaElement>) {
    if (event.key === 'Enter' && !event.shiftKey) {
      event.preventDefault()
      submit()
    }
  }

  return (
    <form
      className="chat-composer"
      onSubmit={(event) => {
        event.preventDefault()
        submit()
      }}
    >
      <textarea
        aria-label="Message Aither"
        placeholder="Ask anything, / for commands, @ for context..."
        rows={2}
        value={value}
        onChange={(event) => setValue(event.target.value)}
        onKeyDown={onKeyDown}
        disabled={disabled}
      />
      <input
        ref={fileInput}
        className="visually-hidden"
        type="file"
        accept=".txt,.md,.csv,text/plain,text/markdown,text/csv"
        onChange={(event) => {
          const file = event.target.files?.[0]
          if (file) onUpload(file)
          event.target.value = ''
        }}
      />
      <div className="composer-toolbar">
        <div className="composer-tools-left">
          <button
            className="composer-icon-button"
            type="button"
            aria-label="Upload a knowledge file"
            title={isIndexing ? 'Indexing file…' : 'Upload and index a file'}
            disabled={isIndexing}
            onClick={() => fileInput.current?.click()}
          >
            {isIndexing ? <LoaderCircle className="spin" size={18} /> : <Plus size={20} />}
          </button>
          <div className="mode-selector">
            <button
              type="button"
              className="composer-tool-button"
              aria-expanded={modeOpen}
              onClick={() => setModeOpen((open) => !open)}
            >
              Build <ChevronDown size={14} />
            </button>
            {modeOpen && (
              <div className="mode-menu">
                <button type="button" className="mode-option is-current" onClick={() => setModeOpen(false)}>
                  <Sparkles size={14} />
                  <span><strong>Build</strong><small>Use Aither tools and knowledge</small></span>
                  <Check size={13} />
                </button>
                <button type="button" className="mode-option" onClick={() => setModeOpen(false)}>
                  <Search size={14} />
                  <span><strong>Research</strong><small>Prioritize indexed documents</small></span>
                </button>
              </div>
            )}
          </div>
          <span className="composer-separator" />
          <span className="composer-model">Ollama · llama3.2 <span className="model-free">Local</span></span>
        </div>
        <button
          type="submit"
          className={`send-button ${value.trim() ? 'is-ready' : ''}`}
          aria-label="Send message"
          disabled={!value.trim() || disabled}
        >
          {disabled ? <LoaderCircle className="spin" size={17} /> : <ArrowUp size={18} />}
        </button>
      </div>
    </form>
  )
}

function formatTime(value: string) {
  return new Intl.DateTimeFormat(undefined, {
    hour: 'numeric',
    minute: '2-digit',
  }).format(new Date(value))
}
