// stream_bridge.js: 页面与 Service Worker（stream_sw.js）之间的消息桥。
// Dart（WebStreamProxy）通过全局函数与 JS 交换请求、响应头与音频分块。
(function () {
  if (!('serviceWorker' in navigator)) return;

  window.__musicPostToSW = function (msg) {
    var controller = navigator.serviceWorker.controller;
    if (!controller) return;
    try {
      controller.postMessage(msg);
    } catch (e) {
      // 忽略桥接异常，页面侧会收到超时
    }
  };

  window.__musicStreamHead = function (reqId, status, headersJson) {
    var headers = {};
    try {
      headers = JSON.parse(headersJson || '{}');
    } catch (e) {
      headers = {};
    }
    window.__musicPostToSW({
      musicStream: 'head',
      reqId: reqId,
      status: status,
      headers: headers,
    });
  };

  window.__musicStreamChunk = function (reqId, data) {
    window.__musicPostToSW({ musicStream: 'chunk', reqId: reqId, data: data });
  };

  window.__musicStreamEnd = function (reqId) {
    window.__musicPostToSW({ musicStream: 'end', reqId: reqId });
  };

  window.__musicStreamError = function (reqId, message) {
    window.__musicPostToSW({
      musicStream: 'error',
      reqId: reqId,
      message: String(message || 'stream error'),
    });
  };

  navigator.serviceWorker.addEventListener('message', function (event) {
    var msg = event.data;
    if (!msg || !msg.musicStream) return;
    if (msg.musicStream === 'open') {
      if (typeof window.__musicDartOpen === 'function') {
        window.__musicDartOpen(
          msg.reqId,
          msg.id,
          msg.method,
          JSON.stringify(msg.headers || {})
        );
      }
    } else if (msg.musicStream === 'pull') {
      if (typeof window.__musicDartPull === 'function') {
        window.__musicDartPull(msg.reqId);
      }
    } else if (msg.musicStream === 'cancel') {
      if (typeof window.__musicDartCancel === 'function') {
        window.__musicDartCancel(msg.reqId);
      }
    }
  });
})();
