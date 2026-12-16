// stream_sw.js: 拦截 /stream/{id} 的音频请求（含 Range），
// 通过 postMessage 让页面里的 Dart 代码经 P2P DataChannel 隧道取数据。
const STREAMS = new Map();
let SEQ = 0;

self.addEventListener('install', () => {
  self.skipWaiting();
});

self.addEventListener('activate', (event) => {
  event.waitUntil(self.clients.claim());
});

self.addEventListener('fetch', (event) => {
  const req = event.request;
  if (req.method !== 'GET' && req.method !== 'HEAD') return;
  let url;
  try {
    url = new URL(req.url);
  } catch (e) {
    return;
  }
  if (url.origin !== self.location.origin) return;
  if (!url.pathname.startsWith('/stream/')) return;
  event.respondWith(handleStreamRequest(event, url));
});

function cleanup(reqId) {
  const entry = STREAMS.get(reqId);
  if (!entry) return;
  if (entry.headTimer) {
    clearTimeout(entry.headTimer);
    entry.headTimer = null;
  }
  STREAMS.delete(reqId);
}

async function pickClient(event) {
  if (event.clientId) {
    try {
      const client = await self.clients.get(event.clientId);
      if (client) return client;
    } catch (e) {
      // ignore and fall back to any window client
    }
  }
  try {
    const all = await self.clients.matchAll({
      type: 'window',
      includeUncontrolled: true,
    });
    if (all.length) return all[0];
  } catch (e) {
    // ignore
  }
  return null;
}

async function handleStreamRequest(event, url) {
  const req = event.request;
  const id = decodeURIComponent(url.pathname.slice('/stream/'.length));
  if (!id) {
    return new Response('missing track id', { status: 400 });
  }
  const client = await pickClient(event);
  if (!client) {
    return new Response('no active page', { status: 503 });
  }
  const reqId =
    (client.id ? client.id.slice(0, 8) : 'client') + '-' + ++SEQ;

  const headers = {};
  const range = req.headers.get('range');
  if (range) headers['range'] = range;
  const ifNoneMatch = req.headers.get('if-none-match');
  if (ifNoneMatch) headers['if-none-match'] = ifNoneMatch;

  return new Promise((resolve) => {
    const entry = {
      reqId: reqId,
      client: client,
      method: req.method,
      resolve: resolve,
      resolved: false,
      buffer: [],
      controller: null,
      finished: false,
      waitingForData: false,
      headTimer: null,
    };
    STREAMS.set(reqId, entry);

    entry.headTimer = setTimeout(() => {
      if (!STREAMS.has(reqId)) return;
      cleanup(reqId);
      if (!entry.resolved) {
        entry.resolved = true;
        resolve(new Response('upstream timeout', { status: 504 }));
      }
    }, 30000);

    try {
      client.postMessage({
        musicStream: 'open',
        reqId: reqId,
        id: id,
        method: req.method,
        headers: headers,
      });
    } catch (e) {
      cleanup(reqId);
      if (!entry.resolved) {
        entry.resolved = true;
        resolve(new Response('bridge failed', { status: 502 }));
      }
    }
  });
}

self.addEventListener('message', (event) => {
  const msg = event.data;
  if (!msg || !msg.musicStream) return;
  const entry = STREAMS.get(msg.reqId);
  if (!entry) return;

  switch (msg.musicStream) {
    case 'head': {
      if (entry.resolved) return;
      if (entry.headTimer) {
        clearTimeout(entry.headTimer);
        entry.headTimer = null;
      }
      entry.resolved = true;
      const status =
        typeof msg.status === 'number' && msg.status >= 100 ? msg.status : 502;
      const headers =
        msg.headers && typeof msg.headers === 'object' ? msg.headers : {};

      if (entry.method === 'HEAD' || status === 204 || status === 304) {
        cleanup(entry.reqId);
        entry.resolve(new Response(null, { status: status, headers: headers }));
        return;
      }

      const stream = new ReadableStream(
        {
          start(controller) {
            entry.controller = controller;
            for (const chunk of entry.buffer) {
              try {
                controller.enqueue(chunk);
              } catch (e) {
                // ignore
              }
            }
            entry.buffer = [];
            if (entry.finished) {
              try {
                controller.close();
              } catch (e) {
                // ignore
              }
            }
          },
          pull() {
            if (entry.finished) return;
            if (!entry.waitingForData) {
              entry.waitingForData = true;
              try {
                entry.client.postMessage({
                  musicStream: 'pull',
                  reqId: entry.reqId,
                });
              } catch (e) {
                // ignore
              }
            }
          },
          cancel() {
            cleanup(entry.reqId);
            try {
              entry.client.postMessage({
                musicStream: 'cancel',
                reqId: entry.reqId,
              });
            } catch (e) {
              // ignore
            }
          },
        },
        { highWaterMark: 1 }
      );
      entry.resolve(new Response(stream, { status: status, headers: headers }));
      break;
    }
    case 'chunk': {
      if (!msg.data) return;
      entry.waitingForData = false;
      if (entry.controller) {
        try {
          entry.controller.enqueue(msg.data);
        } catch (e) {
          // stream already closed
        }
      } else {
        entry.buffer.push(msg.data);
      }
      break;
    }
    case 'end': {
      entry.finished = true;
      entry.waitingForData = false;
      if (!entry.resolved) {
        cleanup(entry.reqId);
        entry.resolved = true;
        entry.resolve(
          new Response('stream ended without headers', { status: 502 })
        );
        return;
      }
      if (entry.controller) {
        const controller = entry.controller;
        cleanup(entry.reqId);
        try {
          controller.close();
        } catch (e) {
          // ignore
        }
      }
      break;
    }
    case 'error': {
      const message = String(msg.message || 'stream error');
      if (!entry.resolved) {
        cleanup(entry.reqId);
        entry.resolved = true;
        entry.resolve(
          new Response('stream error: ' + message, { status: 502 })
        );
      } else if (entry.controller) {
        const controller = entry.controller;
        cleanup(entry.reqId);
        try {
          controller.error(new Error(message));
        } catch (e) {
          // ignore
        }
      } else {
        cleanup(entry.reqId);
      }
      break;
    }
    default:
      break;
  }
});
