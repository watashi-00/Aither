import { Database, MessageSquareText, Plus } from 'lucide-react'
import type { ViewId } from '../types'

interface SidebarProps {
  activeView: ViewId
  onNavigate: (view: ViewId) => void
  onNewChat: () => void
}

const navigation: { id: ViewId; label: string; icon: typeof MessageSquareText }[] = [
  { id: 'chat', label: 'Chat', icon: MessageSquareText },
  { id: 'knowledge', label: 'Knowledge', icon: Database },
]

export function Sidebar({
  activeView,
  onNavigate,
  onNewChat,
}: SidebarProps) {
  return (
    <aside className="sidebar">
      <a className="brand" href="#" onClick={(event) => {
        event.preventDefault()
        onNavigate('chat')
      }}>
        <span className="brand-mark" aria-hidden="true">
          <span />
          <span />
          <span />
        </span>
        <span>Aither</span>
      </a>

      <div className="sidebar-scroll">
        <p className="nav-label">Workspace</p>
        <nav className="primary-nav" aria-label="Workspace">
          {navigation.map(({ id, label, icon: Icon }) => (
            <div className="nav-item-wrapper" key={id}>
              <button
                className={`nav-item ${activeView === id ? 'is-active' : ''}`}
                type="button"
                onClick={() => onNavigate(id)}
                aria-current={activeView === id ? 'page' : undefined}
              >
                <Icon size={16} strokeWidth={1.8} />
                <span>{label}</span>
              </button>
              {id === 'chat' && (
                <button
                  type="button"
                  className="nav-add"
                  aria-label="New chat"
                  onClick={onNewChat}
                >
                  <Plus size={14} />
                </button>
              )}
            </div>
          ))}
        </nav>
      </div>
    </aside>
  )
}
