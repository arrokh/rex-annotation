import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, rm, lstat, mkdir, symlink, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createConnection } from 'node:net';
import { renderBranch, renderReplies, capReplies, renderMessages, lastMessage, capMessages, startBridge, socketRoot } from '../bridge.js';
import rexAnnotate from '../extensions/index.js';

const branch = [
  { type: 'message', message: { role: 'system', content: 'HIDDEN SYSTEM' } },
  { type: 'message', message: { role: 'user', content: 'first message above the viewport' } },
  { type: 'message', message: { role: 'assistant', content: [
    { type: 'thinking', thinking: 'HIDDEN THINKING' },
    { type: 'text', text: '| a | b |\n|---|---|\n| 1 | 2 |' },
    { type: 'toolCall', name: 'bash', arguments: { command: 'printf hi' } },
  ] } },
  { type: 'message', message: { role: 'toolResult', toolName: 'bash', content: [{ type: 'text', text: 'original output\nno renderer frame' }] } },
  { type: 'custom_message', display: false, content: 'HIDDEN EXTENSION' },
  { type: 'message', message: { role: 'custom', content: 'HIDDEN UNMARKED EXTENSION' } },
];

test('full active branch is plain text without renderer decorations and preserves legitimate pipes', () => {
  const text = renderBranch(branch);
  assert.match(text, /first message above the viewport/);
  assert.match(text, /\| a \| b \|/);
  assert.match(text, /original output\nno renderer frame/);
  assert.doesNotMatch(text, /│|HIDDEN/);
});

test('reply list contains only visible assistant text in active-branch order', () => {
  const replies = renderReplies([
    { type: 'message', id: 'user', timestamp: '2026-11-10T00:00:00Z', message: { role: 'user', content: 'prompt' } },
    { type: 'message', id: 'tooling', timestamp: '2026-11-10T00:00:01Z', message: { role: 'assistant', content: [
      { type: 'thinking', thinking: 'SECRET' }, { type: 'text', text: 'Visible preamble' },
      { type: 'toolCall', name: 'bash', arguments: { command: 'hidden' } },
    ] } },
    { type: 'message', id: 'tool', message: { role: 'toolResult', content: 'tool output' } },
    { type: 'message', id: 'answer', timestamp: '2026-11-10T00:00:02Z', message: { role: 'assistant', content: [
      { type: 'thinking', thinking: 'SECRET' }, { type: 'text', text: 'Final answer\nwith exact formatting' },
    ] } },
    { type: 'custom_message', display: true, content: 'extension message' },
  ]);
  assert.deepEqual(replies, [
    { id: 'tooling', timestamp: '2026-11-10T00:00:01Z', text: 'Visible preamble' },
    { id: 'answer', timestamp: '2026-11-10T00:00:02Z', text: 'Final answer\nwith exact formatting' },
  ]);
  assert.doesNotMatch(JSON.stringify(replies), /SECRET|hidden|tool output|extension message/);
});

const conversation = [
  { type: 'message', id: 'u1', timestamp: '2026-11-10T00:00:00Z', message: { role: 'user', content: 'First ask' } },
  { type: 'message', id: 'a1', timestamp: '2026-11-10T00:00:01Z', message: { role: 'assistant', content: [{ type: 'text', text: 'Answer one' }] } },
  { type: 'message', id: 'u2', timestamp: '2026-11-10T00:00:02Z', message: { role: 'user', content: [
    { type: 'text', text: 'Second\r\n\task \x1b[31mred\x1b[0m\x07' }, { type: 'image', data: 'HIDDEN' },
  ] } },
  { type: 'message', id: 'tool', message: { role: 'toolResult', content: 'tool output' } },
  { type: 'message', id: 'a2', timestamp: '2026-11-10T00:00:03Z', message: { role: 'assistant', content: [{ type: 'text', text: 'Answer two' }] } },
  { type: 'custom_message', display: true, content: 'extension message' },
  { type: 'message', id: 'blank', message: { role: 'user', content: '   ' } },
];

test('typed messages keep their lines and the last one is placed among the replies', () => {
  assert.deepEqual(renderMessages(conversation), [
    { id: 'u1', timestamp: '2026-11-10T00:00:00Z', text: 'First ask' },
    { id: 'u2', timestamp: '2026-11-10T00:00:02Z', text: 'Second\n\task red' },
  ]);
  assert.deepEqual(lastMessage(conversation), { id: 'u2', timestamp: '2026-11-10T00:00:02Z', afterReplies: 1 });
  assert.equal(lastMessage(conversation.filter(entry => entry.message?.role !== 'user')), undefined);
});

