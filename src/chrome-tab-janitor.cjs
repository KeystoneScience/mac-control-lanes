'use strict';
// Manages agent-owned tabs and debugger attachment lifecycle for agent-chrome-mcp.
// Preloaded into the Playwright/Patchright MCP server with `node --require`.
//
// Responsibilities:
// 1. Track every tab this session opened (initial connect/blank tab, tabs from
//    Target.createTarget / chrome.tabs.create, and popups opened from those).
//    User tabs dragged into the tab group are never recorded or closed.
// 2. Eliminate the leftover `about:blank` tab: if the initial blank connect tab
//    is never navigated and the agent creates a real tab, close the unused blank
//    tab immediately. If the agent navigates the initial tab directly, keep it.
// 3. Idle-detach `chrome.debugger` after AGENT_CHROME_IDLE_DETACH_TIMEOUT seconds
//    (default 45s; 0 disables) with no CDP commands, dismissing Chrome's yellow
//    "started debugging this browser" infobar without closing any tabs. When
//    serialized-mcp.py receives the next tool call, it sends SIGHUP to re-attach
//    those tabs cleanly via BrowserModel.onTabCreated before forwarding the call.
// 4. On SIGUSR2 (triggered by serialized-mcp.py for browser_close), close all
//    recorded agent-owned tabs, disconnect cleanly (releasing user tabs), and
//    write one JSON line ({closed, connected}) to fd AGENT_CHROME_JANITOR_FD.
//
// Every hook is defensive. If anything here fails, the MCP server still runs and
// serialized-mcp.py falls back to the stock browser_close.

const fs = require('fs');
const path = require('path');

const EXTENSION_ID = 'mmlmfjhmonkocbjadbfplnigmagldckm';
const CONNECT_PAGE = `chrome-extension://${EXTENSION_ID}/connect.html`;
const REQUEST_TIMEOUT_MS = 2000;
const REATTACH_TIMEOUT_MS = 5000;
const DEFAULT_IDLE_DETACH_SEC = 45;

function getIdleDetachMs() {
  const raw = process.env.AGENT_CHROME_IDLE_DETACH_TIMEOUT;
  if (raw === undefined || raw === '')
    return DEFAULT_IDLE_DETACH_SEC * 1000;
  const num = Number(raw);
  if (!Number.isFinite(num) || num <= 0)
    return 0;
  return Math.max(500, Math.round(num * 1000));
}

const sessions = new Set();
let nextRequestId = 0;
let notifyStatus = () => {};

function warn(message) {
  try {
    process.stderr.write(`[agent-control tab-janitor] ${message}\n`);
  } catch {}
}

function parse(data) {
  try {
    return JSON.parse(String(data));
  } catch {
    return undefined;
  }
}

class ExtensionSession {
  constructor(socket) {
    this.socket = socket;
    this.owned = new Set();
    this.initialBlankTabId = null;
    this.initialized = false;
    this.createRequests = new Set();
    this.attachRequests = new Map(); // reqId -> tabId
    this.requests = new Map();
    this.attachedTabs = new Set();
    this.idleDetached = new Map();   // tabId -> tab object (minimal { id })
    this.attachWaiters = new Map();  // tabId -> Set<resolve>
    this.idleDetachMs = getIdleDetachMs();
    this.idleTimer = null;
    this.closed = new Promise(resolve => socket.once('close', resolve));
    sessions.add(this);

    const rawSend = socket.send.bind(socket);
    this.rawSend = rawSend;
    socket.send = (data, ...rest) => this.onOutgoing(data, rest);
    socket.on('message', data => this.onIncoming(data));
    socket.on('close', () => this.onClosed());
  }

  isOpen() {
    return this.socket.readyState === 1;
  }

