import test, { after } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { EventEmitter } from 'node:events';
const root = await fs.mkdtemp(path.join(os.tmpdir(), 'cloudex-history-http-'));
Object.assign(process.env, { AUTH_TOKEN: 'fixture-only', CLOUDEX_AGENT_PROVIDER: 'codex',
  CLOUDEX_HISTORY_SOURCE: 'api-only', CLOUDEX_STATE_DIR: root, CODEX_HOME: root,
  CODEX_SESSIONS_DIR: path.join(root, 'sessions'), CODEX_BIN: '/not-a-real-codex' });
const { CodexClient } = await import('../src/codex-client.js');
const { handle } = await import('../src/server.js');
after(() => fs.rm(root, { recursive: true, force: true }));
const turns = Array.from({ length: 30 }, (_, index) => ({ id: `turn-${index}`, status: 'completed', items: [
  { type: 'userMessage', id: `user-${index}`, content: [{ type: 'text', text: `Question ${index}` }] },
  { type: 'reasoning', id: `reason-${index}`, content: ['reasoning '.repeat(1000)] },
  { type: 'plan', id: `plan-${index}`, text: `Plan ${index}` },
] }));
const thread = { id: 'example', cwd: '/example', status: { type: 'idle' }, turns };
function response() {
  const res = new EventEmitter();
  res.chunks = [];
  res.writeHead = (status, headers) => { res.status = status; res.headers = headers; };
  res.write = chunk => { res.chunks.push(chunk); };
  res.end = chunk => { if (chunk) res.chunks.push(chunk); };
  return res;
}
const req = { method: 'GET', headers: { authorization: 'Bearer fixture-only' } };
test('cold remote replay and directory search resolve a missing archived fork parent by ID, without reading its body', async t => {
  const source = { id: 'remote-start', cwd: '/example' };
  const middle = { id: 'older-fork', cwd: '/example', forkedFromId: source.id };
  const child = { id: 'active-fork', cwd: '/example', forkedFromId: middle.id };
  const answer = (id, text) => ({ id, status: 'completed',
    items: [{ id: 'shared', type: 'agentMessage', phase: 'final_answer', text }] });
  let peer;
  const reads = [];
  t.mock.method(CodexClient.prototype, 'request', async function(method, params) {
    peer = this;
    if (method === 'thread/list') {
      if (params.includedThreadIds) {
        reads.push(params.includedThreadIds);
        assert.ok(params.currentAccountOnly && params.limit === 1);
        assert.deepEqual(params.includedThreadIds, [middle.id]);
        return { data: params.archived ? [middle] : [] };
      }
      return { data: params.archived ? [] : [source, child] };
    }
    if (method === 'thread/unsubscribe') return {};
    assert.equal(method, 'thread/read');
    assert.notEqual(params.threadId, middle.id);
    return { thread: { ...(params.threadId === child.id ? child : source),
      turns: [answer('inherited', 'withdrawn'), answer('new', 'safe')] } };
  });
  async function get(route) {
    const res = response();
    await handle(req, res, new URL('http://localhost/api/' + route));
    return JSON.parse(res.chunks.join(''));
  }
  const live = response(), resume = response();
  const stream = new URL('http://localhost/api/threads/active-fork/stream?view=mobile');
  try {
    await handle(req, live, stream);
    await get('threads');
    const emit = (method, threadId, turnId, delta) => peer.emit('notification', {
      method, params: { threadId, turnId, itemId: 'shared', delta }
    });
    emit('item/agentMessage/delta', child.id, 'inherited', 'old-prefix');
    emit('item/agentMessage/delta', child.id, 'new', 'safe-prefix');
    emit('item/removed', source.id, 'inherited');
    await handle(req, resume, stream);
    assert.match(resume.chunks.join(''), /safe-prefix/);
    assert.doesNotMatch(resume.chunks.join(''), /old-prefix/);
    assert.equal(live.chunks.join('').match(/event: history\/changed/g)?.length, 1);
    assert.deepEqual((await get('threads/active-fork/message-index?q=withdrawn')).data, []);
    assert.deepEqual((await get('search/messages?q=withdrawn')).data, []);
    assert.deepEqual((await get('threads/active-fork')).turns.map(t => t.items.map(i => i.text)), [[], ['safe']]);
    assert.equal(live.chunks.join('').match(/event: history\/changed/g)?.length, 1);
    assert.ok(reads.length > 0 && reads.length <= 2);
  } finally {
    for (const res of [live, resume]) res.emit('close');
    peer?.emit('notification', { method: 'account/updated', params: {} });
  }
});

