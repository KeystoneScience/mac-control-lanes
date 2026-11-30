'use strict';
// Lets browser_close close every tab an agent session opened. agent-chrome-mcp
// preloads it into the Playwright/Patchright MCP server with `node --require`.
//
// Nothing here closes anything automatically. On its own, the Playwright
// Extension leaves every tab open when a client disconnects (it only ungroups
// them). This hook watches the relay's WebSocket to the extension and records
// the tabs this session opened: its token-approved connect page, tabs from
// Target.createTarget, and popups opened from those. A tab the user dragged into
// the Playwright group is never recorded.
//
// serialized-mcp.py --chrome turns the agent's browser_close into SIGUSR2. On
// that signal the recorded tabs are closed, the session disconnects, and one JSON
// line ({closed, connected}) is written to fd AGENT_CHROME_JANITOR_FD.
//
// Every hook is defensive. If anything here fails, the MCP server still runs and
// serialized-mcp.py falls back to the stock browser_close.

const fs = require('fs');
const path = require('path');

const EXTENSION_ID = 'mmlmfjhmonkocbjadbfplnigmagldckm';
const CONNECT_PAGE = `chrome-extension://${EXTENSION_ID}/connect.html`;
const REQUEST_TIMEOUT_MS = 2000;

const sessions = new Set();
let nextRequestId = 0;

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
    this.initialized = false;
    this.createRequests = new Set();
    this.requests = new Map();
    this.closed = new Promise(resolve => socket.once('close', resolve));
    sessions.add(this);

    const rawSend = socket.send.bind(socket);
    this.rawSend = rawSend;
    socket.send = (data, ...rest) => {
      const message = parse(data);
      if (message && message.method === 'chrome.tabs.create' && message.id !== undefined)
        this.createRequests.add(message.id);
      return rawSend(data, ...rest);
    };
    socket.on('message', data => this.onIncoming(data));
    socket.on('close', () => this.onClosed());
  }

  isOpen() {
    return this.socket.readyState === 1;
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
      } else if (this.createRequests.delete(message.id) && message.result && message.result.id !== undefined) {
        this.owned.add(message.result.id);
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
        if (!this.initialized && (url.startsWith(CONNECT_PAGE) || url === 'about:blank' || url === ''))
          this.owned.add(tab.id);
        else if (this.initialized && tab.openerTabId !== undefined && this.owned.has(tab.openerTabId))
          this.owned.add(tab.id);
        break;
      }
      case 'chrome.tabs.onRemoved':
        this.owned.delete(params[0]);
        break;
      case 'extension.initialized':
        this.initialized = true;
        break;
    }
  }

  onClosed() {
    sessions.delete(this);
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

try {
  const statusFd = Number(process.env.AGENT_CHROME_JANITOR_FD);
  if (!Number.isInteger(statusFd) || statusFd <= 2)
    throw new Error('AGENT_CHROME_JANITOR_FD is not set');
  installSocketHook();
  process.on('SIGUSR2', () => {
    closeAgentTabs().then(
      result => result,
      error => ({ closed: 0, connected: false, error: String(error && error.message) })
    ).then(result => {
      try {
        fs.writeSync(statusFd, JSON.stringify(result) + '\n');
      } catch {}
    });
  });
  // serialized-mcp.py sends SIGUSR2 only after this line, because SIGUSR2
  // terminates a node process that has no listener.
  fs.writeSync(statusFd, JSON.stringify({ ready: true }) + '\n');
} catch (error) {
  warn(`browser_close will use the stock behaviour: ${error && error.message}`);
}
