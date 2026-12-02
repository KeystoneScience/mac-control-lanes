#!/usr/bin/env node
'use strict';

const os = require('node:os');
const path = require('node:path');
const { getBrokerStatePath, readTrustedState } = require('./cdp-broker-client.cjs');
const lib = process.env.AGENT_CHROME_CORE_LIB || path.join(os.homedir(), '.local/share/mac-control-lanes/deps/node_modules/patchright-core/lib');
const { ws: WebSocket } = require(path.join(lib, 'utilsBundle.js'));
const LIMIT = 65536;
let input = Buffer.alloc(0);
let socket, retry, ended = false;
const pending = [];

function stop(code) {
  ended = true;
  clearTimeout(retry);
  socket?.terminate();
  process.stdin.destroy();
  process.exitCode = code;
}

function reconnect() {
  if (!ended && !retry) retry = setTimeout(() => { retry = null; connect(); }, 2000);
}

function connect() {
  if (ended || socket) return;
  const state = readTrustedState(getBrokerStatePath());
  if (!state) { reconnect(); return; }
  const ws = socket = new WebSocket(`ws://127.0.0.1:${state.port}/tab-groups`, {
    headers: { Authorization: `Bearer ${state.token}` }, maxPayload: LIMIT, handshakeTimeout: 2000,
  });
  ws.on('error', () => {});
  ws.on('close', () => { socket = null; reconnect(); });
  ws.on('open', () => {
    for (const payload of pending.splice(0)) ws.send(payload);
  });
  ws.on('message', raw => {
    let payload;
    try { payload = JSON.parse(raw); } catch { ws.terminate(); return; }
    if (!payload || typeof payload !== 'object' || Array.isArray(payload)) return;
    const body = Buffer.from(JSON.stringify(payload));
    const frame = Buffer.allocUnsafe(body.length + 4);
    frame.writeUInt32LE(body.length);
    body.copy(frame, 4);
    if (!process.stdout.write(frame)) {
      ws.pause();
      process.stdout.once('drain', () => ws.resume());
    }
  });
}

process.stdin.on('data', chunk => {
  input = Buffer.concat([input, chunk]);
  while (input.length >= 4) {
    const length = input.readUInt32LE();
    if (!length || length > LIMIT) { stop(1); return; }
    if (input.length < 4 + length) return;
    let message;
    try { message = JSON.parse(input.subarray(4, 4 + length)); } catch { stop(1); return; }
    input = input.subarray(4 + length);
    if (!message || typeof message !== 'object' || Array.isArray(message)) { stop(1); return; }
    const payload = JSON.stringify(message);
    if (socket?.readyState === WebSocket.OPEN) {
      if (socket.bufferedAmount > 1024 * 1024) { stop(1); return; }
      socket.send(payload);
    } else {
      if (pending.length >= 64) { stop(1); return; }
      pending.push(payload);
      if (message.type === 'nonceSeen') connect();
    }
  }
});
process.stdin.on('end', () => stop(0));
process.stdin.on('error', () => stop(1));
process.stdout.on('error', () => stop(1));
connect();
