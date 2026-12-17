const copy = {
  en: {
    title: 'Display control', refresh: 'Refresh', current: 'Current display',
    restore: 'Restore physical displays', profiles: 'Virtual display profiles', displays: 'Active displays',
    profilesEmpty: 'No saved profiles. Create one in the MinimalDisplay app, then refresh.',
    displaysEmpty: 'No active displays reported.', confirmTitle: 'Switch virtual display?',
    cancel: 'Cancel', switch: 'Switch', active: 'In use', updated: 'Updated',
    loading: 'Reading display status…', unavailable: 'Status unavailable',
    physical: 'Physical displays', builtIn: 'Built-in display', external: 'External display',
    virtual: 'Virtual display', unknownMode: 'Resolution unavailable', hiDPI: 'HiDPI',
    recovery: 'Display recovery needed', recoveryDetail: 'Use Restore physical displays to finish recovery.',
    appStopped: 'MinimalDisplay will start when you switch.',
    changing: 'Switching display…', restoring: 'Restoring physical displays…',
    switched: 'Virtual display switched.', restored: 'Physical displays restored.',
    confirm: (name) => `Switch this Mac to “${name}”? Its physical displays may turn off and screen sharing may reconnect.`,
    messages: {
      missing_cli: 'Install MinimalDisplay with its command-line tool on this Mac, then refresh.',
      unsupported_os: 'Select a Mac with MinimalDisplay installed.',
      busy: 'A display operation is already running. Wait a moment, then refresh.',
      cli_error: 'MinimalDisplay could not complete the operation.',
      timeout: 'The response timed out. Refresh to check the current display before trying again.',
      offline: 'Could not reach the Mac. Check that Cindy is connected, then refresh.',
      invalid_profile: 'This profile is unavailable. Refresh the list.',
      invalid_response: 'The installed command returned an unexpected response. Check the MinimalDisplay version.',
      worker_error: 'Could not start the display service. Check that the plugin is enabled, then refresh.'
    }
  },
  'zh-CN': {
    title: '显示控制', refresh: '刷新', current: '当前显示',
    restore: '恢复物理屏', profiles: '虚拟屏方案', displays: '活动显示器',
    profilesEmpty: '还没有方案。请在 MinimalDisplay 应用中添加，再刷新此页。',
    displaysEmpty: '当前未检测到活动显示器。', confirmTitle: '切换虚拟屏？',
    cancel: '取消', switch: '切换', active: '使用中', updated: '有更新',
    loading: '正在读取显示状态…', unavailable: '无法读取状态',
    physical: '物理屏', builtIn: '内建显示器', external: '外接显示器',
    virtual: '虚拟屏', unknownMode: '分辨率未知', hiDPI: 'HiDPI',
    recovery: '需要恢复屏幕', recoveryDetail: '请选择「恢复物理屏」以完成恢复。',
    appStopped: '切换时将启动 MinimalDisplay。',
    changing: '正在切换虚拟屏…', restoring: '正在恢复物理屏…',
    switched: '已切换虚拟屏。', restored: '已恢复物理屏。',
    confirm: (name) => `将这台 Mac 切换到「${name}」？物理屏可能暂时关闭，屏幕共享可能重新连接。`,
    messages: {
      missing_cli: '请在这台 Mac 上安装包含命令行工具的 MinimalDisplay，然后刷新。',
      unsupported_os: '请选择安装了 MinimalDisplay 的 Mac。',
      busy: '正在执行显示操作，请稍候刷新。',
      cli_error: 'MinimalDisplay 未能完成操作。',
      timeout: '操作响应超时。请先刷新确认当前显示状态，再决定是否重试。',
      offline: '无法连接这台 Mac。请检查 Cindy 连接后刷新。',
      invalid_profile: '此方案当前不可用，请刷新列表。',
      invalid_response: '命令返回了无法识别的结果，请检查 MinimalDisplay 版本。',
      worker_error: '无法启动显示控制服务。请检查插件是否已启用，然后刷新。'
    }
  }
};

const el = (id) => document.getElementById(id);
const pending = new Map();
const channel = new BroadcastChannel('minimal-display-v1');
const dialog = el('confirm');
let language = 'en';
let snapshot;
let locked = true;
let stale = false;
let selectedProfile;
let notice;

function words() {
  return copy[language];
}

async function localize() {
  try {
    const response = await fetch('/app-context');
    const { context } = await response.json();
    const locale = context?.uiLocale ?? context?.locale;
    language = Object.hasOwn(copy, locale) ? locale : 'en';
  } catch {
    // Keep the last known host language while a connection is unavailable.
  }
  document.documentElement.lang = language;
  for (const item of document.querySelectorAll('[data-copy]')) {
    item.textContent = words()[item.dataset.copy];
  }
  if (selectedProfile) el('confirm-detail').textContent = words().confirm(selectedProfile.name);
  render();
}

channel.onmessage = ({ data }) => {
  if (data?.type === 'locale-changed') {
    void localize();
    return;
  }
  const request = pending.get(data?.requestId);
  if (!request) return;
  if (data.type === 'ack') request.ack();
  if (data.type === 'result') request.finish(data.result);
};

