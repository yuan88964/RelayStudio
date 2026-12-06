import { describeWorkspace } from '../utils/localConfiguration';
import { useEffect, useState } from 'preact/hooks';
import { friendlyHostError, hostRpc, isWebView2Runtime } from '../services/hostBridge';

interface LocalConfigurationData {
  workspace: string;
  workspaceExists: boolean;
  extensionDirectory: string;
  cancelled?: boolean;
}

export function LocalConfiguration({
  onToast,
}: {
  onToast: (message: string, level?: 'info' | 'success' | 'warning' | 'error') => void;
}) {
  const [config, setConfig] = useState<LocalConfigurationData | null>(null);
  const [path, setPath] = useState('');
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState('');

  useEffect(() => {
    if (!isWebView2Runtime()) {
      setError('当前为界面预览；工作区保存与扩展目录须在正式桌面程序中操作。');
      return;
    }
    let active = true;
    void hostRpc<LocalConfigurationData>('get_local_configuration')
      .then((next) => {
        if (active) {
          setConfig(next);
          setPath(next.workspace);
        }
      })
      .catch((err) => {
        if (active) setError(friendlyHostError(err));
      });
    return () => {
      active = false;
    };
  }, []);

  const save = async (pick: boolean) => {
    setBusy(true);
    try {
      const next = await hostRpc<LocalConfigurationData>(
        pick ? 'pick_workspace' : 'save_workspace',
        { path }
      );
      if (next.cancelled) return;
      setConfig(next);
      setPath(next.workspace);
      setError('');
      onToast('工作区已保存，重开后仍使用此目录；未移动原有项目。', 'success');
    } catch (err) {
      setError(friendlyHostError(err));
    } finally {
      setBusy(false);
    }
  };

  const copy = async (value: string, label: string) => {
    try {
      await hostRpc('copy_clipboard', { text: value });
      onToast(`已复制 ${label}，请在浏览器地址栏粘贴。`, 'info');
      return;
    } catch {
      // Fallback to browser Clipboard API when running outside WebView2
    }
    try {
      await navigator.clipboard.writeText(value);
      onToast(`已复制 ${label}，请在浏览器地址栏粘贴。`, 'info');
    } catch {
      onToast(`复制失败，请手动输入 ${value}`, 'warning');
    }
  };

  const workspaceReady = Boolean(config && config.workspace && config.workspaceExists);
  const workspaceMissing = Boolean(config && config.workspace && !config.workspaceExists);
  const statusText = config ? describeWorkspace(config.workspace, config.workspaceExists) : '';

  return (
    <div className="gs-section-card lc-card">
      <div className="gs-section-heading">项目工作区与浏览器扩展</div>

      {/* Row 1: 项目工作区 */}
      <div className="gs-row">
        <div className="gs-row-head">
          <label className="gs-label" htmlFor="workspace-path">
            项目工作区
          </label>
          {config && (
            <span
              className={`lc-status-badge ${
                workspaceReady ? 'is-ok' : workspaceMissing ? 'is-error' : 'is-muted'
              }`}
            >
              {workspaceReady ? '已就绪' : workspaceMissing ? '目录不存在' : '未选择'}
            </span>
          )}
        </div>

        <div className="lc-input-row">
          <input
            id="workspace-path"
            type="text"
            className="th-input mono lc-path-input"
            value={path}
            placeholder="请选择或输入项目目录路径"
            spellcheck={false}
            disabled={!config || busy}
            onInput={(event) => setPath(event.currentTarget.value)}
            onKeyDown={(event) => {
              if (event.key === 'Enter' && !event.isComposing && config && !busy && path.trim()) {
                event.preventDefault();
                void save(false);
              }
            }}
          />
          <button
            type="button"
            className="th-btn th-btn-secondary gs-compact-btn"
            disabled={!config || busy}
            onClick={() => void save(true)}
          >
            浏览…
          </button>
          <button
            type="button"
            className="th-btn th-btn-primary gs-compact-btn"
            disabled={!config || busy || !path.trim()}
            onClick={() => void save(false)}
          >
            {busy ? '保存中…' : '保存'}
          </button>
        </div>

        {statusText && (
          <p
            className={`lc-hint-line ${workspaceMissing ? 'is-alert' : ''}`}
            role={workspaceMissing ? 'alert' : 'status'}
          >
            {statusText}
          </p>
        )}
        {error && (
          <p className="lc-hint-line is-alert" role="alert">
            {error}
          </p>
        )}
      </div>

      <div className="gs-divider" />

      {/* Row 2: 浏览器扩展 */}
      <div className="gs-row">
        <div className="gs-row-head">
          <span className="gs-label">浏览器扩展</span>
          <div className="gs-mini-actions">
            <button
              type="button"
              className="gs-link-action"
              disabled={!config}
              onClick={() => {
                void hostRpc<{ opened: boolean }>('open_browser_bridge_dir')
                  .then((result) => {
                    onToast(
                      result.opened ? '已打开扩展目录。' : '当前隔离模式未打开目录。',
                      'info'
                    );
                  })
                  .catch((err) => onToast(friendlyHostError(err), 'error'));
              }}
            >
              打开目录
            </button>
            <button
              type="button"
              className="gs-link-action"
              title="复制 chrome://extensions"
              onClick={() => void copy('chrome://extensions', 'chrome://extensions')}
            >
              Chrome 地址
            </button>
            <button
              type="button"
              className="gs-link-action"
              title="复制 edge://extensions"
              onClick={() => void copy('edge://extensions', 'edge://extensions')}
            >
              Edge 地址
            </button>
          </div>
        </div>

        <div
          className="lc-ext-path selectable-copy"
          title={config?.extensionDirectory || '等待正式桌面程序提供扩展目录路径'}
        >
          {config?.extensionDirectory || '等待正式桌面程序提供路径'}
        </div>

        <details className="th-adv-details lc-guide-details">
          <summary className="th-adv-summary">查看扩展安装步骤</summary>
          <ol className="lc-guide-list">
            <li>
              在 Chrome 打开 <code className="lc-code">chrome://extensions</code>（或 Edge 打开{' '}
              <code className="lc-code">edge://extensions</code>），开启开发者模式。
            </li>
            <li>
              点击“加载已解压的扩展”，选择上方完整扩展目录；版本升级后仍沿用同一目录。
            </li>
            <li>
              加载扩展与保存配置仅完成本地准备，请在顶部各平台入口查看实际连接与验证状态。
            </li>
          </ol>
        </details>
      </div>
    </div>
  );
}