test('an unavailable fork parent masks withdrawn items across HTTP and live updates without hiding other turns or projects', async t => {
  const child = { id: 'orphaned-fork', cwd: '/example', forkedFromId: 'unavailable' };
  const other = { id: 'unrelated', cwd: '/other' };
  const answer = (id, text) => ({ id, status: 'completed',
    items: [{ type: 'agentMessage', phase: 'final_answer', id: 'shared', text }] });
  const stale = [];
  let parentVisible = false;
  let peer;
  t.mock.method(CodexClient.prototype, 'request', async function(method, params) {
    peer = this;
    if (method === 'thread/list' && params.includedThreadIds) {
      return { data: parentVisible && params.archived ? [{ id: child.forkedFromId, cwd: child.cwd }] : [] };
    }
    if (method === 'thread/list') return { data: params.archived ? [] : [child, other] };
    if (method === 'thread/unsubscribe') return {};
    assert.equal(method, 'thread/read');
    const fork = params.threadId === child.id;
    const old = answer('old', fork ? 'withdrawn text' : 'unrelated text');
    if (fork) old.items.push(...stale);
    return { thread: { ...(fork ? child : other), turns: [old, answer('new', 'retained text')] } };
  });
  async function get(route) {
    const res = response();
    await handle(req, res, new URL('http://localhost/api/' + route));
    return JSON.parse(res.chunks.join(''));
  }
  const live = response();
  try {
    await get('threads');
    const latest = 'threads/orphaned-fork?limit=1&view=compact';
    const before = await get(latest);
    await handle(req, live, new URL('http://localhost/api/threads/orphaned-fork/stream?view=mobile'));
    peer.emit('notification', { method: 'item/removed', params: { threadId: 'origin', turnId: 'old', itemId: 'shared' } });
    assert.deepEqual((await get('threads/orphaned-fork/message-index?q=text')).data.map(row => row.turnId), ['new']);
    assert.deepEqual((await get(latest + '&around=old')).turns[0].items, []);
    const restricted = (await get(latest)).thread.inheritedRevision;
    assert.notEqual(restricted, before.thread.inheritedRevision);
    assert.deepEqual((await get('search/messages?q=text')).data.map(row => row.text),
      ['retained text', 'unrelated text', 'retained text']);
    for (const turnId of ['old', 'new']) peer.emit('notification', { method: 'item/agentMessage/delta',
      params: { threadId: child.id, turnId, itemId: 'shared', delta: turnId + '-prefix' } });
    assert.equal(live.chunks.join('').match(/event: history\/changed/g)?.length, 1);
    assert.doesNotMatch(live.chunks.join(''), /old-prefix/);
    assert.match(live.chunks.join(''), /new-prefix/);
    // A temporary match must not suppress a later decision on the fork itself.
    for (const id of ['item', 'snapshot']) {
      const item = { type: 'agentMessage', id, text: 'stale' };
      stale.push(item);
      peer.emit('notification', { method: 'item/removed', params: { threadId: 'origin', turnId: 'old', itemId: id } });
      const hidden = { ...item, moderation: { moderated: true } };
      peer.emit('notification', id === 'item'
        ? { method: 'item/completed', params: { threadId: child.id, turnId: 'old', item: hidden } }
        : { method: 'turn/completed', params: { threadId: child.id, turn: { id: 'old', items: [hidden] } } });
    }
    // Once the peer proves the missing parent is an independent root, an
    // unrelated removal with exactly the same IDs must no longer apply.
    parentVisible = true;
    const restored = await get('threads/orphaned-fork?limit=1&around=old');
    assert.notEqual(restored.thread.inheritedRevision, restricted);
    assert.deepEqual(restored.turns[0].items.map(row => row.text), ['withdrawn text']);
  } finally {
    live.emit('close');
    peer?.emit('notification', { method: 'account/updated', params: {} });
  }
});

test('a withdrawal after the first search worker reads an unresolved fork still removes its snippet', async t => {
  const child = { id: 'first-fork', cwd: '/example', forkedFromId: 'missing-parent' };
  const concurrent = { id: 'second', cwd: '/example' };
  const later = { id: 'third', cwd: '/example', forkedFromId: concurrent.id };
  const waiting = Promise.withResolvers();
  let peer;
  t.mock.method(CodexClient.prototype, 'request', async function(method, params) {
    peer = this;
    if (method === 'thread/list') return { data: params.includedThreadIds || params.archived ? [] : [child, concurrent, later] };
    assert.equal(method, 'thread/read');
    if (params.threadId === concurrent.id) await waiting.promise;
    if (params.threadId === later.id) {
      peer.emit('notification', { method: 'item/removed', params: { threadId: 'missing-origin', turnId: 'old', itemId: 'a' } });
      waiting.resolve();
    }
    const row = [child, concurrent, later].find(row => row.id === params.threadId);
    return { thread: { ...row, turns: [{ id: 'old', status: 'completed', items: [
      { type: 'agentMessage', id: 'a', phase: 'final_answer', text: 'match' },
    ] }] } };
  });
  try {
    const res = response();
    await handle(req, res, new URL('http://localhost/api/search/messages?q=match'));
    assert.deepEqual(JSON.parse(res.chunks.join('')).data.map(row => row.threadId), [concurrent.id, later.id]);
  } finally {
    peer?.emit('notification', { method: 'account/updated', params: {} });
  }
});

test('a late remote directory invalidates a live branch once and a disconnect drops account-specific replay', async t => {
  const source = { id: 'late-origin', cwd: '/example' };
  const child = { id: 'late-child', cwd: '/example', forkedFromId: source.id };
  let peer;
  t.mock.method(CodexClient.prototype, 'listModels', async function() { peer = this; return { data: [] }; });
  await handle(req, response(), new URL('http://localhost/api/models'));
  peer.emit('notification', { method: 'account/updated', params: {} });
  t.mock.method(CodexClient.prototype, 'request', async method => {
    if (method === 'thread/unsubscribe') return {};
    assert.equal(method, 'thread/list');
    return { data: [child, source] };
  });
  const live = response(), resumed = response();
  const stream = new URL('http://localhost/api/threads/late-child/stream?view=mobile');
  try {
    await handle(req, live, stream);
    const emit = (method, threadId, itemId, delta) => peer.emit('notification', {
      method, params: { threadId, turnId: 'inherited', itemId, delta }
    });
    emit('item/agentMessage/delta', child.id, 'a', 'private-before');
    emit('item/removed', source.id, 'a');
    for (let i = 0; i < 2; i++) await handle(req, response(), new URL('http://localhost/api/threads'));
    assert.equal(live.chunks.join('').match(/event: history\/changed/g)?.length, 1);
    emit('item/agentMessage/delta', child.id, 'b', 'private-after');
    const id = live.chunks.join('').match(/id: ([^\n]+)/)[1];
    peer.emit('disconnected');
    await handle({ ...req, headers: { ...req.headers, 'last-event-id': id } }, resumed, stream);
    assert.doesNotMatch(resumed.chunks.join(''), /private-/);
    assert.match(resumed.chunks.join(''), /"resetRequired":true/);
  } finally {
    for (const res of [live, resumed]) res.emit('close');
    peer.emit('notification', { method: 'account/updated', params: {} });
  }
});