function call(method, profileId) {
  const requestId = Array.from(crypto.getRandomValues(new Uint8Array(16)),
    (byte) => byte.toString(16).padStart(2, '0')).join('');
  const packet = { type: 'request', requestId, method, profileId };
  const read = method === 'snapshot';

  return new Promise((resolve) => {
    let retry;
    let finished = false;
    let acknowledged = false;
    const deadline = setTimeout(() => finish({ ok: false, code: read && !acknowledged ? 'offline' : 'timeout' }),
      read ? 16_000 : 76_000);

    function finish(result) {
      if (finished) return;
      finished = true;
      clearTimeout(deadline);
      clearInterval(retry);
      pending.delete(requestId);
      resolve(result ?? { ok: false, code: 'worker_error' });
    }

    function send() {
      if (!finished) channel.postMessage(packet);
    }

    pending.set(requestId, {
      ack() { acknowledged = true; clearInterval(retry); },
      finish
    });

    async function connect() {
      if (!window.cindyMobile) {
        try {
          const response = await fetch('/wake', { signal: AbortSignal.timeout(3500) });
          const { state } = await response.json();
          if (['off', 'fused', 'asleep'].includes(state)) {
            finish({ ok: false, code: 'worker_error' });
            return;
          }
        } catch {
          if (!read) {
            finish({ ok: false, code: 'offline' });
            return;
          }
        }
      }
      if (finished) return;
      // Retry reads during bridge startup. Send display changes once.
      if (read) retry = setInterval(send, 650);
      send();
    }
    void connect();
  });
}

function node(tag, className, value) {
  const item = document.createElement(tag);
  item.className = className;
  if (value != null) item.textContent = value;
  return item;
}

function profileRow(profile, disabled) {
  const text = words();
  const row = node('li', profile.active ? 'profile is-active' : 'profile');
  const icon = node('span', profile.height > profile.width ? 'screen-mark portrait' : 'screen-mark');
  icon.setAttribute('aria-hidden', 'true');
  const description = node('div', 'profile-copy');
  description.append(
    node('p', 'profile-name', profile.name),
    node('p', 'meta', `${profile.width} × ${profile.height}${profile.hiDPI ? '  /  ' + text.hiDPI : ''}`)
  );
  row.append(icon, description);
  if (profile.active) {
    row.append(node('span', 'active-label', text.active));
  } else {
    if (profile.pendingApply) description.append(node('p', 'meta', text.updated));
    const button = node('button', 'quiet profile-button', text.switch);
    button.type = 'button';
    button.disabled = disabled;
    button.setAttribute('aria-label', `${text.switch} ${profile.name}`);
    button.addEventListener('click', () => {
      selectedProfile = profile;
      el('confirm-detail').textContent = words().confirm(profile.name);
      dialog.returnValue = 'cancel';
      dialog.showModal();
    });
    row.append(button);
  }
  return row;
}

function displayRow(display, onlyVirtualDisplay) {
  const text = words();
  const row = node('li', 'display-row');
  const description = node('div', 'display-copy');
  const mode = display.mode;
  const hz = mode?.refreshRate > 0 ? `  /  ${Math.round(mode.refreshRate)} Hz` : '';
  const name = onlyVirtualDisplay ? text.virtual : display.builtin ? text.builtIn : text.external;
  description.append(
    node('p', 'display-name', name),
    node('p', 'meta', mode ? `${mode.width} × ${mode.height}${hz}` : text.unknownMode)
  );
  row.append(description);
  return row;
}

function render() {
  const text = words();
  const status = snapshot?.status;
  const active = status?.activeProfile;
  el('refresh').disabled = locked;
  el('details').hidden = !status;
  const title = el('current-name');
  title.textContent = status
    ? status.recoveryRequired ? text.recovery : active?.name ?? text.physical
    : locked ? text.loading : text.unavailable;

  const detail = el('current-detail');
  detail.textContent = status?.recoveryRequired ? text.recoveryDetail
    : active ? `${active.width} × ${active.height}${active.hiDPI ? '  /  ' + text.hiDPI : ''}`
    : status && !status.appRunning ? text.appStopped : '';
  detail.hidden = !detail.textContent;

  const restore = el('restore');
  restore.hidden = !(active || status?.hasPendingRecovery || status?.recoveryRequired);
  restore.disabled = locked || stale || Boolean(status?.busy);
  if (status) {
    const switchDisabled = locked || stale || status.busy || status.recoveryRequired || !status.apisAvailable;
    el('profile-list').replaceChildren(...snapshot.profiles.map((profile) => profileRow(profile, switchDisabled)));
    el('profiles-empty').hidden = snapshot.profiles.length !== 0;
    el('display-list').replaceChildren(...status.displays.map((display) => displayRow(display,
      Boolean(active) && status.displays.length === 1 && !display.builtin)));
    el('displays-empty').hidden = status.displays.length !== 0;
  }

  const message = el('notice');
  message.hidden = !notice;
  message.dataset.tone = notice?.code ? 'error' : 'normal';
  message.textContent = notice?.code
    ? [text.messages[notice.code] ?? text.messages.worker_error, notice.detail].filter(Boolean).join(' ')
    : text[notice?.text] ?? '';
}

async function refresh(resultNotice) {
  locked = true;
  notice = resultNotice;
  render();
  const result = await call('snapshot');
  stale = !result.ok;
  if (result.ok) snapshot = result;
  notice = result.ok ? resultNotice : result;
  locked = false;
  render();
}

async function changeDisplay(method, profileId) {
  if (locked || stale) return;
  locked = true;
  notice = { text: method === 'switch' ? 'changing' : 'restoring' };
  render();
  const result = await call(method, profileId);
  const success = { text: method === 'switch' ? 'switched' : 'restored' };
  await refresh(result.ok ? success : result);
}

el('refresh').addEventListener('click', () => void refresh());
el('restore').addEventListener('click', () => void changeDisplay('restore'));
dialog.addEventListener('close', () => {
  const profile = selectedProfile;
  selectedProfile = undefined;
  if (dialog.returnValue === 'apply' && profile) void changeDisplay('switch', profile.id);
});
document.addEventListener('visibilitychange', () => {
  if (!document.hidden && !locked && !dialog.open) {
    void localize();
    void refresh();
  }
});

void localize();
void refresh();
