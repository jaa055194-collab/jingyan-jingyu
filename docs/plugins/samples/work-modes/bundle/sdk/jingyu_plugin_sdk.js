/* Jingyu plugin SDK v1. Offline, dependency-free JSON-RPC client. */
(function (root, factory) {
  const api = factory();
  if (typeof module === 'object' && module.exports) module.exports = api;
  if (root) root.JingyuPluginSdk = api;
})(typeof window !== 'undefined' ? window : globalThis, function () {
  'use strict';

  class PluginBridgeError extends Error {
    constructor(code, message, data) {
      super(message || 'Plugin bridge request failed');
      this.name = 'PluginBridgeError';
      this.code = code;
      this.data = data;
    }
  }

  function assertMethod(method) {
    if (typeof method !== 'string' || !/^[a-z][a-zA-Z0-9]*(\.[a-zA-Z0-9_]+)+$/.test(method)) {
      throw new TypeError('Invalid plugin bridge method');
    }
  }

  function assertParams(params) {
    if (params === undefined) return {};
    if (params === null || typeof params !== 'object' || Array.isArray(params)) {
      throw new TypeError('Plugin bridge params must be an object');
    }
    return params;
  }

  function createPluginSdk(bridge, options) {
    bridge = bridge || (typeof window !== 'undefined' ? window.JingyuPluginBridge : null);
    if (!bridge || typeof bridge.postMessage !== 'function' ||
        typeof bridge.addEventListener !== 'function') {
      throw new Error('JingyuPluginBridge is unavailable');
    }
    const timeoutMs = options && options.requestTimeoutMs || 10000;
    let nextId = 1;
    let closed = false;
    const pending = new Map();
    const listeners = new Map();

    function removePending(id) {
      const item = pending.get(id);
      if (!item) return null;
      pending.delete(id);
      clearTimeout(item.timer);
      return item;
    }

    function onMessage(event) {
      if (closed) return;
      let message;
      try {
        message = JSON.parse(event.data);
      } catch (_) {
        return;
      }
      if (!message || message.jsonrpc !== '2.0') return;
      if (Object.prototype.hasOwnProperty.call(message, 'id') &&
          (message.result !== undefined || message.error !== undefined)) {
        const item = removePending(message.id);
        if (!item) return;
        if (message.error) {
          item.reject(new PluginBridgeError(
            message.error.code, message.error.message, message.error.data));
        } else {
          item.resolve(message.result === undefined ? null : message.result);
        }
        return;
      }
      if (typeof message.method === 'string' && !Object.prototype.hasOwnProperty.call(message, 'id')) {
        const handlers = listeners.get(message.method);
        if (!handlers) return;
        for (const handler of [...handlers]) {
          try {
            handler(message.params || {});
          } catch (error) {
            if (typeof console !== 'undefined' && console.error) console.error(error);
          }
        }
      }
    }

    bridge.addEventListener('message', onMessage);

    function request(method, params, requestOptions) {
      assertMethod(method);
      const body = assertParams(params);
      if (closed) return Promise.reject(new Error('Plugin SDK is closed'));
      const id = 'jingyu-' + nextId++;
      const waitMs = requestOptions && requestOptions.timeoutMs !== undefined
        ? requestOptions.timeoutMs
        : timeoutMs;
      return new Promise((resolve, reject) => {
        const timer = waitMs > 0 ? setTimeout(() => {
          if (removePending(id)) reject(new Error('Plugin bridge request timeout'));
        }, waitMs) : null;
        pending.set(id, { resolve, reject, timer });
        try {
          bridge.postMessage(JSON.stringify({
            jsonrpc: '2.0', id, method, params: body,
          }));
        } catch (error) {
          removePending(id);
          reject(error);
        }
      });
    }

    function notify(method, params) {
      assertMethod(method);
      if (closed) throw new Error('Plugin SDK is closed');
      bridge.postMessage(JSON.stringify({
        jsonrpc: '2.0', method, params: assertParams(params),
      }));
    }

    function subscribe(method, handler) {
      assertMethod(method);
      if (typeof handler !== 'function') throw new TypeError('handler must be a function');
      if (closed) throw new Error('Plugin SDK is closed');
      let handlers = listeners.get(method);
      if (!handlers) {
        handlers = new Set();
        listeners.set(method, handlers);
      }
      handlers.add(handler);
      return function unsubscribe() {
        const current = listeners.get(method);
        if (!current) return;
        current.delete(handler);
        if (current.size === 0) listeners.delete(method);
      };
    }

    function dispose() {
      if (closed) return;
      closed = true;
      for (const id of [...pending.keys()]) {
        const item = removePending(id);
        if (item) item.reject(new Error('Plugin SDK is closed'));
      }
      listeners.clear();
      if (typeof bridge.removeEventListener === 'function') {
        bridge.removeEventListener('message', onMessage);
      } else if (bridge.listeners && typeof bridge.listeners.delete === 'function') {
        bridge.listeners.delete(onMessage);
      }
    }

    const sdk = {
      request,
      notify,
      subscribe,
      dispose,
      host: {
        getInfo: () => request('host.getInfo'),
        log: (message) => notify('host.log', { message: String(message) }),
      },
      ui: {
        setTitle: (title) => request('ui.setTitle', { title }),
        close: () => request('ui.close'),
        toast: (message) => request('ui.toast', { message }),
        registerSlot: async (value) => {
          const result = await request('ui.registerSlot', value);
          return Object.assign({}, result, {
            unregister: () => request('ui.unregisterSlot', { handle: result.handle }),
          });
        },
        unregisterSlot: (handle) => request('ui.unregisterSlot', { handle }),
      },
      document: {
        // The picker is owned by the user and can outlive ordinary API calls.
        // sdk.dispose() still rejects either pending request on page teardown.
        save: (value) => request('document.save', value, { timeoutMs: 0 }),
        present: (value) => request('document.present', value, { timeoutMs: 0 }),
      },
      storage: {
        get: (key) => request('storage.get', { key }),
        set: (key, value) => request('storage.set', { key, value: String(value) }),
        remove: (key) => request('storage.remove', { key }),
        keys: () => request('storage.keys'),
      },
      settings: {
        read: () => request('settings.read'),
        write: (config) => request('settings.write', { config }),
      },
      events: {
        on: async (name, handler) => {
          await request('events.on', { name });
          return subscribe(name, handler);
        },
        off: (name) => request('events.off', { name }),
      },
    };
    return sdk;
  }

  return { createPluginSdk, PluginBridgeError };
});