test('message list keeps the newest within its caps', () => {
  const messages = Array.from({ length: 5 }, (_, index) => ({ id: `m${index}`, timestamp: '', text: 'x'.repeat(10) }));
  assert.deepEqual(capMessages(messages, { totalBytes: 35 }).messages.map(item => item.id), ['m2', 'm3', 'm4']);
  assert.equal(capMessages(messages, { totalBytes: 35 }).truncated, true);
  const many = capMessages(Array.from({ length: 26 }, (_, index) => ({ id: index, timestamp: '', text: 'x' })));
  assert.deepEqual([many.messages.length, many.messages[0].id, many.truncated], [25, 1, true]);
  const big = capMessages([{ id: 'big', timestamp: '', text: 'é'.repeat(10) }], { messageBytes: 7 });
  assert.deepEqual(big, { messages: [{ id: 'big', timestamp: '', text: 'ééé', truncated: true }], truncated: false });
});

function request(socketPath, payload) {
  return new Promise((resolve, reject) => {
    const socket = createConnection(socketPath);
    let data = '';
    socket.setEncoding('utf8'); socket.setTimeout(2000, () => socket.destroy(new Error('timeout')));
    socket.on('connect', () => socket.end(JSON.stringify(payload) + '\n'));
    socket.on('data', chunk => { data += chunk; });
    socket.on('error', reject);
    socket.on('end', () => { try { resolve(JSON.parse(data)); } catch (e) { reject(e); } });
  });
}

test('Pi starts its bridge with REX_BLOCK alone and rejects a mismatched lookup', async () => {
  const root = await mkdtemp(join(tmpdir(), 'rex-pi-discovery-test-'));
  const keys = ['PATH', 'REX_BLOCK', 'REX_SESSION'];
  const before = keys.map(key => process.env[key]);
  const handlers = new Map();
  const ctx = { mode: 'tui', ui: { notify() {} }, sessionManager: { getSessionId: () => 'pi-conversation' } };
  rexAnnotate({ on: (name, handler) => handlers.set(name, handler) });
  const setup = async (block_id, session_id = 'session:exact') => writeFile(join(root, 'rex'),
    `#!/bin/sh\nprintf '%s\\n' '${JSON.stringify({ session_id, block_id })}'\n`, { mode: 0o700 });
  const path = join(socketRoot(), `${process.pid}.sock`);
  try {
    process.env.PATH = `${root}:${process.env.PATH}`;
    process.env.REX_BLOCK = 'block:exact';
    delete process.env.REX_SESSION;
    await setup('block:other');
    await handlers.get('session_start')(null, ctx);
    await assert.rejects(lstat(path), { code: 'ENOENT' });
    await setup('block:exact');
    await handlers.get('session_start')(null, ctx);
    const result = await request(path, { version: 1, pid: process.pid, block: 'block:exact',
      session: 'session:exact', op: 'status' });
    assert.equal(result.sessionId, 'pi-conversation');
    // The tab moves: same pane, new session. Rex must confirm it before the bridge answers.
    const ask = session => request(path, { version: 1, pid: process.pid, block: 'block:exact', session, op: 'status' });
    assert.match((await ask('session:moved')).error, /did not confirm the move/);
    process.env.REX_SESSION = 'session:exact';
    await setup('block:exact', 'session:moved');
    assert.equal((await ask('session:moved')).ok, true);
    assert.equal((await ask('session:unrelated')).ok, false);
    await setup('block:other', 'session:elsewhere');
    assert.equal((await ask('session:elsewhere')).ok, false);
    assert.equal((await ask('session:moved')).ok, true);
  } finally {
    await handlers.get('session_shutdown')();
    keys.forEach((key, index) => {
      if (before[index] === undefined) delete process.env[key];
      else process.env[key] = before[index];
    });
    await rm(root, { recursive: true, force: true });
  }
});