test('real compact HTTP pages keep cursors and plans without embedding the complete history', async t => {
  t.mock.method(CodexClient.prototype, 'request', async (method) => {
    assert.equal(method, 'thread/read');
    return { thread };
  });
  const res = response();
  await handle(req, res, new URL('http://localhost/api/threads/example?limit=3&view=compact'));
  const detail = JSON.parse(res.chunks.join(''));
  assert.equal(detail.thread.turns, undefined);
  assert.equal(detail.hasMoreBefore, true);
  assert.equal(detail.nextBefore, 'turn-27');
  assert.deepEqual(detail.turns.map(turn => turn.id), ['turn-27', 'turn-28', 'turn-29']);
  assert.deepEqual(detail.turns[0].items.map(item => item.type), ['userMessage', 'plan']);
  assert.equal(detail.turns[0].processItemCount, 1);
  assert.ok(res.chunks.join('').length < 2500, 'compact response must stay proportional to its page');
  const older = response();
  await handle(req, older, new URL('http://localhost/api/threads/example?limit=3&view=compact&before=turn-27'));
  assert.deepEqual(JSON.parse(older.chunks.join('')).turns.map(turn => turn.id), ['turn-24', 'turn-25', 'turn-26']);
  const index = response();
  await handle(req, index, new URL('http://localhost/api/threads/example/message-index'));
  assert.ok(JSON.parse(index.chunks.join('')).data.some(item => item.text === 'Plan 29'));
  await assert.rejects(handle(req, response(), new URL('http://localhost/api/threads/example?limit=3&before=rolled-back')),
    { status: 409 }, 'a missing anchor must not return the latest page as older history');
  assert.equal(thread.turns.length, 30, 'pagination must not mutate the stored history');
});
test('compact process revisions track equal-size edits without disclosing hidden items or invalidating visible prefixes', async t => {
  const question = { id: 'q', type: 'userMessage', content: [{ type: 'text', text: 'Question' }] };
  const progress = { id: 'note', type: 'agentMessage', phase: 'commentary', text: 'PRIVATE progress A' };
  const command = { id: 'tool', type: 'commandExecution', command: 'echo PRIVATE_A', status: 'completed',
    diff: [{ name: 'file', lines: ['+PRIVATE output A'] }] };
  const answer = { id: 'answer', type: 'agentMessage', phase: 'final_answer', text: 'Answer' };
  const turn = { id: 'turn', status: 'completed', items: [question, progress, command, answer] };
  t.mock.method(CodexClient.prototype, 'request', async () => ({ thread: { ...thread, turns: [turn] } }));
  async function read(query = 'view=compact') {
    const res = response();
    await handle(req, res, new URL('http://localhost/api/threads/example?' + query));
    return JSON.parse(res.chunks.join(''));
  }
  const base = await read('view=compact&sync=1');
  const first = base.turns[0].processRevision;
  assert.match(first, /^[A-Za-z0-9_-]+$/);
  assert.equal((await read()).turns[0].processRevision, first);
  const revisions = new Set([first]);
  for (const change of [
    () => { command.command = 'echo PRIVATE_B'; },
    () => { command.diff[0].lines[0] = '+PRIVATE output B'; },
    () => { command.status = 'cancelled'; },
    () => { progress.text = 'PRIVATE progress B'; },
    () => { turn.items = [question, command, progress, answer]; },
  ]) {
    change();
    const delta = await read('view=compact&sync=1&base=' + base.syncToken);
    const row = delta.turns[0];
    assert.equal(row.processItemCount, 2);
    assert.equal(row.detailsLoaded, false);
    assert.equal(delta.retained.turn, 2);
    assert.deepEqual(row.items, []);
    assert.doesNotMatch(JSON.stringify(delta), /PRIVATE/);
    assert.ok(row.processRevision && !revisions.has(row.processRevision));
    revisions.add(row.processRevision);
  }
  const visible = await read('view=compact&includeChanges=1');
  question.content[0].text += ' revised';
  answer.text += ' revised';
  command.diff[0].lines[0] = '+new visible diff';
  assert.equal((await read('view=compact&includeChanges=1')).turns[0].processRevision, visible.turns[0].processRevision);
  assert.equal((await read('')).turns[0].processRevision, undefined);
  turn.status = 'inProgress';
  assert.equal((await read()).turns[0].processRevision, undefined);
  turn.status = 'completed';
  turn.items = [question, answer];
  assert.equal((await read()).turns[0].processRevision, undefined);
  turn.items.push(progress, { type: 'reasoning', id: 'omitted', content: ['PRIVATE raw'] });
  assert.equal((await read()).turns[0].processRevision, undefined, 'a partial process cannot certify an expanded copy');
});

