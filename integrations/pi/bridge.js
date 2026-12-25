import { createServer } from 'node:net';
import { mkdir, lstat, chmod } from 'node:fs/promises';
import { join } from 'node:path';
import { stripVTControlCharacters } from 'node:util';

export const LIMIT = 4 * 1024 * 1024;
export const socketRoot = () => `/tmp/rex-annotate-pi-${process.getuid()}`;

export function renderBranch(entries) {
  const parts = ['# Pi conversation'];
  let bytes = Buffer.byteLength(parts[0]);
  const add = (title, value) => {
    if (typeof value !== 'string' || !value.length) return;
    const part = `## ${title}\n\n${stripVTControlCharacters(value)}`;
    bytes += Buffer.byteLength(part) + 2;
    if (bytes > LIMIT) throw new Error('Pi conversation exceeds 4 MiB; no partial snapshot was returned');
    parts.push(part);
  };
  for (const entry of entries) {
    if (entry.type === 'custom_message') {
      if (entry.display === true) add('Extension message', contentText(entry.content));
      continue;
    }
    if (entry.type !== 'message') continue;
    const msg = entry.message;
    if (!msg || !['user', 'assistant', 'toolResult', 'custom'].includes(msg.role)) continue;
    if (msg.role === 'custom' && msg.display !== true) continue;
    const title = { user: 'User', assistant: 'Assistant', toolResult: 'Tool result', custom: 'Extension message' }[msg.role];
    if (typeof msg.content === 'string') add(title, msg.content);
    else for (const block of msg.content ?? []) {
      if (block.type === 'text') add(title, block.text);
      else if (block.type === 'toolCall') add('Tool call: ' + block.name, JSON.stringify(block.arguments, null, 2));
      // Hidden thinking, system prompts, image data, and extension state are not exported.
    }
  }
  return parts.join('\n\n');
}
export function renderReplies(entries) {
  const replies = [];
  for (const entry of entries) {
    if (!isReply(entry)) continue;
    replies.push({
      id: typeof entry.id === 'string' ? entry.id : `reply-${replies.length + 1}`,
      timestamp: typeof entry.timestamp === 'string' ? entry.timestamp : '',
      text: stripVTControlCharacters(contentText(entry.message.content)),
    });
  }
  return replies;
}
export const REPLIES_TOTAL_BYTES = 8 * 1024 * 1024; // Encoded; the Lua side accepts 12 MiB.
export const REPLIES_COUNT = 25; // Latest replies only; see docs/development.md, "History limits".
/** Keep the newest replies that fit, and count `last` against them. */
export function capReplies(replies, last, { totalBytes = REPLIES_TOTAL_BYTES, replyBytes = LIMIT, count = REPLIES_COUNT } = {}) {
  let start = replies.length; let used = 0;
  while (start > 0 && replies.length - start < count) {
    const reply = replies[start - 1];
    const newest = start === replies.length;
    if (Buffer.byteLength(reply.text) > replyBytes) {
      if (newest) throw new Error('Latest Pi reply exceeds 4 MiB');
      break;
    }
    used += Buffer.byteLength(JSON.stringify(reply));
    if (!newest && used > totalBytes) break;
    start -= 1;
  }
  return { replies: replies.slice(start),
    lastMessage: last && { ...last, afterReplies: Math.max(0, last.afterReplies - start) } };
}
export const MESSAGE_BYTES = 256 * 1024;
export const MESSAGES_TOTAL_BYTES = 4 * 1024 * 1024;
export const MESSAGES_COUNT = 25; // Latest messages only, like the replies.

