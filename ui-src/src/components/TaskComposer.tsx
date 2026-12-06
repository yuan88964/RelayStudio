import { useEffect, useRef, useState } from 'preact/hooks';
import type {
  HostInfraBundle,
  ModelCatalogItem,
  PlatformId,
  PromptMode,
  StudioSessionCard,
  StudioSnapshot,
  TargetMode,
} from '../types/contracts';
import { friendlyHostError, hostRpc } from '../services/hostBridge';
import { postStudioAction } from '../services/studioHub';
import {
  formatFriendlyModelName,
  formatProviderBadge,
  formatShortCarrier,
  normalizeModelCatalogList,
  normalizePlatformId,
} from '../utils/formatters';
import {
  LiveHandoverConfirmDialog,
  type LiveHandoverDecision,
} from './Dialogs';

export interface TaskComposerProps {
  isLaunchpad: boolean;
  isNarrow?: boolean;
  sessionKey: string;
  card: StudioSessionCard | null;
  infra: HostInfraBundle;
  snapshot: StudioSnapshot | null;
  paneCount: number;
  draft: string;
  textareaRef?: { current: HTMLTextAreaElement | null };
  onDraftChange: (nextDraft: string) => void;
  onTargetSelectionChange?: (provider: PlatformId, carrier: string, projectPrefix: string) => void;
  onTaskCreated: (newSessionKey: string) => void;
  onActionSettled: () => void;
  onToast: (message: string, level?: 'info' | 'success' | 'warning' | 'error') => void;
}

interface ComposerConfigState {
  promptMode: PromptMode;
  projectPrefix: string;
  targetMode: TargetMode;
  provider: PlatformId;
  carrier: string;
  targetModel: string;
  reasoningEffort: string;
  autoResendEnabled: boolean;
  stallSeconds: number;
  maxRetries: number;
}

interface OptimisticLockEntry {
  until: number;
  baseRev: string;
  patch: Partial<ComposerConfigState>;
}

const OPTIMISTIC_LOCK_MS = 8_000;

function platformMode(provider: PlatformId, value?: string): PromptMode {
  return value === 'direct' || value === 'mcp_task' ? value : provider === 'gemini' ? 'direct' : 'mcp_task';
}