test('directory search returns both sides of matching turns beyond page and snippet limits', async t => {
  const old = { id: 'earlier', status: 'completed', items: [
    { type: 'userMessage', id: 'u', content: [{ type: 'text', text: 'Original prompt' }] },
    { type: 'agentMessage', id: 'c', phase: 'commentary', text: 'INTERNAL Search' },
    { type: 'agentMessage', id: 'a', phase: 'final_answer',
      text: 'x' + '🙂'.repeat(600) + '全量 Search [1] 结束' + '回'.repeat(800) },
  ] };
  t.mock.method(CodexClient.prototype, 'request', async () => ({ thread: { ...thread, turns: [old, ...turns] } }));
  const query = async q => {
    const res = response();
    await handle(req, res, new URL('http://localhost/api/threads/example/message-index' +
      (q == null ? '' : '?q=' + encodeURIComponent(q))));
    return JSON.parse(res.chunks.join(''));
  };
  const full = await query();
  assert.equal(full.data.length, 62);
  assert.ok(!full.data[1].text.includes('Search'));
  assert.ok(full.data[1].text.isWellFormed());
  assert.ok(!full.data[1].text.includes('\uFFFD'));
  assert.deepEqual((await query(' 全量\n SEARCH   [1] ')).data.map(item => item.id), ['u','a']);
  const found = await query('search [1]');
  assert.equal(found.query, 'search [1]');
  assert.deepEqual(found.data.map(item => item.id), ['u','a']);
  assert.ok(found.data[1].text.includes('全量 Search [1] 结束'));
  assert.ok(found.data[1].text.length < 250);
  assert.ok(found.data[1].text.isWellFormed());
  assert.deepEqual((await query('INTERNAL')).data, []);
  assert.deepEqual((await query('QUESTION 29')).data.map(item => item.id), ['user-29', 'plan-29']);
  assert.deepEqual((await query('.*')).data, []);
});
test('directory and compact jumps never mistake stopped progress notes for answers', async t => {
  const stopped = ['failed', 'interrupted', 'aborted', 'cancelled', 'canceled'].map((status, i) => ({
    id: 'stop-' + i, status, items: [
      { id: 'q-' + i, type: 'userMessage', content: [{ type: 'text', text: 'question' }] },
      ...(i ? [{ id: 'reply-' + i, type: 'agentMessage', text: 'reply', ...(i === 2 && { phase: 'final_answer' }) }] : []),
      { id: 'progress-' + i, type: 'agentMessage', phase: 'commentary', text: 'progress' },
    ],
  }));
  t.mock.method(CodexClient.prototype, 'request', async (method) => {
    if (method === 'thread/list') return { data: [{ ...thread, turns: stopped }] };
    return { thread: { ...thread, turns: stopped } };
  });
  const read = async path => {
    const res = response();
    await handle(req, res, new URL('http://localhost/api/' + path));
    assert.equal(res.status, 200);
    return JSON.parse(res.chunks.join(''));
  };
  const compact = (await read('threads/example?view=compact')).turns;
  const index = (await read('threads/example/message-index')).data;
  assert.deepEqual(index.map(row => row.id), ['q-0', 'q-1', 'reply-1', 'q-2', 'reply-2', 'q-3', 'reply-3', 'q-4', 'reply-4']);
  assert.deepEqual(compact.flatMap(turn => turn.items.map(item => item.id)), index.map(row => row.id));
  assert.ok(compact.every(turn => turn.processItemCount === 1));
  assert.deepEqual((await read('search/messages?q=progress')).data, []);
  assert.equal((await read('search/messages?q=reply')).data.length, 4);
});
test('remote search reads empty list summaries, checks visible turns and excludes private progress', async t => {
  const page = { ...thread, id: 'page-search', historyMode: 'paginated', turns: [] };
  const legacy = { ...thread, id: 'legacy-search', turns: [] };
  const result = [
    { id: 'q', type: 'userMessage', content: [{ type: 'text', text: '核对  地图' }] },
    { id: 'c', type: 'agentMessage', text: '核对 地图 private-progress', phase: 'commentary' },
    { id: 'r', type: 'agentMessage', text: '已核对 地图。', phase: 'final_answer' },
    { id: 'h', type: 'agentMessage', text: '核对 地图 private-hidden', phase: 'final_answer', moderation: { moderated: true } },
  ];
  const itemRequests = [];
  t.mock.method(CodexClient.prototype, 'request', async (method, params) => {
    if (method === 'thread/list') {
      assert.equal(params.currentAccountOnly, true);
      return { data: params.archived || params.ancestorThreadId ? [] : [page, legacy] };
    }
    if (method === 'thread/read') {
      if (params.threadId === page.id) return { thread: page };
      assert.equal(params.threadId, legacy.id);
      return { thread: params.includeTurns ? { ...legacy, turns: [{ id: 'old', status: 'completed', items: result }] } : legacy };
    }
    if (method === 'thread/turns/list') return { data: [{ id: 'new', status: 'completed' }] };
    if (method === 'thread/items/list') {
      itemRequests.push(params.turnId);
      return { data: result.map(item => ({ item, turnId: 'new' })) };
    }
    throw Object.assign(new Error('unsupported'), { error: { code: -32601 } });
  });
  const res = response();
  await handle(req, res, new URL('http://localhost/api/search/messages?q=' + encodeURIComponent('核对 地图')));
  const found = JSON.parse(res.chunks.join('')).data;
  assert.deepEqual(found.map(hit => [hit.threadId, hit.turnId, hit.messageId]), [
    [page.id, 'new', 'q'], [page.id, 'new', 'r'], [legacy.id, 'old', 'q'], [legacy.id, 'old', 'r'],
  ]);
  assert.deepEqual(itemRequests, ['new']);
  assert.doesNotMatch(JSON.stringify(found), /private/);
});

test('SSE tells reverse proxies to deliver events immediately', async () => {
  const res = response();
  try {
    await handle(req, res, new URL('http://localhost/api/threads/example/stream'));
    assert.equal(res.headers['x-accel-buffering'], 'no');
    assert.match(res.headers['cache-control'], /no-transform/);
    assert.match(res.chunks.join(''), /event: replay-complete/);
  } finally { res.emit('close'); }
});

test('pagination does not scan media or process items outside the requested page', async t => {
  const oldTurn = { id: 'old', get items() { throw new Error('old history must not be processed'); } };
  t.mock.method(CodexClient.prototype, 'request', async () => ({ thread: { ...thread, turns: [oldTurn, turns.at(-1)] } }));
  const res = response();
  await handle(req, res, new URL('http://localhost/api/threads/example?limit=1&view=compact'));
  assert.deepEqual(JSON.parse(res.chunks.join('')).turns.map(turn => turn.id), ['turn-29']);
});

test('inline image bytes are fetched separately from history and SSE', async t => {
  const data = Buffer.from('fixture image '.repeat(100000));
  const item = { id: 'image', type: 'mcpToolCall', arguments: { input: 'PRIVATE' }, aggregatedOutput: 'PRIVATE',
    result: { content: [{ type: 'image', mimeType: 'image/png', data: data.toString('base64') }] } };
  t.mock.method(CodexClient.prototype, 'request', async () => ({ thread: { id: 'image-thread', turns: [{ id: 'images', status: 'inProgress', items: [item] }] } }));
  const res = response();
  await handle(req, res, new URL('http://localhost/api/threads/image-thread?limit=1&view=compact'));
  assert.ok(res.chunks.join('').length < 1000, 'chat response must not contain base64 or the original tool result');
  const artifact = JSON.parse(res.chunks.join('')).turns[0].items[0];
  assert.equal(artifact.id, 'image-images');
  const file = artifact.attachments[0].path;
  assert.ok(file.startsWith(path.join(root, 'inline-media')));
  const download = response();
  await handle(req, download, new URL(`http://localhost/api/file?path=${encodeURIComponent(file)}`));
  assert.equal(download.status, 200);
  assert.equal(download.headers['content-type'], 'image/png');
  assert.deepEqual(download.chunks[0], data);
  let client;
  t.mock.method(CodexClient.prototype, 'listModels', async function() { client = this; return { data: [] }; });
  await handle(req, response(), new URL('http://localhost/api/models'));
  const stream = response();
  try {
    await handle(req, stream, new URL('http://localhost/api/threads/image-thread/stream?view=mobile'));
    client.emit('notification', { method: 'item/completed', params: { threadId: 'image-thread', item } });
    assert.ok(stream.chunks.join('').length < 2000, 'live event must also contain an image reference');
    assert.doesNotMatch(stream.chunks.join(''), /PRIVATE|images-images/);
    assert.deepEqual(JSON.parse(stream.chunks.at(-1).match(/data: (.*)/)[1]).params.item, artifact);
  } finally { stream.emit('close'); }
});

