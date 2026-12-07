import { useRef, useState } from 'react'
import {
  Check,
  FileText,
  LoaderCircle,
  Plus,
  Trash2,
  Upload,
} from 'lucide-react'
import type { KnowledgeDocument } from '../types'

interface KnowledgePageProps {
  documents: KnowledgeDocument[]
  isIndexing: boolean
  onUpload: (file: File) => void
  onDelete: (id: string) => void
}

export function KnowledgePage({
  documents,
  isIndexing,
  onUpload,
  onDelete,
}: KnowledgePageProps) {
  const fileInput = useRef<HTMLInputElement>(null)
  const [isDragging, setIsDragging] = useState(false)

  function chooseFile(file?: File) {
    if (file) onUpload(file)
    if (fileInput.current) fileInput.current.value = ''
  }

  return (
    <div className="knowledge-page">
      <div className="page-heading">
        <div>
          <p className="eyebrow">Workspace / Knowledge</p>
          <h1>Knowledge</h1>
          <p className="page-description">
            Upload text files and let Aither index them for retrieval in chat.
          </p>
        </div>
        <div className="heading-actions">
          <button
            className="button button-primary"
            type="button"
            onClick={() => fileInput.current?.click()}
            disabled={isIndexing}
          >
            <Plus size={15} />
            Add files
          </button>
        </div>
      </div>

      <input
        ref={fileInput}
        className="visually-hidden"
        type="file"
        accept=".txt,.md,.csv,text/plain,text/markdown,text/csv"
        multiple
        onChange={(event) => {
          for (const file of Array.from(event.target.files ?? [])) chooseFile(file)
        }}
      />

      <section
        className={`upload-zone ${isDragging ? 'is-dragging' : ''}`}
        onDragOver={(event) => {
          event.preventDefault()
          setIsDragging(true)
        }}
        onDragLeave={() => setIsDragging(false)}
        onDrop={(event) => {
          event.preventDefault()
          setIsDragging(false)
          for (const file of Array.from(event.dataTransfer.files)) chooseFile(file)
        }}
      >
        <span className="upload-icon">
          {isIndexing ? <LoaderCircle className="spin" size={20} /> : <Upload size={20} />}
        </span>
        <div>
          <strong>{isIndexing ? 'Indexing with Aither embeddings…' : 'Add knowledge to your workspace'}</strong>
          <p>Drop files here, or <button type="button" onClick={() => fileInput.current?.click()}>browse files</button></p>
          <small>Plain text, Markdown, and CSV · up to 1 MB per file</small>
        </div>
      </section>

      <section className="panel knowledge-list-panel">
        <div className="panel-heading">
          <h2>Indexed documents</h2>
          <span className="status-badge status-muted">{documents.length} files</span>
        </div>
        {documents.length === 0 ? (
          <div className="knowledge-empty">
            <span className="empty-icon"><FileText size={16} /></span>
            <strong>Your knowledge catalog is empty</strong>
            <p>Uploaded files are embedded by Aither and made searchable in your conversations.</p>
          </div>
        ) : (
          <div className="document-list">
            {documents.map((document) => (
              <DocumentRow
                key={document.id}
                document={document}
                onDelete={() => onDelete(document.id)}
              />
            ))}
          </div>
        )}
      </section>
    </div>
  )
}

function DocumentRow({
  document,
  onDelete,
}: {
  document: KnowledgeDocument
  onDelete: () => void
}) {
  return (
    <div className="document-row">
      <span className="document-icon"><FileText size={16} /></span>
      <span className="document-main">
        <strong>{document.name}</strong>
        <small>{formatBytes(document.bytes)} · added {formatDate(document.createdAt)}</small>
      </span>
      <span className="document-ready"><Check size={12} /> Indexed</span>
      <button
        className="icon-button danger-hover"
        type="button"
        aria-label={`Remove ${document.name}`}
        onClick={onDelete}
      >
        <Trash2 size={15} />
      </button>
    </div>
  )
}

function formatBytes(bytes: number) {
  return bytes < 1024 ? `${bytes} B` : `${(bytes / 1024).toFixed(1)} KB`
}

function formatDate(value: string) {
  return new Intl.DateTimeFormat(undefined, { dateStyle: 'medium' }).format(new Date(value))
}