test('socket binds exact pane and current session; insert preserves newlines without submitting', async () => {
  const root = await mkdtemp(join(tmpdir(), 'rex-pi-bridge-test-'));
  let editor = 'existing draft\n'; let session = 'conversation-one'; let idle = true;
  let keepsText = true; // Like Pi's own editor, but for its tabs, which become four spaces.
  let branchEntries = branch;
  const sent = [];
  const ctx = { mode: 'tui', hasUI: true, isIdle: () => idle, hasPendingMessages: () => false,
    sessionManager: { getSessionId: () => session, getBranch: () => branchEntries },
    ui: { getEditorText: () => editor, setEditorText: text => { editor = keepsText ? text.replaceAll('\t', '    ') : 'something else'; } } };
  const bridge = await startBridge(() => ctx, { root, pid: process.pid, session: 'session:test', block: 'block:test',
    sendMessage: (text, options) => sent.push({ text, options }) });
  const binding = { version: 1, pid: process.pid, session: 'session:test', block: 'block:test' };
  assert.equal((await lstat(root)).mode & 0o777, 0o700);
  assert.equal((await lstat(bridge.path)).mode & 0o777, 0o600);
  try {
    const snapshot = await request(bridge.path, { ...binding, op: 'snapshot' });
    assert.equal(snapshot.ok, true); assert.equal(snapshot.sessionId, session);
    assert.match(snapshot.text, /first message above the viewport/);
    const replies = await request(bridge.path, { ...binding, op: 'replies' });
    assert.equal(replies.ok, true); assert.equal(replies.sessionId, session);
    assert.deepEqual(replies.replies, [{ id: 'reply-1', timestamp: '', text: '| a | b |\n|---|---|\n| 1 | 2 |' }]);
    assert.deepEqual(replies.lastMessage, { id: 'message-1', timestamp: '', afterReplies: 0 });
    branchEntries = conversation;
    const withLast = await request(bridge.path, { ...binding, op: 'replies' });
    assert.deepEqual(withLast.lastMessage, { id: 'u2', timestamp: '2026-11-10T00:00:02Z', afterReplies: 1 });
    const messages = await request(bridge.path, { ...binding, op: 'messages' });
    assert.equal(messages.ok, true); assert.equal(messages.sessionId, session); assert.equal(messages.truncated, false);
    assert.deepEqual(messages.messages.map(item => item.text), ['First ask', 'Second\n\task red']);
    branchEntries = branch;
    const status = await request(bridge.path, { ...binding, op: 'status' });
    assert.equal(status.ok, true); assert.equal(status.sessionId, session); assert.equal(status.text, undefined);
    const payload = '# Terminal annotations\n\n> a | b\n\nFeedback: hi there';
    assert.equal((await request(bridge.path, { ...binding, op: 'insert', sessionId: session, text: payload })).ok, true);
    assert.equal(editor, 'existing draft\n' + payload);
    assert.equal((await request(bridge.path, { ...binding, op: 'send', sessionId: session, text: payload })).ok, true);
    assert.deepEqual(sent, [{ text: payload, options: { deliverAs: 'followUp' } }]);
    editor = '';
    assert.equal((await request(bridge.path, { ...binding, op: 'insert', sessionId: session, text: 'if x:\n\treturn' })).ok, true);
    assert.equal(editor, 'if x:\n    return');
    keepsText = false;
    assert.match((await request(bridge.path, { ...binding, op: 'insert', sessionId: session, text: 'text' })).error, /inspect draft/);
    keepsText = true;
    editor = 'existing draft\n' + payload;
    session = 'conversation-two';
    assert.equal((await request(bridge.path, { ...binding, op: 'insert', sessionId: 'conversation-one', text: 'wrong session' })).ok, false);
    assert.equal((await request(bridge.path, { ...binding, op: 'insert', sessionId: session, text: 'bad\x1b[201~' })).ok, false);
    assert.equal((await request(bridge.path, { ...binding, op: 'send', sessionId: 'conversation-one', text: 'wrong session' })).ok, false);
    idle = false;
    assert.equal((await request(bridge.path, { ...binding, op: 'insert', sessionId: session, text: 'busy' })).ok, false);
    assert.equal((await request(bridge.path, { ...binding, op: 'send', sessionId: session, text: 'busy' })).ok, true);
    assert.deepEqual(sent, [payload, 'busy'].map(text => ({ text, options: { deliverAs: 'followUp' } })));
    assert.equal((await request(bridge.path, { ...binding, block: 'block:other', op: 'snapshot' })).ok, false);
    assert.equal(editor, 'existing draft\n' + payload);
  } finally {
    await bridge.close();
    await assert.rejects(lstat(bridge.path), { code: 'ENOENT' });
    await rm(root, { recursive: true, force: true });
  }
});