test('removed or hidden images stay out of replay and stale pages without dropping unrelated items', async t => {
  const threadId = 'image-visibility';
  const raw = { id: 'a', type: 'imageView', path: '/output/private-a.png' };
  const generated = { id: 'b', type: 'imageGeneration', savedPath: '/output/private-b.png' };
  const artifact = { type: 'imageArtifact', id: 'a-images', attachments: [{ kind: 'image', path: raw.path, name: 'private-a.png' }] };
  const file = { name: 'notes.pdf', kind: 'file', path: '/output/notes.pdf' };
  const ordinary = { type: 'agentMessage', id: 'ordinary-images', text: 'VISIBLE_REPLY',
    attachments: [null, { ...file, path: 123 }, { ...file, output: 'PRIVATE' }] };
  let peer;
  t.mock.method(CodexClient.prototype, 'listModels', async function() { peer = this; return { data: [] }; });
  t.mock.method(CodexClient.prototype, 'request', async method => {
    if (method === 'thread/read') return { thread: { id: threadId, historyMode: 'paginated' } };
    if (method === 'thread/turns/list') return { data: [{ id: 'turn', status: 'completed' }] };
    if (method === 'thread/items/list') return { data: [raw, generated, ordinary].map(item => ({ turnId: 'turn', item })) };
    return { data: [] };
  });
  await handle(req, response(), new URL('http://localhost/api/models'));
  const emit = (method, extra) => peer.emit('notification', { method, params: { threadId, turnId: 'turn', ...extra } });
  const base = 'http://localhost/api/threads/' + threadId;
  const live = response(), mobile = response(), legacy = response();
  try {
    await handle(req, live, new URL(base + '/stream?view=mobile'));
    const page = response();
    await handle(req, page, new URL(base + '?view=compact'));
    const pageItems = JSON.parse(page.chunks.join('')).turns[0].items;
    assert.deepEqual(pageItems.map(i => i.id), ['a-images', 'b-images', 'ordinary-images']);
    assert.deepEqual(pageItems.at(-1).attachments, [file]);
    for (const item of [raw, generated, ordinary]) emit('item/completed', { item });
    emit('item/updated', { item: { ...artifact, arguments: 'PRIVATE', output: 'PRIVATE' }, output: 'PRIVATE' });
    assert.match(live.chunks.join(''), /notes\.pdf/);
    assert.doesNotMatch(live.chunks.join(''), /PRIVATE|images-images/);
    emit('turn/started', { turn: { id: 'turn', items: [artifact] } });
    emit('item/updated', { item: { ...artifact, id: 42 } });
    live.chunks.length = 0;
    emit('item/removed', { itemId: 42 });
    emit('item/removed', { itemId: 'a', output: 'PRIVATE' });
    emit('item/removed', { itemId: 'a' });
    emit('item/completed', { item: { ...generated, moderation: { display: { mode: 'hide' } } } });
    emit('item/removed', { itemId: 'ordinary' });
    emit('item/updated', { item: artifact });
    emit('turn/completed', { turn: { id: 'turn', items: [raw, artifact, generated, ordinary] } });
    emit('thread/started', { thread: { id: threadId, turns: [
      { id: 'prior', items: [{ ...artifact, id: 'c-images' }] },
      { id: 'turn', items: [{ ...raw, id: 'c', moderation: { moderated: true } }] },
    ] } });
    await handle(req, mobile, new URL(base + '/stream?view=mobile'));
    await handle(req, legacy, new URL(base + '/stream'));
    const stale = response();
    await handle(req, stale, new URL(base + '?view=compact'));
    for (const res of [live, mobile, legacy, stale]) {
      const text = res.chunks.join('');
      assert.doesNotMatch(text, /private-|"type":"imageArtifact"|images-images|PRIVATE/);
      if (res !== stale) assert.match(text, /"itemId":"a-images","itemType":"imageArtifact"/);
      if (res !== live) {
        assert.match(text, /VISIBLE_REPLY/);
        assert.match(text, /notes\.pdf/);
      }
      if (res === live || res === mobile) for (const id of ['a', 'a-images', 'b', 'b-images']) {
        assert.ok(text.includes('"itemId":"' + id + '"'));
      }
    }
  } finally { for (const res of [live, mobile, legacy]) res.emit('close'); }
});

test('reconnect replays only missing events and reconciles gaps or server restarts', async t => {
  let client;
  t.mock.method(CodexClient.prototype, 'listModels', async function() { client = this; return { data: [] }; });
  await handle(req, response(), new URL('http://localhost/api/models'));
  const threadId = 'replay-fixture';
  const emit = delta => client.emit('notification', { method: 'item/agentMessage/delta', params: { threadId, delta } });
  const first = response();
  await handle(req, first, new URL(`http://localhost/api/threads/${threadId}/stream`));
  emit('before');
  const cursor = first.chunks.join('').match(/id: ([^\n]+)/)[1];
  first.emit('close');
  emit('after');
  const reconnect = response();
  try {
    await handle({ ...req, headers: { ...req.headers, 'last-event-id': cursor } }, reconnect, new URL(`http://localhost/api/threads/${threadId}/stream`));
    assert.doesNotMatch(reconnect.chunks.join(''), /"delta":"before"/);
    assert.match(reconnect.chunks.join(''), /"delta":"after"/);
    assert.match(reconnect.chunks.join(''), /"resetRequired":false/);
  } finally { reconnect.emit('close'); }
  for (let index = 0; index < 260; index++) emit(String(index));
  for (const stale of [cursor, 'previous-controller:1']) {
    const gap = response();
    try {
      await handle({ ...req, headers: { ...req.headers, 'last-event-id': stale } }, gap, new URL(`http://localhost/api/threads/${threadId}/stream`));
      assert.match(gap.chunks.join(''), /"resetRequired":true/);
      assert.match(gap.chunks.join(''), /event: history\/changed/);
      assert.doesNotMatch(gap.chunks.join(''), /event: notification/);
      assert.match(gap.chunks.join(''), /id: [^\n]+\nevent: replay-complete/);
    } finally { gap.emit('close'); }
  }
});

