import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { readCliThread } from '../src/cli-sessions.js';
import { CodexClient } from '../src/codex-client.js';

test('CLI detail reuses unchanged data and parses appended records without losing partial lines', async () => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'cloudex-incremental-'));
  const file = path.join(dir, 'rollout-2026-09-25-01a0d7e2-1b3c-7ea1-9c38-3913a8e36e26.jsonl');
  const record = (type, payload) => JSON.stringify({ timestamp: '2026-09-25T10:00:00Z', type, payload });
  try {
    await fs.writeFile(file, `${record('event_msg', { type: 'task_started', turn_id: 'one' })}\n`);
    const initial = await readCliThread(file);
    assert.equal(initial.turns[0].status, 'inProgress');
    assert.strictEqual((await readCliThread(file)).turns[0], initial.turns[0]);
    const completion = record('event_msg', { type: 'task_complete', turn_id: 'one' });
    await fs.appendFile(file, completion.slice(0, 30));
    assert.equal((await readCliThread(file)).turns[0].status, 'inProgress');
    await fs.appendFile(file, `${completion.slice(30)}\n${record('event_msg', { type: 'task_started', turn_id: 'two' })}\n`);
    const appended = await readCliThread(file);
    assert.deepEqual(appended.turns.map((turn) => [turn.id, turn.status]),
      [['one', 'completed'], ['two', 'inProgress']]);
    await fs.writeFile(file, `${record('event_msg', { type: 'task_started', turn_id: 'replacement' })}\n`);
    assert.deepEqual((await readCliThread(file)).turns.map((turn) => turn.id), ['replacement']);
  } finally {
    await fs.rm(dir, { recursive: true, force: true });
  }
});

test('internal response IDs do not create phantom active turns', async () => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'cloudex-turn-'));
  const file = path.join(dir, 'rollout-2026-09-25-01a0d7e2-1b3c-7ea1-9c38-3913a8e36e26.jsonl');
  const records = [];
  const add = (type, payload) => records.push({ timestamp: new Date().toISOString(), type, payload });
  try {
    for (const id of ['first', 'second']) {
      add('event_msg', { type: 'task_started', turn_id: id });
      add('turn_context', { turn_id: id });
      add('response_item', { type: 'message', role: 'user',
        internal_chat_message_metadata_passthrough: { turn_id: id,
          content_item_kinds: ['agents_md.instructions', 'user.text', 'environments.environment_context'] },
        content: [{ type: 'input_text', text: 'Hidden instructions' },
          { type: 'input_text', text: `Hello ${id}` }, { type: 'input_text', text: 'Hidden environment' }] });
      // Older rollouts can contain both representations; show the input once.
      if (id === 'first') add('event_msg', { type: 'user_message', turn_id: id, message: `Hello ${id}` });
      add('response_item', { type: 'message', role: 'assistant', phase: 'final_answer',
        internal_chat_message_metadata_passthrough: { turn_id: `internal-${id}` },
        content: [{ type: 'output_text', text: 'OK' }] });
      await fs.writeFile(file, records.map(JSON.stringify).join('\n'));
      const active = await readCliThread(file);
      assert.equal(active.thread.status.type, 'active');
      assert.equal(active.turns.at(-1).id, id);
      add('event_msg', { type: 'task_complete', turn_id: id });
    }
    await fs.writeFile(file, records.map(JSON.stringify).join('\n'));
    const done = await readCliThread(file);
    assert.equal(done.thread.status.type, 'idle');
    assert.deepEqual(done.turns.map(t => [t.id, t.status]), [['first', 'completed'], ['second', 'completed']]);
    for (const turn of done.turns) {
      assert.equal(turn.items.length, 2);
      assert.equal(turn.items[0].type, 'userMessage');
      assert.equal(turn.items[0].content[0].text, `Hello ${turn.id}`);
      assert.equal(turn.items[1].text, 'OK');
    }
  } finally {
    await fs.rm(dir, { recursive: true, force: true });
  }
});

test('closed threads resubscribe and clear their active turn', async () => {
  const client = new CodexClient();
  client.markThreadSubscribed('thread');
  client.setActiveTurn('thread', 'old-turn');
  client.trackNotification({ method: 'thread/closed', params: { threadId: 'thread' } });
  let resumed = false;
  client.ensureConnected = async () => {};
  client.request = async (method) => { resumed = method === 'thread/resume'; return {}; };
  await client.subscribeThread('thread');
  assert.equal(resumed, true);
  assert.equal(client.getActiveTurn('thread'), undefined);
});

test('thread notifications do not claim another client writer', async () => {
  const client = new CodexClient();
  client.trackNotification({ method: 'thread/started', params: { thread: { id: 'thread' } } });
  assert.equal(client.subscribedThreads.has('thread'), false);
});

test('closing the last phone stream releases its Codex subscription', async () => {
  const client = new CodexClient();
  client.markThreadSubscribed('thread');
  client.setActiveTurn('thread', 'turn');
  const calls = [];
  client.request = async (method, params) => { calls.push([method, params]); return { status: 'unsubscribed' }; };
  await client.unsubscribeThread('thread');
  assert.deepEqual(calls, [['thread/unsubscribe', { threadId: 'thread' }]]);
  assert.equal(client.getActiveTurn('thread'), undefined);
  await client.unsubscribeThread('thread');
  assert.equal(calls.length, 1);
});