test('messages nobody typed are skipped and expanded commands show what was typed', () => {
  const user = (id, text) => ({ type: 'message', id, message: { role: 'user', content: [{ type: 'text', text }] } });
  const reply = id => ({ type: 'message', id, message: { role: 'assistant', content: 'ok' } });
  const skill = '<skill name="review" location="/s/SKILL.md">\nReferences are relative to /s.\n\nLong body\n</skill>';
  const goal = topic => `[GOAL CONFIRMATION focus=goal]\nThe user invoked it.\n\nTopic the user provided:\n<goal_topic>\n${topic}\n</goal_topic>\n\nHow to draft:\n- Keep short.`;
  const entries = [
    user('plain', 'Hello'), reply('r1'),
    user('skill', skill), user('skill-args', `${skill}\n\nbranch main\nand tests`),
    user('goal', goal('Ship it')), user('goal-empty', goal('(no topic provided — ask the user)')),
    user('tweak', '[GOAL TWEAK DRAFT]\nThe user wants to revise.\nCurrent objective:\nOld\nUser request:\nAdd docs'), reply('r2'),
    user('agent', '<agent-message from="a" to="b">\nDone\n</agent-message>'),
    user('auto', '<pi_goal_continuation goal_id="g" kind="checkpoint" v="2"/>'),
    user('auto-long', '<pi_goal_continuation goal_id="g">\nGo on\n</pi_goal_continuation>'), reply('r3'),
  ];
  assert.deepEqual(renderMessages(entries).map(item => [item.id, item.text]), [
    ['plain', 'Hello'], ['skill', '/skill:review'], ['skill-args', '/skill:review branch main\nand tests'],
    ['goal', '/goal Ship it'], ['goal-empty', '/goal'], ['tweak', '/goal-tweak Add docs'],
  ]);
  const last = lastMessage(entries);
  assert.deepEqual([last.id, last.afterReplies], ['tweak', 1]);
  // A message that only mentions such a record, or that has an unknown format, stays as it is.
  for (const text of ['Why <agent-message from="a">x</agent-message>?', '<agent-message> is a tag I saw', '[GOAL CONFIRMATION] new format'])
    assert.equal(renderMessages([user('m', text)])[0].text, text);
});

test('an oversized snapshot fails visibly instead of truncating', () => {
  assert.throws(() => renderBranch([{ type: 'message', message: { role: 'user', content: 'x'.repeat(4 * 1024 * 1024) } }]), /exceeds 4 MiB/);
});

test('a long reply list keeps the newest replies and the divider position', () => {
  const reply = n => ({ type: 'message', message: { role: 'assistant', content: `reply ${n}` } });
  const entries = [1, 2, 3, 4].map(reply);
  entries.splice(3, 0, { type: 'message', id: 'typed', message: { role: 'user', content: 'question' } });
  const cap = options => {
    const { replies, lastMessage: last } = capReplies(renderReplies(entries), lastMessage(entries), options);
    return [replies.map(item => item.text), last.afterReplies];
  };
  assert.deepEqual(cap(), [['reply 1', 'reply 2', 'reply 3', 'reply 4'], 3]);
  assert.deepEqual(cap({ count: 2 }), [['reply 3', 'reply 4'], 1]);
  assert.deepEqual(cap({ count: 1 }), [['reply 4'], 0]);
  const size = Buffer.byteLength(JSON.stringify(renderReplies(entries)[0]));
  assert.deepEqual(cap({ totalBytes: 2 * size }), [['reply 3', 'reply 4'], 1]);
  assert.deepEqual(cap({ totalBytes: 1 }), [['reply 4'], 0]);
  // Ids without a native one count from the start, so they do not change when older replies are dropped.
  assert.equal(capReplies(renderReplies(entries), undefined, { count: 1 }).replies[0].id, 'reply-4');
  assert.deepEqual(capReplies([], undefined), { replies: [], lastMessage: undefined });
  const huge = [reply(1), reply('x'.repeat(4 * 1024 * 1024)), reply(3)];
  assert.deepEqual(capReplies(renderReplies(huge), undefined).replies.map(item => item.text), ['reply 3']);
  assert.throws(() => capReplies(renderReplies(huge.slice(0, 2)), undefined), /Latest Pi reply exceeds 4 MiB/);
});

test('a symlink socket directory is rejected without altering its target', async () => {
  const root = await mkdtemp(join(tmpdir(), 'rex-pi-symlink-test-'));
  try {
    await mkdir(join(root, 'real'), { mode: 0o755 });
    await symlink(join(root, 'real'), join(root, 'link'));
    await assert.rejects(startBridge(() => null, { root: join(root, 'link'), pid: process.pid, session: 's', block: 'b' }), /Unsafe/);
    assert.equal((await lstat(join(root, 'real'))).mode & 0o777, 0o755);
  } finally { await rm(root, { recursive: true, force: true }); }
});

test('a cut message ends on a character boundary and keeps a real replacement character', () => {
  const cut = (text, messageBytes) => capMessages([{ id: 'm', timestamp: '', text }], { messageBytes }).messages[0];
  assert.deepEqual(cut('a\uFFFDbc', 4), { id: 'm', timestamp: '', text: 'a\uFFFD', truncated: true });
  assert.deepEqual(cut('aé', 2), { id: 'm', timestamp: '', text: 'a', truncated: true });
});
