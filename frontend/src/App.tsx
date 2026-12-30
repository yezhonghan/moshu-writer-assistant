import { lazy, Suspense, useEffect, useState } from 'react';
import { BookMarked, Command, Compass, Feather, Loader2, Moon, Settings, Sun } from 'lucide-react';
import { api } from './api';
import { TaskCenterButton } from './components/TaskCenterDrawer';
import { GlobalTooltip } from './components/ui/GlobalTooltip';
import { WriterWorkbench } from './components/WriterWorkbench';
import type { OutlineDeepLink } from './utils/outlineStages';
import { ToastViewport } from './utils/toast';

const DiscoveryHubView = lazy(() =>
  import('./components/DiscoveryHubView').then((m) => ({ default: m.DiscoveryHubView }))
);
const ProjectAssetsView = lazy(() =>
  import('./components/ProjectAssetsView').then((m) => ({ default: m.ProjectAssetsView }))
);
const SettingsView = lazy(() =>
  import('./components/SettingsView').then((m) => ({ default: m.SettingsView }))
);

type NavTab = 'writer' | 'projects' | 'discover' | 'settings';
type ThemeMode = 'light' | 'dark';

export default function App() {
  const [nav, setNav] = useState<NavTab>('writer');
  const [hasVisitedProjects, setHasVisitedProjects] = useState(false);
  const [discoverSubTab, setDiscoverSubTab] = useState<'rag' | 'trends' | 'fusion'>('rag');
  const [settingsInitSection, setSettingsInitSection] = useState<'all' | 'models' | 'usage' | 'storage' | 'logs'>('all');
  const [unreadLogCount, setUnreadLogCount] = useState<number>(0);
  const [activeProjectId, setActiveProjectId] = useState<number | null>(null);
  const [activeChapterId, setActiveChapterId] = useState<number | null>(null);
  const [outlineDeepLink, setOutlineDeepLink] = useState<OutlineDeepLink | null>(null);
  const [cmdOpen, setCmdOpen] = useState(false);
  const [cmdQuery, setCmdQuery] = useState('');
  const [theme, setTheme] = useState<ThemeMode>(() => {
    try {
      const saved = localStorage.getItem('moshu:theme');
      if (saved === 'dark' || saved === 'light') return saved;
    } catch {}
    return 'light';
  });

  useEffect(() => {
    document.documentElement.setAttribute('data-theme', theme);
    try {
      localStorage.setItem('moshu:theme', theme);
    } catch {}
  }, [theme]);

  useEffect(() => {
    if (nav === 'projects') setHasVisitedProjects(true);
  }, [nav]);



  const toggleTheme = () => setTheme((prev) => (prev === 'light' ? 'dark' : 'light'));

  const handleJumpToWriter = (projectId: number, chapterId?: number) => {
    setActiveProjectId(projectId);
    setActiveChapterId(chapterId ?? null);
    setNav('writer');
  };

  const handleJumpToOutlines = (projectId: number, opts?: { chapterNum?: number; stageStart?: number; stageEnd?: number }) => {
    setActiveProjectId(projectId);
    setOutlineDeepLink({ projectId, ...opts, nonce: Date.now() });
    setNav('projects');
  };

  useEffect(() => {
    const getSeenId = (): number => {
      try {
        return Math.max(0, Number(localStorage.getItem('moshu:logs_seen_id') || '0') || 0);
      } catch {
        return 0;
      }
    };
    const pollAlerts = async () => {
      try {
        const res = await api.getUnreadLogAlerts(getSeenId());
        setUnreadLogCount(res.unread_count || 0);
      } catch {
        // non-fatal
      }
    };
    void pollAlerts();
    const timer = window.setInterval(() => void pollAlerts(), 30000);
    const onLogsRead = (e: Event) => {
      const detail = (e as CustomEvent<{ latestId?: number }>).detail;
      if (detail?.latestId && detail.latestId > 0) {
        try {
          localStorage.setItem('moshu:logs_seen_id', String(detail.latestId));
        } catch {}
      }
      setUnreadLogCount(0);
    };
    window.addEventListener('moshu:logs-read', onLogsRead);
    return () => {
      window.clearInterval(timer);
      window.removeEventListener('moshu:logs-read', onLogsRead);
    };
  }, []);

  useEffect(() => {
    const onOpenDiscover = (e: Event) => {
      const detail = (e as CustomEvent<{ subTab?: 'rag' | 'trends' | 'fusion' }>).detail;
      setDiscoverSubTab(detail?.subTab || 'rag');
      setNav('discover');
    };
    const onOpenWizardPrefill = (e: Event) => {
      const detail = (e as CustomEvent<{ title?: string; genre?: string; logline?: string }>).detail;
      if (detail && (detail.title || detail.genre || detail.logline)) {
        try {
          sessionStorage.setItem('moshu:wizard_prefill', JSON.stringify(detail));
        } catch {}
      }
      setNav('projects');
      window.setTimeout(() => window.dispatchEvent(new CustomEvent('moshu:open-wizard')), 60);
    };
    window.addEventListener('moshu:open-discover', onOpenDiscover);
    window.addEventListener('moshu:open-wizard-prefill', onOpenWizardPrefill);
    return () => {
      window.removeEventListener('moshu:open-discover', onOpenDiscover);
      window.removeEventListener('moshu:open-wizard-prefill', onOpenWizardPrefill);
    };
  }, []);

  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === 'k') {
        e.preventDefault();
        setCmdOpen((v) => !v);
        setCmdQuery('');
      } else if (e.key === 'Escape') {
        setCmdOpen(false);
      }
    };
    window.addEventListener('keydown', onKeyDown);
    return () => window.removeEventListener('keydown', onKeyDown);
  }, []);

  const navItems: { id: NavTab; label: string; icon: React.ComponentType<{ className?: string }> }[] = [
    { id: 'writer', label: '写作台', icon: Feather },
    { id: 'projects', label: '项目资产库', icon: BookMarked },
    { id: 'discover', label: '拆书与风向', icon: Compass },
    { id: 'settings', label: '模型设置', icon: Settings },
  ];

  const commands = [
    ...navItems.map((n) => ({
      label: `切换到：${n.label}`,
      action: () => {
        setNav(n.id);
        setCmdOpen(false);
      },
    })),
    {
      label: '打开：AI 调用记录与成本分析',
      action: () => {
        setSettingsInitSection('usage');
        setNav('settings');
        setCmdOpen(false);
      },
    },
    {
      label: '打开 / 关闭 禅模式 (Alt+Z)',
      action: () => {
        setNav('writer');
        window.dispatchEvent(new CustomEvent('moshu:toggle-zen'));
        setCmdOpen(false);
      },
    },
    {
      label: '打开新书 5 步立项向导',
      action: () => {
        setNav('projects');
        setTimeout(() => window.dispatchEvent(new CustomEvent('moshu:open-wizard')), 50);
        setCmdOpen(false);
      },
    },
    {
      label: theme === 'light' ? '切换至墨夜深色主题' : '切换至素纸浅色主题',
      action: () => {
        toggleTheme();
        setCmdOpen(false);
      },
    },
  ].filter((c) => !cmdQuery.trim() || c.label.toLowerCase().includes(cmdQuery.toLowerCase()));

  return (
    <div className="min-h-screen bg-slate-950 text-slate-100 flex flex-col">
      <header className="relative z-40 h-14 border-b border-slate-800 bg-slate-900/90 backdrop-blur-md px-5 flex items-center justify-between shrink-0">
        <div className="flex items-center gap-6">
          <div className="flex items-center gap-2.5 select-none">
            <div className="w-7 h-7 rounded-md bg-slate-100 text-slate-950 flex items-center justify-center font-semibold text-xs tracking-tight">
              墨
            </div>
            <div className="flex items-baseline gap-2">
              <span className="font-semibold text-[14px] tracking-tight text-slate-100">墨枢</span>
              <span className="hidden md:inline text-[11px] text-slate-500 font-normal">
                长篇网文创作台
              </span>
            </div>
          </div>

          <nav className="flex items-center gap-0.5 rounded-lg bg-slate-950/80 border border-slate-800 p-0.5">
            {navItems.map((item) => {
              const Icon = item.icon;
              const active = nav === item.id;
              return (
                <button
                  key={item.id}
                  onClick={() => {
                    if (item.id === 'settings' && unreadLogCount > 0) {
                      setSettingsInitSection('logs');
                    } else if (item.id === 'settings') {
                      setSettingsInitSection('all');
                    }
                    setNav(item.id);
                  }}
                  className={`relative inline-flex items-center gap-1.5 rounded-md px-3 py-1.5 text-xs transition-all cursor-pointer ${
                    active
                      ? 'bg-slate-900 text-slate-100 font-medium shadow-xs border border-slate-800'
                      : 'text-slate-400 hover:text-slate-100 border border-transparent'
                  }`}
                >
                  <Icon className="w-3.5 h-3.5 opacity-80" />
                  {item.label}
                  {item.id === 'settings' && unreadLogCount > 0 && (
                    <span
                      title={`有 ${unreadLogCount} 条未读错误或解析异常日志，点击查看`}
                      className="ml-0.5 inline-flex items-center justify-center min-w-4 h-4 px-1 rounded-full bg-rose-500 text-white text-[10px] font-bold tabular-nums leading-none"
                    >
                      {unreadLogCount > 99 ? '99+' : unreadLogCount}
                    </span>
                  )}
                </button>
              );
            })}
          </nav>
        </div>

        <div className="flex items-center gap-2">
          <TaskCenterButton />
          <button
            onClick={() => setCmdOpen(true)}
            data-tip={"全局快捷命令面板 (Ctrl+K)\n快速切换工作区、开关禅模式、切换明暗主题或打开新书立项向导。"}
            className="hidden md:inline-flex items-center gap-2 rounded-lg border border-slate-800 bg-slate-950 px-2.5 py-1.5 text-xs text-slate-400 hover:text-slate-100 hover:border-slate-700 transition cursor-pointer"
          >
            <Command className="w-3 h-3" />
            <span>命令</span>
            <kbd className="rounded bg-slate-800 px-1.5 py-0.5 text-[10px] font-mono text-slate-400">Ctrl+K</kbd>
          </button>

          <button
            onClick={toggleTheme}
            data-tip={theme === 'light' ? '切换至墨夜深色主题\n适合夜间长时间码字护眼。' : '切换至素纸浅色主题\n还原纸质稿纸阅读观感。'}
            className="inline-flex items-center justify-center w-8 h-8 rounded-lg border border-slate-800 bg-slate-950 text-slate-400 hover:text-slate-100 hover:border-slate-700 transition cursor-pointer"
          >
            {theme === 'light' ? <Moon className="w-3.5 h-3.5" /> : <Sun className="w-3.5 h-3.5" />}
          </button>
        </div>
      </header>

      <main className="flex-1 overflow-hidden">
        {nav === 'writer' && (
          <WriterWorkbench
            activeProjectId={activeProjectId}
            activeChapterId={activeChapterId}
            onSelectProject={setActiveProjectId}
            onSelectChapter={setActiveChapterId}
            onJumpToOutlines={handleJumpToOutlines}
          />
        )}
        {(hasVisitedProjects || nav === 'projects') && (
          <div className={nav === 'projects' ? 'h-full w-full' : 'hidden'}>
            <Suspense
              fallback={
                <div className="h-full w-full flex items-center justify-center gap-2 text-xs text-slate-400">
                  <Loader2 className="w-4 h-4 animate-spin" />
                  <span>正在加载项目资产库...</span>
                </div>
              }
            >
              <ProjectAssetsView
                activeProjectId={activeProjectId}
                onSelectProject={setActiveProjectId}
                onJumpToWriter={handleJumpToWriter}
                outlineDeepLink={outlineDeepLink}
                onConsumeOutlineDeepLink={() => setOutlineDeepLink(null)}
              />
            </Suspense>
          </div>
        )}
        <Suspense
          fallback={
            <div className="h-full w-full flex items-center justify-center gap-2 text-xs text-slate-400">
              <Loader2 className="w-4 h-4 animate-spin" />
              <span>正在加载工作区模块...</span>
            </div>
          }
        >
          {nav === 'discover' && (
            <DiscoveryHubView
              initialSubTab={discoverSubTab}
              onProjectCreated={(pid) => {
                setActiveProjectId(pid);
                setNav('projects');
              }}
            />
          )}
          {nav === 'settings' && <SettingsView initialSection={settingsInitSection} />}
        </Suspense>
      </main>

      {cmdOpen && (
        <div className="fixed inset-0 z-50 bg-black/35 backdrop-blur-[2px] flex items-start justify-center pt-24 p-4" onClick={() => setCmdOpen(false)}>
          <div className="w-full max-w-lg rounded-xl border border-slate-800 bg-slate-900 overflow-hidden shadow-2xl" onClick={(e) => e.stopPropagation()}>
            <div className="flex items-center gap-2.5 border-b border-slate-800 px-4 py-3">
              <Command className="w-4 h-4 text-slate-400" />
              <input
                autoFocus
                type="text"
                value={cmdQuery}
                onChange={(e) => setCmdQuery(e.target.value)}
                onKeyDown={(e) => {
                  if (e.key === 'Enter' && commands.length > 0) commands[0].action();
                }}
                placeholder="输入命令（切换视图、禅模式、主题、立项向导）..."
                className="flex-1 bg-transparent text-sm text-slate-100 placeholder:text-slate-500 focus:outline-none"
              />
            </div>
            <div className="max-h-72 overflow-y-auto p-1.5 space-y-0.5">
              {commands.map((c, idx) => (
                <button
                  key={idx}
                  onClick={c.action}
                  className="w-full text-left rounded-lg px-3 py-2 text-xs text-slate-200 hover:bg-slate-800 hover:text-slate-100 transition cursor-pointer"
                >
                  {c.label}
                </button>
              ))}
            </div>
          </div>
        </div>
      )}
      <ToastViewport />
      <GlobalTooltip />
    </div>
  );
}