function geminiPrefix(value: string): string | null {
  const raw = value.trim();
  if (!raw) return '';
  const path = raw.replace(/^https:\/\/gemini\.google\.com(?=\/)/, '');
  if (/^\/app\/?(?:[?#].*)?$/.test(path)) return '';
  const match = path.match(/^(\/(?:u\/\d+\/(?:app|gem\/[\w-]+)|gem\/[\w-]+))(?:[/?#]|$)/);
  return match ? 'https://gemini.google.com' + match[1] : null;
}

function formatGeminiEntryBadge(prefix: string): string {
  const norm = geminiPrefix(prefix);
  if (!norm) return '入口';
  const path = norm.replace(/^https:\/\/gemini\.google\.com/, '');
  const uGem = path.match(/^\/u\/(\d+)\/gem\/[\w-]+$/);
  if (uGem) return `入口 · /u/${uGem[1]} Gem`;
  const uApp = path.match(/^\/u\/(\d+)\/app$/);
  if (uApp) return `入口 · /u/${uApp[1]}`;
  if (/^\/gem\/[\w-]+$/.test(path)) return '入口 · Gem';
  return '入口 · 自定义';
}
const optimisticLocks = new Map<string, OptimisticLockEntry>();
const configCommitChains = new Map<string, Promise<void>>();

function currentConfigLock(key: string) {
  const lock = optimisticLocks.get(key);
  if (lock && (configCommitChains.has(key) || Date.now() < lock.until)) return lock;
  optimisticLocks.delete(key);
  return undefined;
}

async function waitForConfigCommits(key: string) {
  let tail = configCommitChains.get(key);
  while (tail) {
    await tail;
    const next = configCommitChains.get(key);
    if (next === tail) break;
    tail = next;
  }
}

const ORDERED_PLATFORMS: PlatformId[] = ['chatgpt', 'gemini', 'claude'];

const PLATFORM_LABELS: Record<PlatformId, string> = {
  chatgpt: 'ChatGPT',
  gemini: 'Gemini',
  claude: 'Claude',
};

function getProviderModelsCacheKey(plat: PlatformId): string {
  return `relaystudio.${plat}.models_cache`;
}

const CASE_INSENSITIVE_CONFIG_KEYS = new Set<keyof ComposerConfigState>([
  'targetMode',
  'provider',
  'carrier',
  'targetModel',
  'reasoningEffort',
]);

function doesLockPatchMatchServer(
  patch: Partial<ComposerConfigState>,
  server: ComposerConfigState
): boolean {
  for (const rawKey of Object.keys(patch)) {
    const key = rawKey as keyof ComposerConfigState;
    const expected = patch[key];
    if (expected === undefined) continue;
    const actual = server[key];
    if (CASE_INSENSITIVE_CONFIG_KEYS.has(key)) {
      if (String(actual || '').trim().toLowerCase() !== String(expected || '').trim().toLowerCase()) {
        return false;
      }
    } else if (actual !== expected) {
      return false;
    }
  }
  return true;
}

const cleanCarrierLabel = (raw: string) =>
  String(raw || '')
    .replace(/^(?:💻|🌐|\uFFFD|\?)+[\s·]*/u, '')
    .replace(/\s*\(桌面客户端\)\s*$/u, '')
    .trim();

const CHATGPT_EFFORT_OPTIONS: Array<{
  value: string;
  label: string;
  shortLabel: string;
}> = [
  { value: 'standard', label: '🧠 默认 (standard)', shortLabel: '🧠 standard' },
  { value: 'none', label: '🧠 直答 (无思考)', shortLabel: '🧠 none' },
  { value: 'low', label: '🧠 低 (low)', shortLabel: '🧠 low' },
  { value: 'medium', label: '🧠 中 (medium)', shortLabel: '🧠 medium' },
  { value: 'high', label: '🧠 高 (high)', shortLabel: '🧠 high' },
  { value: 'xhigh', label: '🧠 超高 (xhigh)', shortLabel: '🧠 xhigh' },
];

const STALL_PRESETS = [
  { value: 30, label: '停顿 30 秒 (测试)', shortLabel: '30秒(测)' },
  { value: 180, label: '停顿 3 分钟', shortLabel: '停顿 3m' },
  { value: 300, label: '停顿 5 分钟', shortLabel: '停顿 5m' },
];

const RETRY_PRESETS = [
  { value: 1, label: '重试 1 次', shortLabel: '1次' },
  { value: 2, label: '重试 2 次', shortLabel: '2次' },
  { value: 3, label: '重试 3 次', shortLabel: '3次' },
];

function isDesktopCarrier(carrier: string | undefined): boolean {
  return Boolean(carrier && carrier.trim().toLowerCase().startsWith('desktop:'));
}

function normalizeChatgptEffort(raw: string | undefined): string {
  const s = (raw || '').trim().toLowerCase();
  if (!s || s === 'inherit' || s === 'auto' || s === '标准') return 'standard';
  if (s === 'min' || s === 'minimal') return 'low';
  if (s === 'extended') return 'high';
  if (s === 'max' || s === '极高' || s === '最高' || s === '超高') return 'xhigh';
  if (s === '即时' || s === 'instant' || s === '未开启思考') return 'none';
  return s;
}

export function TaskComposer({
  isLaunchpad,
  isNarrow = false,
  sessionKey,
  card,
  infra,
  snapshot,
  paneCount,
  draft,
  textareaRef,
  onDraftChange,
  onTargetSelectionChange,
  onTaskCreated,
  onActionSettled,
  onToast,
}: TaskComposerProps) {
  const effectiveBindingKey = isLaunchpad ? '__new_task__' : sessionKey;
  const [, setTick] = useState(0);
  const [sending, setSending] = useState(false);
  const [modelMenuOpen, setModelMenuOpen] = useState(false);
  const [entryMenuOpen, setEntryMenuOpen] = useState(false);
  const [entryDraft, setEntryDraft] = useState('');
  const [collapsedGroups, setCollapsedGroups] = useState<Record<PlatformId, boolean>>({
    chatgpt: false,
    gemini: false,
    claude: false,
  });
  const [liveHandoverOpen, setLiveHandoverOpen] = useState(false);

  const unlockTimerRef = useRef<number | null>(null);
  const modelAnchorRef = useRef<HTMLDivElement>(null);
  const entryAnchorRef = useRef<HTMLDivElement>(null);
  const entryInputRef = useRef<HTMLInputElement>(null);

  useEffect(() => {
    return () => {
      if (unlockTimerRef.current !== null) {
        window.clearTimeout(unlockTimerRef.current);
      }
    };
  }, []);

  // Close custom grouped model disclosure on outside pointerdown or Escape (`viewport-aware-dropdowns`)
  useEffect(() => {
    if (!modelMenuOpen) return;
    const onPointerDown = (e: PointerEvent) => {
      const anchor = modelAnchorRef.current;
      if (anchor && !anchor.contains(e.target as Node)) {
        setModelMenuOpen(false);
      }
    };
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === 'Escape') {
        setModelMenuOpen(false);
      }
    };
    document.addEventListener('pointerdown', onPointerDown);
    document.addEventListener('keydown', onKeyDown);
    return () => {
      document.removeEventListener('pointerdown', onPointerDown);
      document.removeEventListener('keydown', onKeyDown);
    };
  }, [modelMenuOpen]);

  // Close Gemini entry disclosure on outside pointerdown or Escape (`viewport-aware-dropdowns`)
  useEffect(() => {
    if (!entryMenuOpen) return;
    const onPointerDown = (e: PointerEvent) => {
      const anchor = entryAnchorRef.current;
      if (anchor && !anchor.contains(e.target as Node)) {
        setEntryMenuOpen(false);
      }
    };
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === 'Escape') {
        setEntryMenuOpen(false);
      }
    };
    document.addEventListener('pointerdown', onPointerDown);
    document.addEventListener('keydown', onKeyDown);
    return () => {
      document.removeEventListener('pointerdown', onPointerDown);
      document.removeEventListener('keydown', onKeyDown);
    };
  }, [entryMenuOpen]);

  const arCfg = snapshot?.web_bridge?.auto_resend_config;
  const launchpadBinding = snapshot?.web_bridge?.session_bindings?.['__new_task__'];

  const rawEnabledPlatforms =
    infra.profiles?.EnabledPlatforms && infra.profiles.EnabledPlatforms.length > 0
      ? infra.profiles.EnabledPlatforms
      : ['chatgpt'];
  const enabledPlatSet = new Set<PlatformId>(
    rawEnabledPlatforms.map((p) => normalizePlatformId(p))
  );
  if (enabledPlatSet.size === 0) enabledPlatSet.add('chatgpt');
  if (!isLaunchpad && card?.Provider) {
    enabledPlatSet.add(normalizePlatformId(card.Provider));
  }
  const visiblePlatforms = ORDERED_PLATFORMS.filter((p) => enabledPlatSet.has(p));

  const fallbackNonDesktopCarrier =
    infra.browserProfiles?.find((b) => !isDesktopCarrier(b.Id))?.Id || 'Chrome:Default';

  const resolveServerConfig = (): ComposerConfigState => {
    if (!isLaunchpad && card) {
      const prov = normalizePlatformId(card.Provider);
      let carr =
        card.Carrier ||
        card.BrowserProfile ||
        infra.engineConfig?.DefaultBrowserProfile ||
        fallbackNonDesktopCarrier;
      if (prov !== 'chatgpt' && isDesktopCarrier(carr)) {
        carr = card.CarrierByProvider?.[prov] || fallbackNonDesktopCarrier;
      }
      return {
        promptMode: platformMode(prov, card.PromptMode || 'mcp_task'),
        projectPrefix: card.ProjectPrefix || '',
        targetMode: card.TargetMode === 'new_window' ? 'new_window' : 'follow_window',
        provider: prov,
        carrier: carr,
        targetModel: card.TargetModel || 'inherit',
        reasoningEffort: card.ReasoningEffort || 'inherit',
        autoResendEnabled:
          card.AutoResendEnabled ?? card.AutoWakeupEnabled ?? arCfg?.enabled ?? true,
        stallSeconds:
          Number(card.StallSeconds) > 0
            ? Number(card.StallSeconds)
            : arCfg?.stall_seconds || 180,
        maxRetries:
          Number(card.MaxRetries) > 0
            ? Number(card.MaxRetries)
            : arCfg?.max_retries || 1,
      };
    }

    let prov = normalizePlatformId(launchpadBinding?.provider || 'chatgpt');
    if (!enabledPlatSet.has(prov)) {
      prov = visiblePlatforms[0] || 'chatgpt';
    }
    let carr =
      launchpadBinding?.carrier ||
      launchpadBinding?.browser_profile ||
      arCfg?.default_browser_profile ||
      infra.engineConfig?.DefaultBrowserProfile ||
      fallbackNonDesktopCarrier;
    if (prov !== 'chatgpt' && isDesktopCarrier(carr)) {
      carr = fallbackNonDesktopCarrier;
    }

    const samePlatform = prov === normalizePlatformId(launchpadBinding?.provider);
    const promptMode = platformMode(prov, samePlatform ? launchpadBinding?.prompt_mode : launchpadBinding?.prompt_mode_by_provider?.[prov]);
    return {
      promptMode,
      projectPrefix: (samePlatform ? launchpadBinding?.project_prefix : launchpadBinding?.project_prefix_by_provider?.[prov]) || '',
      targetMode: launchpadBinding?.target_mode === 'new_window' ? 'new_window' : 'follow_window',
      provider: prov,
      carrier: carr,
      targetModel: launchpadBinding?.target_model || arCfg?.default_target_model || 'inherit',
      reasoningEffort:
        launchpadBinding?.reasoning_effort || arCfg?.default_reasoning_effort || 'inherit',
      autoResendEnabled: (samePlatform ? launchpadBinding?.auto_resend_enabled : undefined) ?? (promptMode === 'direct' ? false : arCfg?.enabled ?? true),
      stallSeconds: Number(launchpadBinding?.stall_seconds || arCfg?.stall_seconds || 180),
      maxRetries: Number(launchpadBinding?.max_retries || arCfg?.max_retries || 1),
    };
  };

  const serverCfg = resolveServerConfig();
  const serverRev = snapshot?.rev || '';
  const serverSlot = useRef({ key: effectiveBindingKey, config: serverCfg });
  if (serverSlot.current.key !== effectiveBindingKey) serverSlot.current = { key: effectiveBindingKey, config: serverCfg };
  const latestServer = serverSlot.current;
  latestServer.config = serverCfg;
  let activeLock = currentConfigLock(effectiveBindingKey);
  if (
    activeLock && !configCommitChains.has(effectiveBindingKey) &&
    serverRev &&
    serverRev !== activeLock.baseRev &&
    doesLockPatchMatchServer(activeLock.patch, serverCfg)
  ) {
    optimisticLocks.delete(effectiveBindingKey);
    activeLock = undefined;
  }
  const cfg: ComposerConfigState = activeLock
    ? { ...serverCfg, ...activeLock.patch }
    : serverCfg;

  useEffect(() => {
    onTargetSelectionChange?.(cfg.provider, cfg.carrier, cfg.projectPrefix);
  }, [cfg.provider, cfg.carrier, cfg.projectPrefix, onTargetSelectionChange]);

  useEffect(() => {
    setEntryMenuOpen(false);
  }, [effectiveBindingKey, cfg.provider]);

  useEffect(() => {
    if (!entryMenuOpen) return;
    setEntryDraft(cfg.projectPrefix);
    requestAnimationFrame(() => {
      entryInputRef.current?.focus();
      entryInputRef.current?.select();
    });
  }, [entryMenuOpen]);

  const commitConfigPatch = (patch: Partial<ComposerConfigState>) => {
    const currentPatch = currentConfigLock(effectiveBindingKey)?.patch;
    const mergedPatch = { ...currentPatch, ...patch };
    const lockEntry: OptimisticLockEntry = {
      until: Date.now() + OPTIMISTIC_LOCK_MS,
      baseRev: serverRev,
      patch: mergedPatch,
    };

    optimisticLocks.set(effectiveBindingKey, lockEntry);
    setTick((t) => t + 1);

    const changedFields: string[] = [];
    const actionPayload: Record<string, unknown> = {
      action: 'set_task_composer_config',
      session_key: effectiveBindingKey,
    };
    if (patch.targetMode !== undefined) {
      actionPayload.target_mode = patch.targetMode;
      changedFields.push('target_mode');
    }
    const restoreLaunchpadPreset = isLaunchpad && patch.provider !== undefined;
    if (patch.promptMode !== undefined && !restoreLaunchpadPreset) {
      actionPayload.prompt_mode = patch.promptMode;
      changedFields.push('prompt_mode');
    }
    if (patch.projectPrefix !== undefined && patch.provider === undefined) {
      // A provider switch restores its prefix on the hub; only an input edit overrides it.
      actionPayload.project_prefix = patch.projectPrefix;
      changedFields.push('project_prefix');
    }
    if (patch.provider !== undefined) {
      actionPayload.provider = patch.provider;
      changedFields.push('provider');
    } else if (patch.projectPrefix !== undefined || patch.promptMode !== undefined || patch.autoResendEnabled !== undefined) {
      actionPayload.target_provider = currentPatch?.provider ?? serverCfg.provider;
    }
    if (patch.carrier !== undefined) {
      actionPayload.carrier = patch.carrier;
      actionPayload.browser_profile = patch.carrier;
      changedFields.push('carrier', 'browser_profile');
    }
    if (patch.targetModel !== undefined) {
      actionPayload.target_model = patch.targetModel;
      changedFields.push('target_model');
    }
    if (patch.reasoningEffort !== undefined) {
      actionPayload.reasoning_effort = patch.reasoningEffort;
      changedFields.push('reasoning_effort');
    }
    if (patch.autoResendEnabled !== undefined && !restoreLaunchpadPreset) {
      actionPayload.auto_resend_enabled = patch.autoResendEnabled;
      changedFields.push('auto_resend_enabled');
    }
    if (patch.stallSeconds !== undefined) {
      actionPayload.stall_seconds = patch.stallSeconds;
      changedFields.push('stall_seconds');
    }
    if (patch.maxRetries !== undefined) {
      actionPayload.max_retries = patch.maxRetries;
      changedFields.push('max_retries');
    }
    actionPayload.changed_fields = changedFields;

    const commit = (configCommitChains.get(effectiveBindingKey) ?? Promise.resolve())
      .catch(() => {})
      .then(async () => {
        await postStudioAction(infra.shieldBaseUrl, infra.studioToken, actionPayload);
        if (optimisticLocks.get(effectiveBindingKey) === lockEntry) {
          lockEntry.until = Date.now() + OPTIMISTIC_LOCK_MS;
          if (unlockTimerRef.current !== null) window.clearTimeout(unlockTimerRef.current);
          unlockTimerRef.current = window.setTimeout(() => setTick((t) => t + 1), OPTIMISTIC_LOCK_MS + 40);
        }
        onActionSettled();
      });
    configCommitChains.set(effectiveBindingKey, commit);
    void commit
      .catch((err) => {
        if (optimisticLocks.get(effectiveBindingKey) === lockEntry) {
          optimisticLocks.delete(effectiveBindingKey);
          setTick((t) => t + 1);
        }
        onToast(friendlyHostError(err, '保存配置失败'), 'error');
      })
      .finally(() => {
        if (configCommitChains.get(effectiveBindingKey) === commit) configCommitChains.delete(effectiveBindingKey);
      });
  };

  // Connected providers set
  const connectedRaw =
    card?.ConnectedProviders ?? snapshot?.web_bridge?.connected_providers ?? [];
  const connectedSet = new Set<PlatformId>(
    connectedRaw.map((p) => normalizePlatformId(p))
  );
  if (infra.display?.Running && !infra.display?.IsFault) {
    connectedSet.add('chatgpt');
  }
  if (infra.publicTunnel?.Running) {
    for (const ep of infra.profiles?.EnabledPlatforms || []) {
      connectedSet.add(normalizePlatformId(ep));
    }
  }

  // Unified dynamic + server/local cached model catalogs (ZERO hardcoded models)
  const resolveProviderModels = (plat: PlatformId): ModelCatalogItem[] => {
    const candidates: unknown[] = [
      card?.AvailableModelsByProvider?.[plat],
      card && normalizePlatformId(card.Provider) === plat
        ? card.AvailableModels
        : undefined,
      snapshot?.web_bridge?.available_models_by_provider?.[plat] ??
        snapshot?.web_bridge?.AvailableModelsByProvider?.[plat],
      plat === 'chatgpt'
        ? snapshot?.web_bridge?.available_models ??
          snapshot?.web_bridge?.AvailableModels
        : undefined,
      snapshot?.web_bridge?.cached_models_by_provider?.[plat] ??
        snapshot?.web_bridge?.CachedModelsByProvider?.[plat],
    ];

    let resolved: ModelCatalogItem[] = [];
    for (const candidate of candidates) {
      const normalized = normalizeModelCatalogList(candidate, plat);
      if (normalized.length > 0) {
        resolved = normalized;
        break;
      }
    }

    const cacheKey = getProviderModelsCacheKey(plat);
    if (resolved.length > 0) {
      try {
        localStorage.setItem(cacheKey, JSON.stringify(resolved));
      } catch {
        // Ignore storage errors
      }
      return resolved;
    }

    try {
      const rawCached = localStorage.getItem(cacheKey);
      if (rawCached) {
        return normalizeModelCatalogList(JSON.parse(rawCached), plat);
      }
    } catch {
      // Ignore invalid cache
    }
    return [];
  };

  const modelsByPlatform: Record<PlatformId, ModelCatalogItem[]> = {
    chatgpt: resolveProviderModels('chatgpt'),
    gemini: resolveProviderModels('gemini'),
    claude: resolveProviderModels('claude'),
  };

  const selectedPlatform: PlatformId = cfg.provider;
  const rawTargetModel = (cfg.targetModel || 'inherit').trim();
  const isInheritModel = !rawTargetModel || rawTargetModel.toLowerCase() === 'inherit';
  const activeDynamicModel = !isInheritModel
    ? modelsByPlatform[selectedPlatform].find(
        (m) => m.id.toLowerCase() === rawTargetModel.toLowerCase()
      )
    : undefined;
  const selectedModel: string = isInheritModel
    ? 'inherit'
    : activeDynamicModel?.id || rawTargetModel;
  const activeModelLabel: string =
    selectedModel === 'inherit'
      ? '默认'
      : activeDynamicModel?.label ||
        activeDynamicModel?.id ||
        formatFriendlyModelName(rawTargetModel);

  const modelTriggerDisplay = `${PLATFORM_LABELS[selectedPlatform]} · ${activeModelLabel}`;
  const modelTriggerTooltip =
    selectedModel === 'inherit'
      ? card &&
        normalizePlatformId(card.Provider) === selectedPlatform &&
        card.WebCurrentModel
        ? `${PLATFORM_LABELS[selectedPlatform]} · 默认（跟随网页当前模型：${card.WebCurrentModel}）`
        : `${PLATFORM_LABELS[selectedPlatform]} · 默认（跟随网页当前模型）`
      : `${PLATFORM_LABELS[selectedPlatform]} · ${activeModelLabel}`;

  const handleSelectModel = (nextProv: PlatformId, nextModelId: string, labelForToast: string) => {
    const patch: Partial<ComposerConfigState> = {
      provider: nextProv,
      targetModel: nextModelId,
    };

    if (nextProv !== cfg.provider) {
      const binding = snapshot?.web_bridge?.session_bindings?.[effectiveBindingKey];
      patch.projectPrefix = binding?.project_prefix_by_provider?.[nextProv] || '';
      if (isLaunchpad) {
        patch.promptMode = platformMode(nextProv, binding?.prompt_mode_by_provider?.[nextProv]);
        patch.autoResendEnabled = patch.promptMode !== 'direct';
      } else {
        patch.targetMode = 'new_window';
      }
      const savedForPlat =
        card?.CarrierByProvider?.[nextProv] ||
        launchpadBinding?.carrier_by_provider?.[nextProv] ||
        '';
      if (savedForPlat && (nextProv === 'chatgpt' || !isDesktopCarrier(savedForPlat))) {
        patch.carrier = savedForPlat;
      } else if (nextProv !== 'chatgpt' && isDesktopCarrier(cfg.carrier)) {
        patch.carrier = fallbackNonDesktopCarrier;
      }
    } else if (nextProv !== 'chatgpt' && isDesktopCarrier(cfg.carrier)) {
      patch.carrier = fallbackNonDesktopCarrier;
    }

    if (nextProv !== 'chatgpt') {
      patch.reasoningEffort = 'inherit';
    } else if (nextModelId !== 'inherit' && /-instant$/i.test(nextModelId)) {
      patch.reasoningEffort = 'none';
    } else if (
      nextModelId !== 'inherit' &&
      normalizeChatgptEffort(cfg.reasoningEffort) === 'none'
    ) {
      patch.reasoningEffort = 'standard';
    }

    setModelMenuOpen(false);
    commitConfigPatch(patch);
    onToast(!isLaunchpad && nextProv !== cfg.provider ? '下次发送将在新平台开启新会话。' : `✓ 本任务模型已设为：${labelForToast}`, 'success');
  };

  // Bidirectional GPT Instant <-> Thinking linkage across live dynamic catalog
  const handleSelectEffort = (rawEffortVal: string) => {
    const nextEffort = rawEffortVal;
    const patch: Partial<ComposerConfigState> = {
      reasoningEffort: nextEffort === 'standard' ? 'standard' : nextEffort,
    };

    const effBaseModel = (
      selectedModel !== 'inherit' ? selectedModel : card?.WebCurrentModel || ''
    ).trim();

    if (effBaseModel && modelsByPlatform.chatgpt.length > 0) {
      if (
        ['low', 'medium', 'high', 'xhigh', 'standard'].includes(nextEffort) &&
        /-instant$/i.test(effBaseModel)
      ) {
        const candidateThinking = effBaseModel.replace(/-instant$/i, '-thinking');
        const matched = modelsByPlatform.chatgpt.find(
          (m) => m.id.toLowerCase() === candidateThinking.toLowerCase()
        );
        if (matched) patch.targetModel = matched.id;
      } else if (nextEffort === 'none' && /-thinking$/i.test(effBaseModel)) {
        const candidateInstant = effBaseModel.replace(/-thinking$/i, '-instant');
        const matched = modelsByPlatform.chatgpt.find(
          (m) => m.id.toLowerCase() === candidateInstant.toLowerCase()
        );
        if (matched) patch.targetModel = matched.id;
      }
    }

    commitConfigPatch(patch);
  };

  // Carrier options (filter Desktop:ChatGPT out whenever provider is gemini or claude!)
  const rawCarriers = [
    ...(infra.browserProfiles || []).map((b) => ({
      Id: b.Id,
      Label: b.Label || formatShortCarrier(b.Id),
    })),
  ];
  if (rawCarriers.length === 0) {
    rawCarriers.push({ Id: 'Chrome:Default', Label: 'Chrome 默认' });
  }
  if (
    cfg.provider === 'chatgpt' &&
    !rawCarriers.some((c) => c.Id.toLowerCase() === 'desktop:chatgpt')
  ) {
    rawCarriers.unshift({ Id: 'Desktop:ChatGPT', Label: 'ChatGPT 桌面端' });
  }
  const carrierOptions = rawCarriers.filter(
    (c) => cfg.provider === 'chatgpt' || !isDesktopCarrier(c.Id)
  );
  if (
    cfg.carrier &&
    (cfg.provider === 'chatgpt' || !isDesktopCarrier(cfg.carrier)) &&
    !carrierOptions.some((c) => c.Id.toLowerCase() === cfg.carrier.toLowerCase())
  ) {
    carrierOptions.push({ Id: cfg.carrier, Label: formatShortCarrier(cfg.carrier) });
  }

  // 4-State Send Button Matrix (`#L5593-L5645`) with direct-chat mode semantics
  const hasText = draft.trim().length > 0;
  const isDirectChat = cfg.promptMode === 'direct';
  const requiresText = isLaunchpad || (isDirectChat && cfg.targetMode !== 'new_window');
  let sendStateClass = 'state-blue';
  let sendLabel = isDirectChat ? '发送至网页 ↗' : '🚀 在网页发起新任务 ↗';
  if (isLaunchpad) {
    sendStateClass = 'state-blue';
    sendLabel = isDirectChat ? '发送至网页 ↗' : '🚀 在网页发起新任务 ↗';
  } else if (cfg.targetMode === 'new_window') {
    sendStateClass = 'state-blue';
    sendLabel = isDirectChat
      ? hasText
        ? '新窗口发送 ↗'
        : '开启新对话 ↗'
      : hasText
        ? '🚀 新建交接并发送 ↗'
        : '🚀 新建网页交接 ↗';
  } else if (hasText) {
    sendStateClass = 'state-dark';
    sendLabel = isDirectChat ? '发送消息 ↗' : '⚡ 发送消息 ↗';
  } else if (isDirectChat) {
    sendStateClass = 'state-dark';
    sendLabel = '发送消息 ↗';
  } else {
    sendStateClass = 'state-amber';
    sendLabel = '⚡ 发送“请继续” ↗';
  }

  const executeSend = async (opts?: {
    deferUntilStopped?: boolean;
    stopAndRetire?: boolean;
  }) => {
    if (sending) return;
    const trimmed = draft.trim();
    if (requiresText && !trimmed) {
      onToast(isDirectChat ? '请先输入要发送的消息内容' : '请先输入新任务目标或首句指令', 'warning');
      return;
    }

    const deferUntilStopped = Boolean(opts?.deferUntilStopped);
    const stopAndRetire = Boolean(opts?.stopAndRetire);

    setSending(true);
    try {
      await waitForConfigCommits(effectiveBindingKey);
      const sendCfg = {
        ...latestServer.config,
        ...currentConfigLock(effectiveBindingKey)?.patch,
      };
      if (isLaunchpad) {
        const res = await postStudioAction<{
          ok: boolean;
          task_id?: string;
          session_key?: string;
          prompt?: string;
          Prompt?: string;
          message?: { prompt?: string };
        }>(infra.shieldBaseUrl, infra.studioToken, {
          action: 'create_task',
          prompt_mode: sendCfg.promptMode,
          project_prefix: sendCfg.projectPrefix,
          auto_resend_enabled: sendCfg.autoResendEnabled,
          user_text: trimmed,
          provider: sendCfg.provider,
          browser_profile: sendCfg.carrier,
          carrier: sendCfg.carrier,
          target_model: sendCfg.targetModel,
          reasoning_effort: sendCfg.reasoningEffort,
          open_browser: true,
          is_single_pane_replace: paneCount === 1,
        });

        const copiedPrompt = res?.message?.prompt || res?.prompt || res?.Prompt;
        if (copiedPrompt) {
          void hostRpc('copy_clipboard', { text: copiedPrompt });
        }

        onDraftChange('');
        const mintedKey = res.task_id || res.session_key || '';
        onToast(
          sendCfg.promptMode === 'direct' ? '✓ 已下发消息至网页端' : '✓ 已立项并下发首条指令',
          'success'
        );
        if (mintedKey && mintedKey !== '__new_task__') {
          onTaskCreated(mintedKey);
        } else {
          onActionSettled();
        }
        return;
      }

      const mode =
        sendCfg.targetMode === 'new_window'
          ? 'new_window_handover'
          : trimmed
            ? 'custom_message'
            : 'in_place_wakeup';

      const res = await postStudioAction<{
        ok: boolean;
        prompt?: string;
        Prompt?: string;
        handover_url?: string;
        message?: { prompt?: string };
      }>(infra.shieldBaseUrl, infra.studioToken, {
        action: 'enqueue_message',
        session_key: sessionKey,
        wfr_id: card?.WfrId || sessionKey,
        target_title: card?.ShortTitle || card?.Title || '',
        mode,
        user_text: trimmed,
        command_count: card?.CommandCount || 0,
        progress_percent: card?.ProgressPercent || 0,
        provider: sendCfg.provider,
        browser_profile: sendCfg.carrier,
        carrier: sendCfg.carrier,
        target_model: sendCfg.targetModel,
        reasoning_effort: sendCfg.reasoningEffort,
        defer_until_stopped: deferUntilStopped,
        stop_and_retire: stopAndRetire,
        open_browser: mode === 'new_window_handover' && !deferUntilStopped,
        is_single_pane_replace: paneCount <= 1,
      });

      const copiedPrompt = res?.message?.prompt || res?.prompt || res?.Prompt;
      if (copiedPrompt) {
        void hostRpc('copy_clipboard', { text: copiedPrompt });
      }

      if (trimmed) {
        onDraftChange('');
      }

      if (mode === 'new_window_handover' && deferUntilStopped) {
        onToast('⏳ 已排队：原网页本轮停稳后将自动开启新窗接力', 'info');
      } else if (mode === 'new_window_handover') {
        onToast('🚀 已发起新窗口接力交接（交接单已复制）', 'success');
      } else if (mode === 'in_place_wakeup') {
        onToast('⚡ 已发送“请继续”唤醒指令', 'success');
      } else {
        onToast('✓ 消息已加入网页派发队列', 'success');
      }
      onActionSettled();
    } catch (err) {
      onToast(friendlyHostError(err, '派发失败'), 'error');
    } finally {
      setSending(false);
    }
  };

  const handleSendClick = () => {
    if (sending) return;
    if (requiresText && !draft.trim()) {
      onToast(isDirectChat ? '请先输入要发送的消息内容' : '请先输入新任务目标或首句指令', 'warning');
      return;
    }

    const hasPendingHandover = Boolean(
      card?.PendingQueue?.some((q) => q.mode === 'new_window_handover')
    );

    if (
      !isLaunchpad &&
      cfg.targetMode === 'new_window' &&
      card?.VitalState === 'LIVE' &&
      !hasPendingHandover
    ) {
      setLiveHandoverOpen(true);
      return;
    }

    void executeSend();
  };

  const handleLiveHandoverDecision = (decision: LiveHandoverDecision) => {
    setLiveHandoverOpen(false);
    if (decision === 'cancel') {
      onToast('已取消新窗口交接（原网页继续运行，草稿已保留）', 'info');
      return;
    }
    if (decision === 'stop_and_retire') {
      void executeSend({ deferUntilStopped: false, stopAndRetire: true });
      return;
    }
    void executeSend({ deferUntilStopped: true, stopAndRetire: false });
  };

  const handleSaveGeminiEntry = () => {
    const prefix = geminiPrefix(entryDraft);
    if (prefix === null) {
      onToast('请输入 Gemini 账号入口（如 /u/1/app）或 Gem 链接。', 'warning');
      return;
    }
    setEntryDraft(prefix);
    if (prefix !== cfg.projectPrefix) {
      commitConfigPatch({ projectPrefix: prefix });
    }
    setEntryMenuOpen(false);
  };

  const handleClearGeminiEntry = () => {
    setEntryDraft('');
    if (cfg.projectPrefix) {
      commitConfigPatch({ projectPrefix: '' });
    }
    setEntryMenuOpen(false);
  };

  const currentEffortValue = normalizeChatgptEffort(cfg.reasoningEffort);
  const effortLockedToWeb = cfg.provider === 'gemini' || cfg.provider === 'claude';

  const placeholderText = isLaunchpad
    ? isDirectChat
      ? `输入要发送给 ${formatProviderBadge(cfg.provider)} 网页的消息（Enter 发送，Shift+Enter 换行）...`
      : '输入新任务目标或问题（按 Enter 立项并下发，Shift+Enter 换行）...'
    : cfg.targetMode === 'new_window'
      ? isDirectChat
        ? `输入要在新 ${formatProviderBadge(cfg.provider)} 网页发送的消息...`
        : '输入追加指令（留空点击右侧按钮直接携带本任务进度账本开启新窗口交接）...'
      : isDirectChat
        ? `输入发往当前 ${formatProviderBadge(cfg.provider)} 网页的消息（Enter 发送，Shift+Enter 换行）...`
        : `输入发往当前 ${formatProviderBadge(cfg.provider)} 网页的消息（留空点击右侧按钮直接发“请继续”）...`;

  return (
    <div className={`composer-dock ${isLaunchpad ? 'zero-task' : ''}`.trim()}>
      <div className="composer-pod">
        {/* Top Area: Borderless Serif Textarea (`Message #4 item 1`) */}
        <textarea
          ref={(el) => {
            if (textareaRef) textareaRef.current = el;
          }}
          className="composer-textarea"
          placeholder={placeholderText}
          value={draft}
          onInput={(e) => onDraftChange((e.currentTarget as HTMLTextAreaElement).value)}
          onKeyDown={(e) => {
            if (e.key === 'Enter' && !e.shiftKey) {
              // Mandatory IME composition guard
              if (e.isComposing || (e as any).keyCode === 229) return;
              e.preventDefault();
              handleSendClick();
            }
          }}
        />

        <div className="composer-middle-row composer-toolbar">
          {isLaunchpad && (
            <div className="segmented-toggle" role="group" aria-label="提示词模式">
              {(['direct', 'mcp_task'] as const).map(mode => (
                <button key={mode} type="button" className={'seg-btn' + (cfg.promptMode === mode ? ' active' : '')}
                  aria-pressed={cfg.promptMode === mode}
                  onClick={() => { if (mode !== cfg.promptMode) commitConfigPatch({ promptMode: mode, autoResendEnabled: mode !== 'direct' }); }}>
                  {mode === 'direct' ? '直发原文' : 'MCP 任务'}
                </button>
              ))}
            </div>
          )}
          {!isLaunchpad && (
            <div className="segmented-toggle" role="group" aria-label="派发窗口模式">
              <button
                type="button"
                className={`seg-btn ${cfg.targetMode === 'follow_window' ? 'active' : ''}`}
                title="发往当前任务绑定的原网页窗口；留空发送“请继续”，输入文字则原样发送"
                onClick={() => commitConfigPatch({ targetMode: 'follow_window' })}
              >
                {isNarrow ? '原窗' : '跟随原窗口'}
              </button>
              <button
                type="button"
                className={`seg-btn ${cfg.targetMode === 'new_window' ? 'active handover' : ''}`}
                title="在选定载体中开启新窗口，并自动注入本任务的完整进度交接单"
                onClick={() => commitConfigPatch({ targetMode: 'new_window' })}
              >
                {isNarrow ? '新窗交接' : '新建网页交接'}
              </button>
            </div>
          )}

          {/* Custom Upward-Opening Grouped Model Disclosure (`viewport-aware-dropdowns`: button[aria-expanded] + div) */}
          <div className="composer-model-anchor" ref={modelAnchorRef}>
            <button
              type="button"
              className="composer-model-trigger"
              style={{ maxWidth: isNarrow ? '168px' : '228px' }}
              aria-expanded={modelMenuOpen}
              title={modelTriggerTooltip}
              onClick={() => {
                setEntryMenuOpen(false);
                setModelMenuOpen((prev) => !prev);
              }}
            >
              <span className="truncate-1">{`🤖 ${modelTriggerDisplay}`}</span>
              <span aria-hidden="true" style={{ fontSize: '10px', opacity: 0.75 }}>
                ▾
              </span>
            </button>

            {modelMenuOpen && (
              <div className="composer-model-panel">
                {visiblePlatforms.map((plat) => {
                  const isFolded = Boolean(collapsedGroups[plat]);
                  const isOnline = connectedSet.has(plat);
                  const platModels = modelsByPlatform[plat];
                  const platTitle = PLATFORM_LABELS[plat];
                  const isDefaultSelected =
                    selectedPlatform === plat && selectedModel === 'inherit';

                  return (
                    <div key={plat}>
                      <button
                        type="button"
                        className="model-group-header-btn"
                        aria-expanded={!isFolded}
                        onClick={(e) => {
                          e.stopPropagation();
                          setCollapsedGroups((prev) => ({
                            ...prev,
                            [plat]: !prev[plat],
                          }));
                        }}
                      >
                        <span>{`${isFolded ? '▸' : '▾'} ${platTitle}`}</span>
                        {!isOnline && (
                          <span className="model-group-offline-tag">(未连接)</span>
                        )}
                      </button>

                      {!isFolded && (
                        <>
                          <button
                            type="button"
                            className={`model-option-btn ${isDefaultSelected ? 'selected' : ''}`}
                            onClick={() =>
                              handleSelectModel(
                                plat,
                                'inherit',
                                `${platTitle} · 默认`
                              )
                            }
                          >
                            <span className="truncate-1">默认 (跟随网页)</span>
                            {isDefaultSelected && <span aria-hidden="true">✓</span>}
                          </button>

                          {platModels.map((m) => {
                            const isSelected =
                              selectedPlatform === plat &&
                              selectedModel.toLowerCase() === m.id.toLowerCase();
                            const mLabel = m.label || m.id;
                            return (
                              <button
                                key={`${plat}_${m.id}`}
                                type="button"
                                className={`model-option-btn ${isSelected ? 'selected' : ''}`}
                                onClick={() =>
                                  handleSelectModel(
                                    plat,
                                    m.id,
                                    `${platTitle} · ${mLabel}`
                                  )
                                }
                              >
                                <span className="truncate-1">{mLabel}</span>
                                {isSelected && <span aria-hidden="true">✓</span>}
                              </button>
                            );
                          })}
                        </>
                      )}
                    </div>
                  );
                })}
              </div>
            )}
          </div>

          {/* Reasoning Effort Select (ChatGPT only; hidden on Gemini/Claude where web controls effort) */}
          {!effortLockedToWeb && (
            <select
              className="composer-pill-select"
              style={{ maxWidth: isNarrow ? '136px' : '168px', paddingRight: '24px' }}
              aria-label="思考强度"
              title="选择模型思考强度（Instant 与 Thinking 模型支持自动双向联动）"
              value={currentEffortValue}
              onChange={(e) =>
                handleSelectEffort((e.currentTarget as HTMLSelectElement).value)
              }
            >
              {!CHATGPT_EFFORT_OPTIONS.some((o) => o.value === currentEffortValue) && (
                <option value={currentEffortValue}>{`🧠 ${currentEffortValue}`}</option>
              )}
              {CHATGPT_EFFORT_OPTIONS.map((opt) => (
                <option key={opt.value} value={opt.value}>
                  {isNarrow ? opt.shortLabel : opt.label}
                </option>
              ))}
            </select>
          )}

          {/* Host Carrier Select */}
          <select
            className="composer-pill-select"
            style={{ maxWidth: isNarrow ? '180px' : '236px', paddingRight: '24px' }}
            aria-label="宿主载体"
            title="按任务独立绑定目标浏览器或 ChatGPT 桌面端"
            value={
              carrierOptions.find((c) => c.Id.toLowerCase() === cfg.carrier.toLowerCase())?.Id ||
              cfg.carrier
            }
            onChange={(e) =>
              commitConfigPatch({
                carrier: (e.currentTarget as HTMLSelectElement).value,
              })
            }
          >
            {carrierOptions.map((c) => {
              const isDesk =
                c.Id.trim().toLowerCase() === 'desktop:chatgpt' ||
                isDesktopCarrier(c.Id);
              const icon = isDesk ? '💻' : '🌐';
              const cleanLabel =
                c.Id.trim().toLowerCase() === 'desktop:chatgpt'
                  ? 'ChatGPT 桌面端'
                  : cleanCarrierLabel(c.Label) || formatShortCarrier(c.Id);
              return (
                <option key={c.Id} value={c.Id}>
                  {`${icon} ${cleanLabel}`}
                </option>
              );
            })}
          </select>

          {cfg.provider === 'gemini' && (
            <div className="composer-entry-anchor" ref={entryAnchorRef}>
              <button
                type="button"
                className={`composer-entry-trigger ${cfg.projectPrefix ? 'has-value' : ''}`.trim()}
                aria-expanded={entryMenuOpen}
                title={
                  cfg.projectPrefix
                    ? `当前 Gemini 入口：${cfg.projectPrefix}（点击修改或恢复默认）`
                    : '可选：指定多账号入口（如 /u/1/app）或 Gem 链接，留空默认 /app'
                }
                onClick={() => {
                  setModelMenuOpen(false);
                  setEntryMenuOpen((prev) => !prev);
                }}
              >
                <span className="truncate-1">{formatGeminiEntryBadge(cfg.projectPrefix)}</span>
                <span aria-hidden="true" style={{ fontSize: '10px', opacity: 0.7 }}>
                  ▾
                </span>
              </button>

              {entryMenuOpen && (
                <div className="composer-entry-panel">
                  <div className="composer-entry-panel-head">
                    <span className="composer-entry-panel-title">Gemini 可选入口</span>
                    <span className="composer-entry-panel-hint">留空默认 /app</span>
                  </div>
                  <input
                    ref={entryInputRef}
                    className="composer-entry-input"
                    aria-label="Gemini 可选入口"
                    value={entryDraft}
                    placeholder="/u/1/app 或粘贴 Gem 链接"
                    onInput={(e) => setEntryDraft((e.currentTarget as HTMLInputElement).value)}
                    onKeyDown={(e) => {
                      if (e.key === 'Enter' && !e.isComposing) {
                        e.preventDefault();
                        handleSaveGeminiEntry();
                      }
                    }}
                  />
                  <div className="composer-entry-panel-actions">
                    <button
                      type="button"
                      className="composer-entry-clear-btn"
                      disabled={!entryDraft && !cfg.projectPrefix}
                      onClick={handleClearGeminiEntry}
                    >
                      恢复默认
                    </button>
                    <button
                      type="button"
                      className="composer-entry-save-btn"
                      onClick={handleSaveGeminiEntry}
                    >
                      确定
                    </button>
                  </div>
                </div>
              )}
            </div>
          )}
        </div>

        {/* Bottom Row: Left Auto-Resend Guard + Right 4-State Animated Send CTA */}
        <div className="composer-bottom-row composer-toolbar">
          <div className="auto-resend-row">
            <label
              className="composer-checkbox-label"
              title="按任务独立开启或关闭停顿自动重发守护"
            >
              <input
                type="checkbox"
                checked={cfg.autoResendEnabled}
                onChange={(e) =>
                  commitConfigPatch({
                    autoResendEnabled: (e.currentTarget as HTMLInputElement).checked,
                  })
                }
              />
              <span>{isNarrow ? '重发' : '自动重发'}</span>
            </label>

            {cfg.autoResendEnabled && (
              <>
                <select
                  className="composer-mini-select"
                  aria-label="停顿阈值"
                  title="选择停顿多久后自动触发重发（默认停顿 3 分钟）"
                  value={String(cfg.stallSeconds)}
                  onChange={(e) =>
                    commitConfigPatch({
                      stallSeconds:
                        Number((e.currentTarget as HTMLSelectElement).value) || 180,
                    })
                  }
                >
                  {!STALL_PRESETS.some((p) => p.value === cfg.stallSeconds) && (
                    <option value={String(cfg.stallSeconds)}>
                      {cfg.stallSeconds < 60
                        ? `停顿 ${cfg.stallSeconds} 秒`
                        : `停顿 ${Math.round(cfg.stallSeconds / 60)} 分钟`}
                    </option>
                  )}
                  {STALL_PRESETS.map((p) => (
                    <option key={p.value} value={String(p.value)}>
                      {isNarrow ? p.shortLabel : p.label}
                    </option>
                  ))}
                </select>

                <select
                  className="composer-mini-select"
                  aria-label="最大自动重试次数"
                  title="选择原窗口连续唤醒重试几次无果后自动切换新窗口交接（默认重试 1 次）"
                  value={String(cfg.maxRetries)}
                  onChange={(e) =>
                    commitConfigPatch({
                      maxRetries: Number((e.currentTarget as HTMLSelectElement).value) || 1,
                    })
                  }
                >
                  {!RETRY_PRESETS.some((r) => r.value === cfg.maxRetries) && (
                    <option value={String(cfg.maxRetries)}>
                      {isNarrow ? `${cfg.maxRetries}次` : `重试 ${cfg.maxRetries} 次`}
                    </option>
                  )}
                  {RETRY_PRESETS.map((r) => (
                    <option key={r.value} value={String(r.value)}>
                      {isNarrow ? r.shortLabel : r.label}
                    </option>
                  ))}
                </select>
              </>
            )}
          </div>

          <button
            type="button"
            className={`composer-send-cta ${sendStateClass}`}
            disabled={sending || (requiresText && !hasText)}
            onClick={handleSendClick}
          >
            <span>{sending ? '派发中…' : sendLabel}</span>
          </button>
        </div>
      </div>

      {/* Live Handover 3-Choice Safety Dialog (`#L4355-L4480`) */}
      <LiveHandoverConfirmDialog
        open={liveHandoverOpen}
        providerLabel={formatProviderBadge(cfg.provider)}
        onDecision={handleLiveHandoverDecision}
      />
    </div>
  );
}