test('selected external history updates arrive without waiting for the project scan', async t => {
  // Previous replay tests can leave a real metadata timer outstanding. Run
  // this scheduler on its own clock so that timer cannot consume this tick.
  const { handle, notifyHistoryChanged } = await import('../src/server.js?history-timers');
  t.mock.timers.enable({ apis: ['setTimeout'] });
  // Keep the mock in integer milliseconds so ceil((t + 80) - t) cannot round to 81.
  let now = Math.floor(performance.now());
  t.mock.method(performance, 'now', () => now);
  const advance = ms => { now += ms; t.mock.timers.tick(ms); };
  const listing = t.mock.method(CodexClient.prototype, 'request', async method => {
    assert.equal(method, 'thread/list');
    return { data: [] };
  });
  const id = '11111111-1111-4111-8111-111111111111';
  const selected = response();
  const other = response();
  const global = response();
  const notices = () => (selected.chunks.join('').match(/event: history\/changed/g) || []).length;
  const burst = () => {
    for (let index = 0; index < 5; index++) notifyHistoryChanged('/fixture/rollout-2026-10-03-' + id + '.jsonl');
  };
  try {
    await handle(req, selected, new URL(`http://localhost/api/threads/${id}/stream`));
    await handle(req, other, new URL('http://localhost/api/threads/other/stream'));
    burst();
    await handle(req, global, new URL('http://localhost/api/events?view=mobile'));
    advance(1);
    assert.ok(listing.mock.callCount() > 0, 'a new connection preempts a scheduled scan');
    assert.equal(notices(), 0);
    advance(15);
    assert.equal(notices(), 1);
    burst();
    advance(40);
    burst();
    advance(39);
    assert.equal(notices(), 1, 'continuous writes are rate-limited');
    advance(1);
    assert.equal(notices(), 2, 'later writes cannot push a scheduled notification back');
    assert.doesNotMatch(other.chunks.join(''), /event: history\/changed/);
  } finally { selected.emit('close'); other.emit('close'); global.emit('close'); }
});

test('disconnect clears approvals and questions whose upstream requests no longer exist', async t => {
  let client;
  t.mock.method(CodexClient.prototype, 'listModels', async function() { client = this; return { data: [] }; });
  await handle(req, response(), new URL('http://localhost/api/models'));
  client.emit('serverRequest', { id: 1, method: 'item/commandExecution/requestApproval', params: { threadId: 'example', command: 'fixture' } });
  client.emit('serverRequest', { id: 2, method: 'tool/requestUserInput', params: { threadId: 'example', questions: [] } });
  for (const route of ['approvals', 'inputs']) {
    const res = response();
    await handle(req, res, new URL(`http://localhost/api/${route}`));
    assert.equal(JSON.parse(res.chunks.join('')).data.length, 1);
    if (route === 'inputs') assert.equal(JSON.parse(res.chunks.join('')).data[0].method, 'item/tool/requestUserInput');
  }
  client.emit('disconnected');
  for (const route of ['approvals', 'inputs']) {
    const res = response();
    await handle(req, res, new URL(`http://localhost/api/${route}`));
    assert.deepEqual(JSON.parse(res.chunks.join('')).data, []);
  }
});

test('mobile events send each delta once, redact tool output, and keep the legacy stream intact', async t => {
  let peer;
  t.mock.method(CodexClient.prototype, 'listModels', async function() { peer = this; return { data: [] }; });
  t.mock.method(CodexClient.prototype, 'request', async () => ({ data: [] }));
  await handle(req, response(), new URL('http://localhost/api/models'));
  const global = response(), mobile = response(), legacy = response();
  try {
    await handle(req, global, new URL('http://localhost/api/events?view=mobile'));
    await handle(req, mobile, new URL('http://localhost/api/threads/live/stream?view=mobile'));
    await handle(req, legacy, new URL('http://localhost/api/threads/live/stream'));
    peer.emit('notification', { method: 'item/agentMessage/delta', params: { threadId: 'live', delta: 'once' } });
    peer.emit('notification', { method: 'item/completed', params: { threadId: 'live',
      item: { id: 'cmd', type: 'commandExecution', command: 'rg fixture', aggregatedOutput: 'ONLY_FOR_LEGACY' } } });
    assert.equal((mobile.chunks.join('').match(/"once"/g) || []).length, 1);
    assert.match(mobile.chunks.join(''), /rg fixture/);
    assert.doesNotMatch(mobile.chunks.join(''), /ONLY_FOR_LEGACY|event: delta/);
    assert.doesNotMatch(global.chunks.join(''), /event: notification|ONLY_FOR_LEGACY/);
    assert.match(legacy.chunks.join(''), /event: delta/);
    assert.match(legacy.chunks.join(''), /ONLY_FOR_LEGACY/);
  } finally {
    for (const stream of [mobile, legacy, global]) stream.emit('close');
  }
});

async function postChunks(route, chunks) {
  const { Readable } = await import('node:stream');
  const request = Object.assign(Readable.from(chunks), { method: 'POST', headers: req.headers });
  const res = response();
  await handle(request, res, new URL('http://localhost/api/' + route));
  return res;
}

