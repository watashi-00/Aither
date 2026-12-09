import {
  Database,
  MessageSquareText,
  Plus,
  Settings,
  Activity,
  Cpu,
} from 'lucide-react'
import type { ViewId } from '../types'

interface SidebarProps {
  activeView: ViewId
  onNavigate: (view: ViewId) => void
  onNewChat: () => void
  runtimeOnline: boolean
  modelsLoaded: number
}

interface NavItem {
  id: string
  label: string
  icon: React.ElementType
}

const workspaceNavigation: NavItem[] = [
  { id: 'chat', label: 'Chat', icon: MessageSquareText },
  { id: 'knowledge', label: 'Knowledge', icon: Database },
]

const systemNavigation: NavItem[] = [
  { id: 'runtime', label: 'Runtime', icon: Activity },
  { id: 'models', label: 'Models', icon: Cpu },
]

export function Sidebar({
  activeView,
  onNavigate,
  onNewChat,
  runtimeOnline,
  modelsLoaded,
}: SidebarProps) {
  return (
    <aside className="sidebar">
      <div className="sidebar-brand">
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
        <div className="brand-status">
          <span className={`status-dot ${runtimeOnline ? 'is-online' : 'is-offline'}`} />
          <span className="status-text">{runtimeOnline ? 'Online' : 'Offline'}</span>
        </div>
      </div>

      <div className="sidebar-scroll">
        <p className="nav-label">Workspace</p>
        <nav className="primary-nav" aria-label="Workspace">
          {workspaceNavigation.map(({ id, label, icon: Icon }) => (
            <div className="nav-item-wrapper" key={id}>
              <button
                className={`nav-item ${activeView === id ? 'is-active' : ''}`}
                type="button"
                onClick={() => onNavigate(id as ViewId)}
                aria-current={activeView === id ? 'page' : undefined}
              >
                <Icon size={15} strokeWidth={1.7} />
                <span>{label}</span>
              </button>
              {id === 'chat' && (
                <button
                  type="button"
                  className="nav-add"
                  aria-label="New chat"
                  onClick={onNewChat}
                >
                  <Plus size={13} />
                </button>
              )}
            </div>
          ))}
        </nav>

        <p className="nav-label system-label">System</p>
        <nav className="primary-nav system-nav" aria-label="System">
          {systemNavigation.map(({ id, label, icon: Icon }) => {
            let badge: React.ReactNode = null
            if (id === 'runtime') {
              badge = (
                <span className={`nav-badge ${runtimeOnline ? 'is-ok' : 'is-down'}`}>
                  {runtimeOnline ? '● Online' : '● Offline'}
                </span>
              )
            }
            if (id === 'models') {
              badge = (
                <span className="nav-badge is-info">
                  {modelsLoaded} loaded
                </span>
              )
            }
            return (
              <div className="nav-item-wrapper" key={id}>
                <button
                  className={`nav-item ${activeView === id ? 'is-active' : ''}`}
                  type="button"
                  onClick={() => onNavigate(id as ViewId)}
                  aria-current={activeView === id ? 'page' : undefined}
                  disabled={id !== 'chat' && id !== 'knowledge'}
                >
                  <Icon size={15} strokeWidth={1.7} />
                  <span>{label}</span>
                  {badge}
                </button>
              </div>
            )
          })}
        </nav>
      </div>

      <div className="sidebar-footer">
        <button
          type="button"
          className="icon-button settings-button"
          aria-label="Settings"
          title="Settings"
        >
          <Settings size={15} />
        </button>
      </div>
    </aside>
  )
}