function isReply(entry) {
  return entry.type === 'message' && entry.message?.role === 'assistant'
    && stripVTControlCharacters(contentText(entry.message.content)).trim() !== '';
}
// Pi stores these as user messages, but another agent or an extension wrote them.
const INJECTED = /^<(agent-message|pi_goal_continuation)\b[^>]*(?:\/>|>[\s\S]*<\/\1>)$/;
// Pi's own skill format (parseSkillBlock), and the prompts pi-goal-x builds from a command.
const SKILL = /^<skill name="([^"]+)" location="[^"]+">\n[\s\S]*?\n<\/skill>(?:\n\n([\s\S]+))?$/;
const GOAL = /^\[GOAL CONFIRMATION focus=(goal|sisyphus)\]\n[\s\S]*?\n<goal_topic>\n([\s\S]*)\n<\/goal_topic>/;
const GOAL_TWEAK = /^\[GOAL TWEAK DRAFT\]\n[\s\S]*?\nUser request:\n([\s\S]+)$/;
/** What the person typed, for a message that Pi expanded; undefined when nobody typed it. */
function beforeExpansion(text) {
  if (INJECTED.test(text)) return undefined;
  const command = (name, rest = '') => `/${name} ${rest}`.trim();
  let match = SKILL.exec(text);
  if (match) return command(`skill:${match[1]}`, match[2]);
  match = GOAL.exec(text);
  if (match) return command(match[1], match[2].startsWith('(no topic provided') ? '' : match[2]);
  match = GOAL_TWEAK.exec(text);
  if (match) return command('goal-tweak', match[1].startsWith('(ask what they want') ? '' : match[1]);
  return text;
}
function typedText(entry) {
  if (entry.type !== 'message' || entry.message?.role !== 'user') return undefined;
  // Keep lines and tabs; drop terminal escapes and other control characters the bookmark store rejects.
  const text = stripVTControlCharacters(contentText(entry.message.content).replace(/\r\n?/g, '\n'))
    .replace(/[\x00-\x08\x0b-\x1f\x7f]/g, '').trim();
  return beforeExpansion(text) || undefined;
}
/** A typed message's id and time; the nth message without an id is `message-n`. */
function messageIdentity(entry, n) {
  return { id: typeof entry.id === 'string' ? entry.id : `message-${n}`,
    timestamp: typeof entry.timestamp === 'string' ? entry.timestamp : '' };
}
/** Messages the person typed on the active branch, oldest first. */
export function renderMessages(entries) {
  const messages = [];
  for (const entry of entries) {
    const text = typedText(entry);
    if (text === undefined) continue;
    messages.push({ ...messageIdentity(entry, messages.length + 1), text });
  }
  return messages;
}
/** Where the newest typed message sits: how many visible replies come before it. */
export function lastMessage(entries) {
  let replies = 0; let count = 0; let last;
  for (const entry of entries) {
    if (isReply(entry)) { replies += 1; continue; }
    if (typedText(entry) === undefined) continue;
    count += 1;
    last = { ...messageIdentity(entry, count), afterReplies: replies };
  }
  return last;
}
/** Keep the newest messages that fit; mark the list when older ones were cut. */
export function capMessages(messages, { totalBytes = MESSAGES_TOTAL_BYTES, messageBytes = MESSAGE_BYTES, count = MESSAGES_COUNT } = {}) {
  const kept = []; let used = 0;
  for (let index = messages.length - 1; index >= 0; index -= 1) {
    const item = { ...messages[index] };
    const encoded = Buffer.from(item.text, 'utf8');
    if (encoded.length > messageBytes) {
      // Cut on a character boundary: back up past UTF-8 continuation bytes (10xxxxxx).
      let end = messageBytes;
      while (end > 0 && (encoded[end] & 0xc0) === 0x80) end -= 1;
      item.text = encoded.subarray(0, end).toString('utf8');
      item.truncated = true;
    }
    const size = Buffer.byteLength(item.text);
    if (used + size > totalBytes || kept.length >= count) return { messages: kept.reverse(), truncated: true };
    used += size;
    kept.push(item);
  }
  return { messages: kept.reverse(), truncated: false };
}
function contentText(content) {
  return typeof content === 'string' ? content : (content ?? []).filter(b => b.type === 'text').map(b => b.text).join('\n');
}

export async function startBridge(getContext, options) {
  const { pid, block, sendMessage, locateSession } = options;
  let { session } = options;
  const root = options.root ?? socketRoot();
  await mkdir(root, { mode: 0o700 }).catch(error => { if (error.code !== 'EEXIST') throw error; });
  const stat = await lstat(root);
  if (!stat.isDirectory() || stat.uid !== process.getuid()) throw new Error('Unsafe Pi annotation socket directory');
  await chmod(root, 0o700);
  const path = join(root, `${pid}.sock`);
  const connections = new Set();
  const server = createServer({ allowHalfOpen: true }, socket => {
    connections.add(socket);
    socket.setTimeout(2500, () => socket.destroy());
    socket.on('error', () => {});
    socket.on('close', () => connections.delete(socket));
    let data = ''; let handled = false;
    socket.setEncoding('utf8');
    socket.on('data', async chunk => {
      if (handled) return;
      data += chunk;
      if (Buffer.byteLength(data) > LIMIT * 2) { handled = true; socket.end(JSON.stringify({ ok: false, error: 'Request too large' })); return; }
      if (!data.includes('\n')) return;
      handled = true;
      try {
        const request = JSON.parse(data.trim());
        if (request.version !== 1 || request.pid !== pid || request.block !== block)
          throw new Error('Pi process/pane binding changed');
        if (request.session !== session) {
          // A pane keeps its ID when its tab moves to another session; only Rex can confirm the move.
          const current = await locateSession?.().catch(() => undefined);
          if (socket.destroyed) return; // The caller gave up; never act on its request late.
          if (current === undefined || request.session !== current)
            throw new Error('Pi pane is in another Rex session, and Rex did not confirm the move; try again');
          session = current;
        }
        const ctx = getContext();
        if (!ctx || ctx.mode !== 'tui') throw new Error('Pi editor is unavailable');
        const sessionId = ctx.sessionManager.getSessionId();
        if (request.op === 'snapshot') {
          socket.end(JSON.stringify({ ok: true, pid, sessionId, text: renderBranch(ctx.sessionManager.getBranch()) }));
        } else if (request.op === 'replies') {
          const entries = ctx.sessionManager.getBranch();
          socket.end(JSON.stringify({ ok: true, pid, sessionId, ...capReplies(renderReplies(entries), lastMessage(entries)) }));
        } else if (request.op === 'messages') {
          socket.end(JSON.stringify({ ok: true, pid, sessionId, ...capMessages(renderMessages(ctx.sessionManager.getBranch())) }));
        } else if (request.op === 'status') {
          socket.end(JSON.stringify({ ok: true, pid, sessionId }));
        } else if (request.op === 'insert' || request.op === 'send') {
          if (request.sessionId !== sessionId) throw new Error('Pi conversation changed; open a new annotation view');
          if (request.op === 'insert' && (!ctx.isIdle() || ctx.hasPendingMessages()))
            throw new Error('Pi is busy; wait for its editable prompt');
          const payload = request.text;
          if (typeof payload !== 'string' || !payload.trim() || Buffer.byteLength(payload) > LIMIT || /[\x00-\x08\x0b-\x1f\x7f]/.test(payload))
            throw new Error('Invalid annotation text');
          if (request.op === 'send') {
            if (typeof sendMessage !== 'function') throw new Error('Pi send action is unavailable');
            // Pi sends immediately when idle or queues a follow-up while streaming.
            // Always pass the mode so a transition to streaming cannot steer the active turn.
            sendMessage(payload, { deliverAs: 'followUp' });
            socket.end(JSON.stringify({ ok: true, pid, sessionId }));
          } else {
            const combined = ctx.ui.getEditorText() + payload;
            ctx.ui.setEditorText(combined); // Editor API, not keystrokes or sendUserMessage: never submits.
            const shown = ctx.ui.getEditorText();
            // Pi's editor stores a tab as four spaces.
            if (shown !== combined && shown !== combined.replaceAll('\t', '    ')) throw new Error('Editor changed inserted text; inspect draft before retrying');
            ctx.ui.notify?.('Annotations inserted into the draft (not submitted).', 'info');
            socket.end(JSON.stringify({ ok: true, pid, sessionId }));
          }
        } else throw new Error('Unsupported Pi annotation request');
      } catch (error) { socket.end(JSON.stringify({ ok: false, error: error.message })); }
    });
  });
  await new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(path, resolve);
  });
  try { await chmod(path, 0o600); }
  catch (error) { await new Promise(resolve => server.close(resolve)); throw error; }
  server.unref();
  return { path, close: async () => {
    for (const socket of connections) socket.destroy();
    await new Promise(resolve => server.close(resolve));
  } };
}