test('explicit approval choices are authoritative and request keys protect reused IDs', async t => {
  let peer, accepted;
  t.mock.method(CodexClient.prototype, 'listModels', async function() { peer = this; return { data: [] }; });
  t.mock.method(CodexClient.prototype, 'request', async () => ({ data: [] }));
  t.mock.method(CodexClient.prototype, 'respondServerRequest', (id, result) => { accepted = result; });
  await handle(req, response(), new URL('http://localhost/api/models'));
  const approval = async choices => {
    peer.emit('serverRequest', { id: 4, method: 'item/commandExecution/requestApproval',
      params: { threadId: 'fixture', availableDecisions: choices } });
    const res = response();
    await handle(req, res, new URL('http://localhost/api/approvals'));
    return JSON.parse(res.chunks.join('')).data.find(record => record.id === '4');
  };
  const first = await approval([{ acceptWithExecpolicyAmendment: {} }]);
  assert.deepEqual(first.availableDecisions, []);
  const post = (decision, requestKey) => postChunks('approvals/4/respond', [JSON.stringify({ decision, requestKey })]);
  await assert.rejects(post('accept', first.requestKey), { status: 422 });
  const second = await approval(['accept', 'cancel']);
  for (const key of [undefined, null, '', first.requestKey]) {
    assert.equal((await post('accept', key)).status, 409);
  }
  await assert.rejects(post('acceptForSession', second.requestKey), { status: 422 });
  assert.equal(accepted, undefined);
  assert.equal((await post('cancel', second.requestKey)).status, 200);
  assert.deepEqual(accepted, { decision: 'cancel' });
});

async function approvalPeer(t) {
  let peer;
  const replies = [];
  t.mock.method(CodexClient.prototype, 'listModels', async function() { peer = this; return { data: [] }; });
  t.mock.method(CodexClient.prototype, 'request', async method => method === 'thread/read'
    ? { thread: { id: 'review', turns: [{ id: 'turn', items: [] }] } } : { data: [] });
  t.mock.method(CodexClient.prototype, 'respondServerRequest', (id, result) => replies.push({ id, result }));
  await handle(req, response(), new URL('http://localhost/api/models'));
  async function get(route) {
    const res = response();
    await handle(req, res, new URL('http://localhost/api/' + route));
    return JSON.parse(res.chunks.join(''));
  }
  return {
    get, replies,
    async ask(params, method = 'commandExecution') {
      peer.emit('serverRequest', { id: 71, method: 'item/' + method + '/requestApproval',
        params: { threadId: 'review', turnId: 'turn', itemId: 'tool', ...params } });
      return (await get('approvals')).data.find(record => record.id === '71');
    },
    answer: (decision, requestKey) => postChunks('approvals/71/respond', [JSON.stringify({ decision, requestKey })]),
  };
}

test('human checkpoints require the exact request and reject any session-wide grant', async t => {
  const { ask, answer, replies } = await approvalPeer(t);
  for (const availableDecisions of [undefined, ['accept', 'acceptForSession', 'decline', 'cancel']]) {
    const approval = await ask({ kind: 'humanCommand', command: 'npm test', availableDecisions });
    assert.equal(approval.kind, 'humanCommand');
    assert.deepEqual(approval.availableDecisions, ['accept', 'decline', 'cancel']);
    assert.equal((await answer('accept')).status, 409);
    await assert.rejects(answer('acceptForSession', approval.requestKey), { status: 422 });
    assert.equal((await answer('accept', approval.requestKey)).status, 200);
  }
  assert.deepEqual(replies, Array(2).fill({ id: 71, result: { decision: 'accept' } }));
});

test('approval previews include the exact extra scope and unknown permissions never grant access', async t => {
  const { get, ask, answer, replies } = await approvalPeer(t);
  const permissions = { network: { enabled: true }, fileSystem: {
    read: ['/older scope'], write: ['/build'], globScanMaxDepth: 2,
    entries: [
      { access: 'write', path: { type: 'path', path: '/build' } },
      { access: 'read', path: { type: 'special', value: { kind: 'project_roots', subpath: 'src' } } },
      { access: 'deny', path: { type: 'glob_pattern', pattern: '**/.env' } },
    ],
  } };
  const action = await ask({ kind: 'writeStdin', command: 'yes', additionalPermissions: permissions });
  assert.equal(action.kind, 'writeStdin');
  assert.deepEqual(action.permissionDetails.map(scope => scope.access), ['network', 'read', 'write', 'deny', 'depth']);
  for (const name of ['/older scope', '/build', '[project_roots]/src', '**/.env']) assert.ok(action.permissionSummary.includes(name));
  const request = await ask({ permissions }, 'permissions');
  assert.deepEqual(request.permissionDetails, action.permissionDetails);
  assert.equal((await answer('acceptForSession', request.requestKey)).status, 200);
  assert.deepEqual(replies[0], { id: 71, result: { permissions, scope: 'session' } });
  const receipt = (await get('threads/review')).turns[0].items.find(item => item.id === request.receiptId);
  assert.equal(receipt.command.split(request.permissionSummary).length, 2);
  const denial = await ask({ permissions, availableDecisions: ['decline', 'cancel'] }, 'permissions');
  await assert.rejects(answer('cancel', denial.requestKey), { status: 422 });
  assert.equal((await answer('decline', denial.requestKey)).status, 200);
  assert.deepEqual(replies[1], { id: 71, result: { permissions: {}, scope: 'turn' } });
  for (const unknown of [{ futureScope: true }, { fileSystem: { entries: [{ access: 'other' }] } }]) {
    const unsupported = await ask({ permissions: unknown }, 'permissions');
    assert.deepEqual(unsupported.availableDecisions, ['decline']);
    await assert.rejects(answer('accept', unsupported.requestKey), { status: 422 });
    assert.equal((await answer('decline', unsupported.requestKey)).status, 200);
  }
  assert.equal(replies.length, 4);
});

test('reused approval IDs keep distinct masked receipts, even after a journal failure', async t => {
  const { get, ask, answer } = await approvalPeer(t);
  const journal = path.join(root, 'approval-history.json');
  const failures = [];
  t.mock.method(console, 'error', (...args) => failures.push(args));
  const write = fs.writeFile;
  let failed = false;
  t.mock.method(fs, 'writeFile', (name, ...args) => {
    if (!failed && name.startsWith(journal)) {
      failed = true;
      return Promise.reject(new Error('test journal failure'));
    }
    return write(name, ...args);
  });
  const ids = [];
  for (const name of ['first', 'second']) {
    const command = 'AUTH_TOKEN="fake value" npm run ' + name;
    const pending = await ask({ command });
    assert.equal(pending.command, command);
    assert.doesNotMatch(pending.redactedCommand, /fake value/);
    ids.push(pending.receiptId);
    assert.equal((await answer('accept', pending.requestKey)).status, 200);
  }
  assert.equal(failures.length, 1);
  assert.notEqual(ids[0], ids[1]);
  const { turns } = await get('threads/review');
  assert.deepEqual(turns[0].items.filter(item => ids.includes(item.id)).map(item => item.id), ids);
  const stored = await fs.readFile(journal, 'utf8');
  assert.doesNotMatch(stored, /fake value/);
  for (const id of ids) assert.ok(stored.includes(id));
  if (process.platform !== 'win32') assert.equal((await fs.stat(journal)).mode & 0o077, 0);
});

