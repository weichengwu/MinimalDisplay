const channel = new BroadcastChannel('minimal-display-v1');
const requests = new Map();
let snapshotInFlight;

async function run(method, params = {}, options = {}) {
  try {
    const reply = await cindy.node.request({
      method, params, timeoutMs: method === 'snapshot' ? 12_000 : 70_000, ...options
    });
    if (reply.ok) return reply.result;
    return { ok: false, code: reply.errorCode === 'TIMEOUT' ? 'timeout' : 'worker_error' };
  } catch {
    return { ok: false, code: 'worker_error' };
  }
}

channel.onmessage = ({ data }) => {
  if (data?.type !== 'request' || !['snapshot', 'switch', 'restore'].includes(data.method)) return;
  if (typeof data.requestId !== 'string' || !/^[a-z0-9-]{1,64}$/i.test(data.requestId)) return;

  const key = JSON.stringify([data.mobilePageId ?? null, data.requestId]);
  const { requestId } = data;
  channel.postMessage({ type: 'ack', requestId });
  let entry = requests.get(key);
  if (!entry) {
    if (requests.size >= 128) {
      channel.postMessage({ type: 'result', requestId, result: { ok: false, code: 'busy' } });
      return;
    }
    const task = data.method === 'snapshot'
      ? (snapshotInFlight ??= run('snapshot').finally(() => { snapshotInFlight = undefined; }))
      : run(data.method, { profileId: data.profileId });
    entry = { task };
    requests.set(key, entry);
    task.then((result) => {
      entry.result = result;
      channel.postMessage({ type: 'result', requestId, result });
      setTimeout(() => requests.delete(key), 90_000);
    });
  } else if (entry.result) {
    channel.postMessage({ type: 'result', requestId, result: entry.result });
  }
};

cindy.onHostMessage(async (msg) => {
  if (msg.type === 'host-context-changed') channel.postMessage({ type: 'locale-changed' });
  if (msg.type !== 'tool-call' || msg.tool !== 'get_display_status') return;
  const result = await run('snapshot', {}, { callId: msg.callId, cancelWithCall: true });
  await cindy.send({
    type: 'tool-result',
    callId: msg.callId,
    ...(result.ok ? { ok: true, result } : {
      ok: false,
      errorCode: result.code,
      message: result.detail ?? result.code
    })
  });
});