  resetIdleTimer() {
    if (this.idleTimer) {
      clearTimeout(this.idleTimer);
      this.idleTimer = null;
    }
    if (!this.idleDetachMs || !this.isOpen() || this.attachedTabs.size === 0)
      return;
    this.idleTimer = setTimeout(() => {
      this.idleTimer = null;
      void this.detachAllIdle();
    }, this.idleDetachMs);
    if (typeof this.idleTimer.unref === 'function')
      this.idleTimer.unref();
  }

  async detachAllIdle() {
    if (!this.isOpen() || this.attachedTabs.size === 0)
      return 0;
    const tabIds = [...this.attachedTabs];
    let detached = 0;
    for (const tabId of tabIds) {
      if (!this.attachedTabs.has(tabId))
        continue;
      this.attachedTabs.delete(tabId);
      this.idleDetached.set(tabId, { id: tabId });
      await this.request('chrome.debugger.detach', [{ tabId }]);
      // Inform BrowserModel so Playwright cleanly drops its stale CRPage/utilityScript
      // while leaving the Chrome tab open in the agent's tab group.
      try {
        this.socket.emit('message', Buffer.from(JSON.stringify({
          method: 'chrome.debugger.onDetach',
          params: [{ tabId }, 'idle'],
        })));
      } catch {}
      detached += 1;
    }
    if (detached > 0)
      notifyStatus({ idleDetached: true, detached });
    return detached;
  }

  _waitForAttach(tabId) {
    if (this.attachedTabs.has(tabId))
      return Promise.resolve(true);
    return new Promise(resolve => {
      let set = this.attachWaiters.get(tabId);
      if (!set) {
        set = new Set();
        this.attachWaiters.set(tabId, set);
      }
      const timer = setTimeout(() => {
        set.delete(done);
        resolve(false);
      }, REATTACH_TIMEOUT_MS);
      const done = ok => {
        clearTimeout(timer);
        set.delete(done);
        resolve(ok);
      };
      set.add(done);
    });
  }

  _notifyAttached(tabId) {
    const set = this.attachWaiters.get(tabId);
    if (!set)
      return;
    this.attachWaiters.delete(tabId);
    for (const resolve of set)
      resolve(true);
  }

  async reattachAllIdle() {
    if (!this.isOpen() || this.idleDetached.size === 0)
      return 0;
    const tabs = [...this.idleDetached.values()];
    this.idleDetached.clear();
    const waiters = tabs.map(tab => this._waitForAttach(tab.id));
    for (const tab of tabs) {
      try {
        this.socket.emit('message', Buffer.from(JSON.stringify({
          method: 'chrome.tabs.onCreated',
          params: [tab],
        })));
      } catch {}
    }
    const results = await Promise.all(waiters);
    // Give Playwright CRPage a brief tick to finish Target.attachedToTarget setup.
    await new Promise(resolve => setTimeout(resolve, 150));
    this.resetIdleTimer();
    return results.filter(Boolean).length;
  }

  onOutgoing(data, rest) {
    const message = parse(data);
    if (!message || !message.method)
      return this.rawSend(data, ...rest);

    const params = Array.isArray(message.params) ? message.params : [];
    if (message.method === 'chrome.tabs.create' && message.id !== undefined) {
      this.createRequests.add(message.id);
      this.resetIdleTimer();
      return this.rawSend(data, ...rest);
    }

    if (message.method === 'chrome.debugger.attach') {
      const [target] = params;
      if (target && target.tabId !== undefined) {
        if (message.id !== undefined)
          this.attachRequests.set(message.id, target.tabId);
        this.idleDetached.delete(target.tabId);
        this.attachedTabs.add(target.tabId);
        this.resetIdleTimer();
      }
      return this.rawSend(data, ...rest);
    }

    if (message.method === 'chrome.debugger.detach') {
      const [target] = params;
      if (target && target.tabId !== undefined) {
        this.attachedTabs.delete(target.tabId);
        this.idleDetached.delete(target.tabId);
      }
      return this.rawSend(data, ...rest);
    }

    if (message.method === 'chrome.debugger.sendCommand') {
      const [target, cdpMethod, cdpParams] = params;
      const tabId = target && target.tabId;
      if (
        tabId !== undefined &&
        tabId === this.initialBlankTabId &&
        cdpMethod === 'Page.navigate' &&
        cdpParams &&
        typeof cdpParams.url === 'string' &&
        cdpParams.url &&
        cdpParams.url !== 'about:blank'
      ) {
        this.initialBlankTabId = null;
      }
      this.resetIdleTimer();
      return this.rawSend(data, ...rest);
    }

    this.resetIdleTimer();
    return this.rawSend(data, ...rest);
  }

