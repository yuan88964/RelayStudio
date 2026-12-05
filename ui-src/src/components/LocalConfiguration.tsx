import { describeWorkspace } from '../utils/localConfiguration';
import { useEffect, useState } from 'preact/hooks';
import { friendlyHostError, hostRpc, isWebView2Runtime } from '../services/hostBridge';

interface LocalConfigurationData {
  workspace: string;
  workspaceExists: boolean;
  extensionDirectory: string;
  cancelled?: boolean;
}

export function LocalConfiguration({ onToast }: {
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
    void hostRpc<LocalConfigurationData>('get_local_configuration').then((next) => {
      if (active) { setConfig(next); setPath(next.workspace); }
    }).catch((err) => { if (active) setError(friendlyHostError(err)); });
    return () => { active = false; };
  }, []);

  const save = async (pick: boolean) => {
    setBusy(true);
    try {
      const next = await hostRpc<LocalConfigurationData>(pick ? 'pick_workspace' : 'save_workspace', { path });
      if (next.cancelled) return;
      setConfig(next);
      setPath(next.workspace);
      setError('');
      onToast('工作区已保存，重开后仍使用此目录；未移动原有项目。', 'success');
    } catch (err) { setError(friendlyHostError(err)); }
    finally { setBusy(false); }
  };
  const copy = async (value: string) => {
    try { await navigator.clipboard.writeText(value); onToast('已复制，请在浏览器地址栏粘贴。', 'info'); }
    catch { onToast('复制失败，请手动复制下方地址。', 'warning'); }
  };
  return <div className="gs-section-card">
    <div className="gs-section-heading">项目工作区与浏览器扩展</div>
    <div className="gs-row">
      <label className="gs-label" htmlFor="workspace-path">项目工作区</label>
      <input id="workspace-path" style={{ width: '100%', boxSizing: 'border-box' }} value={path}
        onInput={(event) => setPath(event.currentTarget.value)} disabled={!config || busy} />
      <div className="gs-actions">
        <button type="button" disabled={!config || busy} onClick={() => void save(true)}>选择目录并保存…</button>
        <button type="button" disabled={!config || busy || !path.trim()} onClick={() => void save(false)}>保存输入的目录</button>
      </div>
      {config && <p role={!config.workspaceExists ? 'alert' : 'status'}>{describeWorkspace(config.workspace, config.workspaceExists)}</p>}
      <p>只保存当前项目目录，不修改额外工作区列表，不移动或删除项目，也不增加其他目录的权限。外部技能库和本地命令行工具可暂不配置。</p>
    </div>
    {error && <p role="alert">{error}</p>}
    <div className="gs-row">
      <div className="gs-label">安装浏览器扩展</div>
      <p style={{ overflowWrap: 'anywhere' }}>扩展目录：{config?.extensionDirectory || '等待正式桌面程序提供路径'}</p>
      <button type="button" disabled={!config} onClick={() => {
        void hostRpc<{ opened: boolean }>('open_browser_bridge_dir').then((result) => {
          onToast(result.opened ? '已请求资源管理器打开扩展目录。' : '当前隔离模式未打开目录。', 'info');
        }).catch((err) => onToast(friendlyHostError(err), 'error'));
      }}>在资源管理器中打开扩展目录</button>
      <ol>
        <li>Chrome：在地址栏打开 <code>chrome://extensions</code>，开启右上角“开发者模式”。
          <button type="button" onClick={() => void copy('chrome://extensions')}>复制 Chrome 扩展管理页地址</button></li>
        <li>Edge：在地址栏打开 <code>edge://extensions</code>，开启“开发人员模式”。
          <button type="button" onClick={() => void copy('edge://extensions')}>复制 Edge 扩展管理页地址</button></li>
        <li>选择“加载已解压的扩展”，选中上方完整扩展目录。覆盖升级后仍使用该目录。</li>
      </ol>
      <p>打开管理页或加载扩展不表示平台已经连接。ChatGPT 使用专属隧道编号及 API Key；Gemini、Claude 分别选择公网 MCP 隧道，不需要先填写 ChatGPT 凭据。</p>
      <p>配置已保存不等于平台连接已验证。请分别查看各平台的运行与验证状态。</p>
    </div>
  </div>;
}