test('reconnected phone stream retains its Codex subscription', async () => {
  const client = new CodexClient();
  let resolveResume;
  client.subscriptionRequests.set('thread', new Promise((resolve) => { resolveResume = resolve; }));
  let currentStreamExists = false;
  const calls = [];
  client.request = async (method) => { calls.push(method); return {}; };
  const closing = client.unsubscribeThread('thread', () => !currentStreamExists);
  currentStreamExists = true;
  client.markThreadSubscribed('thread');
  resolveResume();
  await closing;
  assert.deepEqual(calls, []);
  assert.equal(client.subscribedThreads.has('thread'), true);
});

test('reconnect waits for an in-flight unsubscribe before resuming', async () => {
  const client = new CodexClient();
  client.markThreadSubscribed('thread');
  client.ensureConnected = async () => {};
  let finishUnsubscribe;
  const calls = [];
  client.request = async (method) => {
    calls.push(method);
    if (method === 'thread/unsubscribe') {
      await new Promise((resolve) => { finishUnsubscribe = resolve; });
    }
    return {};
  };
  const closing = client.unsubscribeThread('thread');
  await Promise.resolve();
  const reopening = client.subscribeThread('thread');
  assert.deepEqual(calls, ['thread/unsubscribe']);
  finishUnsubscribe();
  await Promise.all([closing, reopening]);
  assert.deepEqual(calls, ['thread/unsubscribe', 'thread/resume']);
  assert.equal(client.subscribedThreads.has('thread'), true);
});

test('new rollout items retain images, MCP calls and file changes', async () => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'cloudex-rollout-'));
  const file = path.join(dir, 'rollout-2026-09-25-01a0d7e2-1b3c-7ea1-9c38-3913a8e36e26.jsonl');
  const records = [
    { type: 'event_msg', payload: { type: 'task_started', turn_id: 'turn' } },
    { type: 'response_item', payload: { type: 'message', role: 'user',
      internal_chat_message_metadata_passthrough: { content_item_kinds: ['user.image'] },
      content: [{ type: 'input_image', image_url: 'data:image/png;base64,AA==' }] } },
    { type: 'event_msg', payload: { type: 'item_completed', turn_id: 'turn',
      item: { type: 'McpToolCall', id: 'mcp-1', server: 'example', tool: 'read', status: 'completed' } } },
    { type: 'event_msg', payload: { type: 'item_completed', turn_id: 'turn',
      item: { type: 'McpToolCall', id: 'mcp-2', server: 'example', tool: 'read', status: 'completed' } } },
    { type: 'event_msg', payload: { type: 'item_completed', turn_id: 'turn',
      item: { type: 'FileChange', id: 'edit', changes: { '/tmp/example.txt': { type: 'add' } }, status: 'completed' } } },
    { type: 'event_msg', payload: { type: 'task_complete', turn_id: 'turn' } },
  ];
  try {
    await fs.writeFile(file, records.map((record) => JSON.stringify({ timestamp: new Date().toISOString(), ...record })).join('\n'));
    const { turns } = await readCliThread(file);
    assert.deepEqual(turns[0].items.map((item) => item.type),
      ['userMessage', 'commandExecution', 'commandExecution', 'commandExecution']);
    assert.equal(turns[0].items[0].content[0].type, 'image');
    assert.equal(turns[0].items[0].content[0].url, 'data:image/png;base64,AA==');
    assert.equal(turns[0].items[1].command, 'example.read');
    assert.equal(turns[0].items[3].command, 'example.txt');
  } finally {
    await fs.rm(dir, { recursive: true, force: true });
  }
});

test('generated and tool images survive history normalization in the original turn', async () => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'cloudex-artifacts-unit-'));
  const file = path.join(dir, 'rollout-2026-09-27-01a0d7e2-1b3c-7ea1-9c38-3913a8e36e26.jsonl');
  try {
    await fs.writeFile(file, [
      { type: 'event_msg', payload: { type: 'task_started', turn_id: 'turn' } },
      { type: 'event_msg', payload: { type: 'item_completed', turn_id: 'turn', item: { type: 'ImageGeneration', id: 'gen', saved_path: '/output/picture.png', result: 'opaque' } } },
      { type: 'event_msg', payload: { type: 'item_completed', turn_id: 'turn', item: { type: 'McpToolCall', id: 'mcp', server: 'tool', tool: 'image', result: { content: [{ type: 'image', mimeType: 'image/png', data: 'aGVsbG8=' }] } } } },
      { type: 'event_msg', payload: { type: 'task_complete', turn_id: 'turn' } },
    ].map(JSON.stringify).join('\n'));
    const result = await readCliThread(file);
    assert.equal(result.turns.length, 1);
    assert.deepEqual(result.turns[0].items.map(({ type, id }) => [type, id]),
      [['imageArtifact', 'gen-images'], ['imageArtifact', 'mcp-images'], ['commandExecution', 'mcp']]);
    assert.deepEqual(result.turns[0].items.flatMap(item => item.attachments || []).map(item => item.path), ['/output/picture.png', 'data:image/png;base64,aGVsbG8=']);
  } finally { await fs.rm(dir, { recursive: true, force: true }); }
});