test('split UTF-8 request bytes survive and oversized or malformed bodies never reach Codex', async t => {
  let peer, accepted;
  t.mock.method(CodexClient.prototype, 'listModels', async function() { peer = this; return { data: [] }; });
  t.mock.method(CodexClient.prototype, 'respondServerRequest', (id, result) => { accepted = result; });
  await handle(req, response(), new URL('http://localhost/api/models'));
  peer.emit('serverRequest', { id: 17, method: 'item/tool/requestUserInput', params: { questions: [{ id: 'a' }] } });
  const path = 'inputs/17/respond';
  await assert.rejects(postChunks(path, ['中'.repeat(400000)]), { status: 413 });
  await assert.rejects(postChunks(path, [Buffer.from([255])]), { status: 400 });
  assert.equal(accepted, undefined);
  const pending = response();
  await handle(req, pending, new URL('http://localhost/api/inputs'));
  const { requestKey } = JSON.parse(pending.chunks.join('')).data.find(input => input.id === '17');
  const body = { answers: { a: { answers: ['你好🙂'] } } };
  const bytes = Buffer.from(JSON.stringify({ ...body, requestKey }));
  const cut = bytes.indexOf(Buffer.from('好')) + 1;
  await postChunks(path, [bytes.subarray(0, cut), bytes.subarray(cut)]);
  assert.deepEqual(accepted, body);
});

test('real GET negotiates gzip and mobile prefixes without breaking legacy JSON', async t => {
  const http = await import('node:http');
  const { gunzipSync } = await import('node:zlib');
  t.mock.method(CodexClient.prototype, 'request', async () => ({ thread }));
  const server = http.createServer((request, res) => handle(request, res, new URL(request.url, 'http://localhost')));
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  t.after(() => new Promise(resolve => server.close(resolve)));
  const get = (encoding, extra = '') => new Promise((resolve, reject) => {
    http.get({ hostname: '127.0.0.1', port: server.address().port,
      path: '/api/threads/example?limit=12&view=compact' + extra,
      headers: { ...req.headers, 'accept-encoding': encoding } }, response => {
      const chunks = [];
      response.on('data', chunk => chunks.push(chunk));
      response.on('error', reject);
      response.on('end', () => {
        const raw = Buffer.concat(chunks);
        const compressed = response.headers['content-encoding'] === 'gzip';
        resolve({ headers: response.headers, bytes: raw.length, body: JSON.parse(compressed ? gunzipSync(raw) : raw) });
      });
    }).on('error', reject);
  });
  const plain = await get('br, gzip;q=0.000');
  assert.equal(plain.headers['content-encoding'], undefined);
  assert.equal(plain.headers.vary, 'Accept-Encoding');
  const compressed = await get('br, gzip;q=0.8', '&sync=1');
  assert.equal(compressed.headers['content-encoding'], 'gzip');
  assert.ok(compressed.bytes < plain.bytes);
  const { syncToken, ...detail } = compressed.body;
  assert.ok(syncToken);
  assert.deepEqual(detail, plain.body);
  const update = await get('gzip', '&sync=1&base=' + syncToken);
  assert.equal(update.body.baseToken, syncToken);
  assert.equal(Object.keys(update.body.retained).length, 12);
  assert.ok(update.body.turns.every(turn => turn.items.length === 0 && turn.processItemCount === 1));
});

test('hidden agent items cannot leak via subsequent events, replay, or older snapshots', async t => {
  let peer;
  t.mock.method(CodexClient.prototype, 'listModels', async function() { peer = this; return { data: [] }; });
  t.mock.method(CodexClient.prototype, 'request', async method => method === 'thread/list' ? { data: [] } : { thread });
  await handle(req, response(), new URL('http://localhost/api/models'));
  const threadId = 'visibility';
  const emit = (method, extra) => peer.emit('notification', { method, params: { threadId, turnId: 'a', ...extra } });
  const streamURL = new URL('http://localhost/api/threads/visibility/stream?view=mobile');
  const mobile = response(), legacy = response(), replay = response();
  const item = { id: 'x', type: 'agentMessage', text: 'HIDDEN_BODY' };
  const hidden = { ...item, moderation: { display: { mode: 'hide' } } };
  try {
    emit('item/agentMessage/delta', { itemId: 'x', delta: 'EARLIER_PREFIX' });
    emit('item/agentMessage/delta', { itemId: 'y', delta: 'VISIBLE_REPLY' });
    await handle(req, mobile, streamURL);
    await handle(req, legacy, new URL('http://localhost/api/threads/visibility/stream'));
    for (const stream of [mobile, legacy]) stream.chunks.length = 0;
    emit('item/completed', { item: hidden });
    emit('item/agentMessage/delta', { itemId: 'x', delta: 'HIDDEN_SUFFIX' });
    emit('item/completed', { item });
    emit('turn/moderationMetadata', { metadata: { text: 'OPAQUE_METADATA' } });
    emit('turn/completed', { turn: { id: 'a', items: [item, { ...hidden, id: 'z' }] } });
    await handle(req, replay, new URL('http://localhost/api/threads/visibility/stream'));
    for (const stream of [mobile, legacy, replay]) {
      const text = stream.chunks.join('');
      assert.match(text, /item\/removed/);
      assert.doesNotMatch(text, /HIDDEN_|EARLIER_PREFIX|OPAQUE_METADATA/);
    }
    assert.match(replay.chunks.join(''), /VISIBLE_REPLY/);
  } finally {
    for (const stream of [mobile, legacy, replay]) stream.emit('close');
  }
});
