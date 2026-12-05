import type { PublicTunnelItem } from '../types/contracts';

export type TunnelOperation = 'starting' | 'stopping' | 'checking';
export type TunnelTone = 'ok' | 'warn' | 'fault' | 'off';

export function describePublicTunnel(tunnel: PublicTunnelItem, localOperation?: TunnelOperation) {
  const operation = localOperation || tunnel.Operation || 'idle';
  const isOpen = tunnel.MappingState ? tunnel.MappingState === 'open' : tunnel.Running;
  const canStop = tunnel.CanStop ?? (isOpen || Boolean(tunnel.DesiredRunning));
  if (operation === 'starting') return { text: '开启中', tone: 'warn' as TunnelTone, isOpen, canStop };
  if (operation === 'stopping') return { text: '关闭中', tone: 'warn' as TunnelTone, isOpen, canStop };
  if (!isOpen) {
    const unknown = tunnel.MappingState === 'unknown';
    return {
      text: unknown ? '入口状态待确认' : tunnel.ErrorReason && tunnel.DesiredRunning !== false ? '启动失败' : '未开启',
      tone: (tunnel.ErrorReason ? 'fault' : unknown ? 'warn' : 'off') as TunnelTone,
      isOpen,
      canStop,
    };
  }
  const access = tunnel.AccessState ||
    (tunnel.HealthPhase === 'Online' ? 'verified' : tunnel.HealthPhase === 'Fault' ? 'unreachable' : 'pending');
  if (access === 'unreachable') {
    const text = tunnel.Mode === 'external_url' ? '已开启 · 暂无法访问' : '已开启 · 待外部访问验证';
    return { text, tone: 'warn' as TunnelTone, isOpen, canStop };
  }
  if (access === 'verified') {
    const external = tunnel.CheckSource === 'external_client';
    return { text: external ? '已开启 · 外部已验证' : '已开启 · 正常', tone: 'ok' as TunnelTone, isOpen, canStop };
  }
  return { text: '已开启 · 待验证', tone: 'warn' as TunnelTone, isOpen, canStop };
}

export function formatTunnelCheckTime(value?: string) {
  if (!value) return '尚无记录';
  const date = new Date(value);
  return Number.isNaN(date.getTime()) ? '时间待确认' : date.toLocaleString('zh-CN', { hour12: false });
}

export function formatTunnelCheckSource(value?: string) {
  const sources: Record<string, string> = {
    'local-public-path': '本机公网路径',
    simulation: '隔离测试',
    local_public: '本机公网路径',
    local_public_probe: '本机公网路径',
    local: '本机公网路径',
    external_client: '外部客户端',
    isolated: '隔离测试',
    test: '隔离测试',
  };
  return value ? sources[value] || '本机检查' : '尚未检查';
}