  _maybeCloseUnusedInitialBlank(newTabId) {
    if (
      this.initialBlankTabId !== null &&
      this.initialBlankTabId !== newTabId &&
      this.owned.has(this.initialBlankTabId)
    ) {
      const blankId = this.initialBlankTabId;
      this.initialBlankTabId = null;
      this.owned.delete(blankId);
      this.attachedTabs.delete(blankId);
      this.idleDetached.delete(blankId);
      void this.request('chrome.tabs.remove', [blankId]);
    }
  }

  onIncoming(data) {
    const message = parse(data);
    if (!message)
      return;
    if (message.id !== undefined) {
      const resolve = this.requests.get(message.id);
      if (resolve) {
        this.requests.delete(message.id);
        resolve(message);
      } else if (this.attachRequests.has(message.id)) {
        const tabId = this.attachRequests.get(message.id);
        this.attachRequests.delete(message.id);
        if (!message.error) {
          this.attachedTabs.add(tabId);
          this._notifyAttached(tabId);
          this.resetIdleTimer();
        }
      } else if (this.createRequests.delete(message.id) && message.result && message.result.id !== undefined) {
        const newTabId = message.result.id;
        this.owned.add(newTabId);
        this._maybeCloseUnusedInitialBlank(newTabId);
      }
      return;
    }
    const params = message.params || [];
    switch (message.method) {
      case 'chrome.tabs.onCreated': {
        const tab = params[0];
        if (!tab || tab.id === undefined)
          break;
        const url = String(tab.url || tab.pendingUrl || '');
        if (!this.initialized && (url.startsWith(CONNECT_PAGE) || url === 'about:blank' || url === '')) {
          this.owned.add(tab.id);
          if (this.initialBlankTabId === null)
            this.initialBlankTabId = tab.id;
        } else if (this.initialized && tab.openerTabId !== undefined && this.owned.has(tab.openerTabId)) {
          this.owned.add(tab.id);
          this._maybeCloseUnusedInitialBlank(tab.id);
        }
        break;
      }
      case 'chrome.tabs.onRemoved': {
        const removedId = params[0];
        this.owned.delete(removedId);
        this.attachedTabs.delete(removedId);
        this.idleDetached.delete(removedId);
        if (this.initialBlankTabId === removedId)
          this.initialBlankTabId = null;
        break;
      }
      case 'chrome.debugger.onDetach': {
        const source = params[0];
        const reason = params[1];
        if (source && source.tabId !== undefined && reason !== 'idle') {
          this.attachedTabs.delete(source.tabId);
          this.idleDetached.delete(source.tabId);
        }
        break;
      }
      case 'extension.initialized':
        this.initialized = true;
        break;
    }
  }

  onClosed() {
    if (this.idleTimer) {
      clearTimeout(this.idleTimer);
      this.idleTimer = null;
    }
    sessions.delete(this);
    this.attachedTabs.clear();
    this.idleDetached.clear();
    for (const set of this.attachWaiters.values()) {
      for (const resolve of set)
        resolve(false);
    }
    this.attachWaiters.clear();
    for (const resolve of this.requests.values())
      resolve(undefined);
    this.requests.clear();
  }

  request(method, params) {
    if (!this.isOpen())
      return Promise.resolve(undefined);
    const id = `agent-control-${++nextRequestId}`;
    return new Promise(resolve => {
      const timer = setTimeout(() => {
        this.requests.delete(id);
        resolve(undefined);
      }, REQUEST_TIMEOUT_MS);
      this.requests.set(id, message => {
        clearTimeout(timer);
        resolve(message);
      });
      try {
        this.rawSend(JSON.stringify({ id, method, params }));
      } catch {
        clearTimeout(timer);
        this.requests.delete(id);
        resolve(undefined);
      }
    });
  }

  // Close this session's tabs, then disconnect. Disconnecting releases any
  // tab the user shared by dragging it into the group, without closing it.
  async closeTabs() {
    if (this.idleTimer) {
      clearTimeout(this.idleTimer);
      this.idleTimer = null;
    }
    this.attachedTabs.clear();
    this.idleDetached.clear();
    const tabIds = [...this.owned];
    const replies = await Promise.all(tabIds.map(tabId => this.request('chrome.tabs.remove', [tabId])));
    const closed = replies.filter(r => r && !r.error).length;
    if (this.isOpen())
      this.socket.close(1000, 'browser_close');
    await Promise.race([this.closed, new Promise(resolve => setTimeout(resolve, REQUEST_TIMEOUT_MS))]);
    // Let the relay finish resetting so the next tool call reconnects cleanly.
    await new Promise(resolve => setTimeout(resolve, 150));
    return closed;
  }
}

async function closeAgentTabs() {
  const live = [...sessions];
  let closed = 0;
  for (const session of live)
    closed += await session.closeTabs();
  return { closed, connected: live.length > 0 };
}

async function reattachAgentTabs() {
  const live = [...sessions];
  let reattached = 0;
  for (const session of live)
    reattached += await session.reattachAllIdle();
  return { reattached, connected: live.length > 0 };
}

function installSocketHook() {
  const coreLib = process.env.AGENT_CHROME_CORE_LIB;
  if (!coreLib)
    throw new Error('AGENT_CHROME_CORE_LIB is not set');
  const utilsBundle = require(path.join(coreLib, 'utilsBundle.js'));
  const WebSocketServer = utilsBundle.wsServer;
  if (typeof WebSocketServer !== 'function' || typeof WebSocketServer.prototype.emit !== 'function')
    throw new Error('utilsBundle.wsServer is not the ws WebSocketServer');
  const originalEmit = WebSocketServer.prototype.emit;
  WebSocketServer.prototype.emit = function(event, socket, request, ...rest) {
    if (event === 'connection') {
      try {
        if (String((request && request.url) || '').startsWith('/extension/'))
          new ExtensionSession(socket);
      } catch (error) {
        warn(`could not watch extension connection: ${error && error.message}`);
      }
    }
    return originalEmit.call(this, event, socket, request, ...rest);
  };
}

if (require.main !== module && process.env.AGENT_CHROME_JANITOR_TEST !== '1') {
  try {
    const statusFd = Number(process.env.AGENT_CHROME_JANITOR_FD);
    if (!Number.isInteger(statusFd) || statusFd <= 2)
      throw new Error('AGENT_CHROME_JANITOR_FD is not set');
    notifyStatus = obj => {
      try {
        fs.writeSync(statusFd, JSON.stringify(obj) + '\n');
      } catch {}
    };
    installSocketHook();
    process.on('SIGUSR2', () => {
      closeAgentTabs().then(
        result => result,
        error => ({ closed: 0, connected: false, error: String(error && error.message) })
      ).then(notifyStatus);
    });
    process.on('SIGHUP', () => {
      reattachAgentTabs().then(
        result => result,
        error => ({ reattached: 0, connected: false, error: String(error && error.message) })
      ).then(notifyStatus);
    });
    // serialized-mcp.py sends signals only after this line.
    notifyStatus({ ready: true });
  } catch (error) {
    warn(`browser_close will use the stock behaviour: ${error && error.message}`);
  }
}

module.exports = { ExtensionSession, getIdleDetachMs };
