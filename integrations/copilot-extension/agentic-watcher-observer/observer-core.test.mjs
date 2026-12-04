import assert from 'node:assert/strict';
import test from 'node:test';
import { ObserverState, UsagePreview, classifyRole } from './observer-core.mjs';

const start = Date.UTC(2026, 0, 1);
const session = 'synthetic-session-canary';
const rawActor = 'synthetic-actor-canary';
const rawCall = 'synthetic-call-canary';
const rawRequest = 'synthetic-request-canary';
const secret = 'SYNTHETIC_IGNORED_PAYLOAD';

function event(type, seconds, data = {}, agentId) {
  return { type, timestamp: new Date(start + seconds * 1000).toISOString(), data, agentId };
}
function modelCall(id, seconds, values, agentId) {
  return { ...event('assistant.usage', seconds, values, agentId), id };
}
function ask(call, seconds = 1, agentId) {
  return event('tool.execution_start', seconds, { toolName: 'ask_user', toolCallId: call }, agentId);
}
function question(request, call, seconds = 2, agentId) {
  return event('elicitation.requested', seconds, { requestId: request, toolCallId: call, mode: 'form' }, agentId);
}
function doc(state, seconds = 50) {
  return state.document({
    writer: '1'.repeat(32), generation: 1, seq: 1, heartbeatAt: start + seconds * 1000,
    connected: true, home: '2'.repeat(32), session: '3'.repeat(32),
  });
}

test('role names are exact and finite; root and child quiet marks are distinct', () => {
  const state = new ObserverState(session);
  for (const [name, role] of [
    ['reviewer', 'review'], ['test-reviewer', 'review'], ['planner', 'plan_test'], ['tester', 'plan_test'],
    ['Reviewer', 'other'], ['reviewer ', 'other'], ['my-tester', 'other'], [undefined, 'other'],
  ]) assert.equal(classifyRole(name), role);
  state.observe(event('assistant.turn_start', 1, { turnId: '0' }));
  state.observe(event('subagent.started', 2, { toolCallId: 'task-1', agentName: 'test-reviewer' }, 'agent-a'));
  state.observe(event('subagent.started', 3, { toolCallId: 'task-2', agentName: 'planner' }, 'agent-b'));
  state.observe(event('subagent.completed', 4, {}, 'agent-a'));
  state.observe(event('assistant.turn_end', 5, { turnId: '0' }));
  assert.equal(doc(state).root.idle, null, 'turn_end is not foreground idle');
  state.observe(event('assistant.turn_start', 6, { turnId: '0' }));
  assert.equal(doc(state).root.work, start + 6000, 'turn IDs can repeat');
  state.observe(event('assistant.idle', 7, { aborted: true }));
  state.observe(event('assistant.idle', 8, {}, 'agent-b'));
  const foreground = doc(state);
  assert.equal(foreground.root.idle, start + 7000);
  assert.equal(foreground.root.idleAborted, true);
  assert.equal(foreground.root.sessionIdle, null);
  assert.equal(foreground.children.find((c) => c.role === 'review').end, start + 4000);
  assert.equal(foreground.children.find((c) => c.role === 'plan_test').end, null);
  state.observe(event('session.idle', 9));
  assert.equal(doc(state).root.sessionIdle, start + 9000);
});

test('only explicit ask_user joins open questions; independent exact closures and no heartbeat timeout', () => {
  const state = new ObserverState(session);
  state.observe(event('permission.requested', 1, { requestId: 'permission-a', resolvedByHook: false }));
  state.observe(question('unknown', 'not-an-ask'));
  state.observe(event('tool.execution_start', 1, { toolName: 'bash', toolCallId: 'bash-a' }));
  state.observe(question('unknown', 'bash-a'));
  assert.equal(doc(state).input.pending, 0);
  state.observe(ask('first'));
  state.observe(ask('second'));
  state.observe(question('q1', 'first'));
  state.observe(question('q2', 'second', 3));
  state.observe(event('elicitation.completed', 4, { requestId: 'no-match' }));
  assert.deepEqual(doc(state, 3600).input, { pending: 2, since: start + 2000 });
  state.observe(event('elicitation.completed', 5, { requestId: 'q1' }));
  assert.deepEqual(doc(state).input, { pending: 1, since: start + 3000 });
  state.observe(event('human_response.recorded', 6, { requestId: 'q2' }));
  assert.deepEqual(doc(state).input, { pending: 0, since: null });
});

test('a same-call foreign actor cannot open an ask', () => {
  const state = new ObserverState(session);
  state.observe(ask('owned-call', 1, 'child-owner'));
  state.observe(question('foreign-open', 'owned-call', 2, 'child-foreign'));
  assert.equal(doc(state).input.pending, 0, 'a different actor supplied the same raw call ID');
});

test('a foreign actor closure does not resolve an exact request owned by another actor', () => {
  const state = new ObserverState(session);
  state.observe(ask('owned-call', 1, 'child-owner'));
  state.observe(question('owned-request', 'owned-call', 2, 'child-owner'));
  assert.equal(doc(state).input.pending, 1);
  state.observe(event('elicitation.completed', 3, { requestId: 'owned-request' }, 'child-foreign'));
  assert.equal(doc(state).input.pending, 1, 'matching a raw request ID is not matching its owner');
  state.observe(event('human_response.recorded', 3, { requestId: 'owned-request' }));
  state.observe(event('tool.execution_complete', 3, { toolCallId: 'owned-call' }, 'child-foreign'));
  assert.equal(doc(state).input.pending, 1, 'missing attribution or foreign tool completion is not the owner');
  state.observe(event('elicitation.completed', 4, { requestId: 'owned-request' }, 'child-owner'));
  assert.equal(doc(state).input.pending, 0);
});

test('foreground and session idle cannot discard pending requests or their established ask calls', () => {
  const state = new ObserverState(session);
  state.observe(ask('root-call'));
  state.observe(question('same-request', 'root-call'));
  state.observe(ask('child-call', 3, 'child-owner'));
  state.observe(event('assistant.idle', 4, { aborted: true }));
  state.observe(event('session.idle', 5));
  assert.deepEqual(doc(state).input, { pending: 1, since: start + 2000 });
  state.observe(question('same-request', 'child-call', 6, 'child-owner'));
  assert.equal(doc(state).input.pending, 2, 'idle did not erase the child’s known call or merge owners');
  state.observe(event('human_response.recorded', 7, { requestId: 'same-request' }));
  assert.deepEqual(doc(state).input, { pending: 1, since: start + 6000 });
  state.observe(event('tool.execution_complete', 8, { toolCallId: 'child-call' }, 'child-owner'));
  assert.deepEqual(doc(state).input, { pending: 0, since: null });
});

test('input overflow cannot be made credible by idle or by ending some known requests', () => {
  const state = new ObserverState(session);
  for (let i = 0; i < 17; i++) {
    state.observe(ask(`input-call-${i}`, i + 1));
    state.observe(question(`input-request-${i}`, `input-call-${i}`, i + 1));
  }
  assert.equal(doc(state).overflow, true);
  state.observe(event('assistant.idle', 20));
  state.observe(event('session.idle', 21));
  state.observe(event('elicitation.completed', 22, { requestId: 'input-request-0' }));
  assert.equal(doc(state).input.pending, 15);
  assert.equal(doc(state).overflow, true, 'unknown omitted input is still unresolved');
  state.observe(event('session.resume', 23));
  assert.equal(doc(state).overflow, false);
  assert.deepEqual(doc(state).input, { pending: 0, since: null });
});

test('ending one child clears only its questions; shutdown clears all without an answer', () => {
  const state = new ObserverState(session);
  for (const owner of [undefined, 'child-a', 'child-b']) {
    state.observe(ask('same-call', 1, owner));
    state.observe(question('same-request', 'same-call', 2, owner));
  }
  state.observe(event('subagent.failed', 3, {}, 'child-a'));
  assert.equal(doc(state).input.pending, 2);
  state.observe(event('session.shutdown', 4));
  assert.deepEqual(doc(state).input, { pending: 0, since: null });
});

test('same IDs in different joined sessions cannot affect the other session', () => {
  const a = new ObserverState('session-a'), b = new ObserverState('session-b');
  for (const state of [a, b]) {
    state.observe(ask(rawCall));
    state.observe(question(rawRequest, rawCall));
  }
  a.observe(event('elicitation.completed', 4, { requestId: rawRequest }));
  assert.equal(doc(a).input.pending, 0);
  assert.equal(doc(b).input.pending, 1);
  a.observe(event('session.idle', 5));
  assert.equal(doc(b).root.sessionIdle, null);
});

test('heartbeats do not renew actor work after scoped idle; only new start records do', () => {
  const a = new ObserverState('session-a'), b = new ObserverState('session-b');
  for (const state of [a, b]) {
    state.observe(event('assistant.turn_start', 1));
    state.observe(event('subagent.started', 2, { toolCallId: rawCall, agentName: 'reviewer' }, rawActor));
  }
  a.observe(event('assistant.idle', 3));
  a.observe(event('session.idle', 4));
  const before = doc(a, 4), heartbeat = doc(a, 185), other = doc(b, 185);
  assert.notEqual(heartbeat.heartbeatAt, before.heartbeatAt);
  assert.deepEqual(heartbeat.root, before.root);
  assert.deepEqual(heartbeat.children, before.children);
  assert.equal(heartbeat.children[0].end, null, 'session idle is a floor, not a child completion');
  assert.equal(other.root.idle, null);
  assert.equal(other.root.sessionIdle, null);
  assert.equal(other.children[0].work, start + 2000);

  a.observe(event('session.resume', 186));
  assert.equal(doc(a, 186).root.work, start + 1000, 'resume is an opening, not fresh work');
  a.observe(event('tool.execution_start', 187, { toolCallId: rawCall }, rawActor));
  const resumed = doc(a, 187);
  assert.equal(resumed.root.work, start + 1000, 'child work must not renew foreground work');
  assert.equal(resumed.children[0].work, start + 187000);
  assert.equal(resumed.children[0].role, 'review');
  assert.deepEqual(doc(b, 187).children, other.children, 'the other session did not resume');
});

test('question and actor memory and emitted metadata are bounded', () => {
  const state = new ObserverState(session);
  for (let i = 0; i < 80; i++) {
    state.observe(event('subagent.started', i + 1, { toolCallId: `task-${i}`, agentName: 'reviewer' }, `agent-${i}`));
    state.observe(ask(`call-${i}`, i + 1));
    state.observe(question(`req-${i}`, `call-${i}`, i + 1));
  }
  const bounded = doc(state, 100);
  assert.equal(bounded.children.length, 32);
  assert.equal(bounded.input.pending, 16);
  assert.equal(bounded.overflow, true, 'unknown after loss, not an apparently complete feed');
  assert.ok(Buffer.byteLength(JSON.stringify(bounded)) <= 16 * 1024);
});

test('throwing payload canaries are never read, and only typed identifiers are hashed on output', () => {
  const guard = (fields) => new Proxy(fields, {
    get(target, key) {
      assert.ok(Object.hasOwn(target, key), `unexpected read of ${String(key)}`);
      return target[key];
    },
    ownKeys() { throw new Error('must not enumerate a payload'); },
  });
  const state = new ObserverState(session);
  state.observe(event('tool.execution_start', 1, guard({ toolName: 'ask_user', toolCallId: rawCall }), rawActor));
  state.observe(event('elicitation.requested', 2, guard({
    elicitationSource: undefined, mode: 'form', requestId: rawRequest, toolCallId: rawCall,
  }), rawActor));
  const text = JSON.stringify(doc(state));
  for (const canary of [session, rawActor, rawCall, rawRequest, secret, 'ask_user']) assert.ok(!text.includes(canary));
  assert.match(doc(state).children[0].agent, /^[a-f0-9]{32}$/);
  state.observe(event('human_response.recorded', 4, guard({ requestId: rawRequest }), rawActor));
  assert.equal(doc(state).input.pending, 0);
});

function usage(state) {
  return state.usageDocument({
    writer: '1'.repeat(32), generation: 1, seq: 1, heartbeatAt: start + 60_000,
    home: '2'.repeat(32), session: '3'.repeat(32),
  })?.usage ?? null;
}

test('model counts cover only this connection; unknown fields never become zero and usage is not activity', () => {
  const state = new ObserverState(session, { connectedAt: start, now: () => start + 5_000 });
  const initialActivity = doc(state);
  const complete = { inputTokens: 100, cacheReadTokens: 25, cacheWriteTokens: 5, outputTokens: 30, reasoningTokens: 10 };
  state.observe(modelCall('prejoin', -6, complete));
  assert.deepEqual(usage(state), {
    since: start, calls: 0, dropped: false, input: null, output: null, cacheRead: null, cacheWrite: null,
    reasoning: null, context: null,
  });
  state.observe(modelCall('root-call', 1, complete));
  assert.equal(usage(state).input, 100, 'input already includes cache');
  assert.equal(usage(state).output, 30, 'output already includes reasoning');

  state.observe(modelCall('child-call', 2, {
    inputTokens: 40, outputTokens: 0, cacheReadTokens: 10, cacheWriteTokens: '2', reasoningTokens: 1,
  }, rawActor));
  const observed = {
    since: start, calls: 2, dropped: false, input: 140, output: 30, cacheRead: 35, cacheWrite: null,
    reasoning: null, context: null,
  };
  assert.deepEqual(usage(state), observed, 'child call counts; bad strings and impossible subsets stay unknown');
  state.observe(modelCall('invalid-values', 3, { inputTokens: -1, outputTokens: 1.5, cacheReadTokens: true }));
  state.observe({ ...modelCall('invalid-time', 4, complete), timestamp: 'invalid' });
  state.observe(modelCall('invalid-actor', 4, complete, { invalid: 'actor' }));
  assert.deepEqual(usage(state), { ...observed, dropped: true });

  state.observe(modelCall('later-call', 5, complete));
  assert.equal(usage(state).calls, 3);
  assert.equal(usage(state).cacheWrite, null, 'a later known call does not repair earlier missing values');
  assert.equal(usage(state).reasoning, null);
  assert.deepEqual(doc(state), initialActivity, 'usage events do not imply work, idle, or completion');
});

test('only latest root context is used and usage code never reads nonnumeric payload fields', () => {
  const state = new ObserverState(session, { connectedAt: start, now: () => start + 5_000 });
  const guard = (fields) => new Proxy(fields, {
    get(target, key) {
      assert.ok(Object.hasOwn(target, key), `unexpected read of ${String(key)}`);
      return target[key];
    },
    ownKeys() { throw new Error('must not enumerate a payload'); },
  });
  state.observe(modelCall('synthetic-private-envelope-id', 1, guard({
    inputTokens: 100, outputTokens: 0, cacheReadTokens: 0, cacheWriteTokens: 0, reasoningTokens: 0,
  }), rawActor));
  const context = (seconds, current, limit, actor) => state.observe(event(
    'session.usage_info', seconds, guard({ currentTokens: current, tokenLimit: limit }), actor,
  ));
  context(2, 300, 1000);
  context(3, 400, 2000);
  context(2, 999, 3000);
  context(4, 999, 3000, rawActor);
  const counts = {
    since: start, calls: 1, dropped: false, input: 100, output: 0, cacheRead: 0, cacheWrite: 0, reasoning: 0,
  };
  assert.deepEqual(usage(state), { ...counts, context: { current: 400, limit: 2000, at: start + 3000 } });
  context(5, 400, 0);
  context(4, 100, 1000);
  assert.deepEqual(usage(state), { ...counts, context: null }, 'invalid latest context clears only the window');
});

test('usage bounds drop whole calls without partially advancing any field', () => {
  const values = {
    inputTokens: 0, outputTokens: 0, cacheReadTokens: 0, cacheWriteTokens: 0, reasoningTokens: 0,
  };
  const bounded = new UsagePreview(start, () => start);
  for (let i = 0; i < 1000; i++) bounded.noteCall(start, true, { ...values, outputTokens: 1_000_000_000 }, `total-${i}`);
  assert.equal(bounded.noteCall(start, true, { ...values, inputTokens: 7, outputTokens: 1 }, 'over-total'), true);
  assert.deepEqual(bounded.document(start, start), {
    since: start, calls: 1000, dropped: true, input: 0, output: 1_000_000_000_000,
    cacheRead: 0, cacheWrite: 0, reasoning: 0, context: null,
  });
});

test('model-call IDs deduplicate and fail closed at capacity without evicting earlier IDs', () => {
  const state = new ObserverState(session, { connectedAt: start, now: () => start });
  const values = { inputTokens: 7, outputTokens: 2 };
  const first = modelCall('bounded-0', 0, values);
  assert.equal(state.observe(first), true);
  assert.equal(state.observe(first), false);
  assert.deepEqual([usage(state).calls, usage(state).input, usage(state).dropped], [1, 7, false]);

  for (let i = 1; i < 8_192; i++) state.observe(modelCall(`bounded-${i}`, 0, values));
  assert.deepEqual([usage(state).calls, usage(state).input, usage(state).dropped], [8_192, 57_344, false]);
  assert.equal(state.observe(first), false, 'a repeated ID at capacity is not considered a loss');
  assert.equal(usage(state).dropped, false);
  assert.equal(state.observe(modelCall('unseen-at-cap', 0, values)), true);
  assert.equal(state.observe(first), false, 'capacity must not evict remembered IDs');
  assert.deepEqual([usage(state).calls, usage(state).input, usage(state).dropped], [8_192, 57_344, true]);
});

test('permanently disabling the preview discards counts and context without touching activity', () => {
  const state = new ObserverState(session, { connectedAt: start, now: () => start });
  const values = { inputTokens: 7, outputTokens: 2 };
  assert.equal(state.observe(event('assistant.usage', 0, values)), true, 'missing envelope ID flags loss');
  assert.deepEqual([usage(state).calls, usage(state).input, usage(state).dropped], [0, null, true]);
  const replay = modelCall('previously-counted', 0, values);
  const context = event('session.usage_info', 0, { currentTokens: 123, tokenLimit: 700 });
  state.observe(replay);
  state.observe(context);
  state.observe(event('assistant.turn_start', 0));
  assert.deepEqual([usage(state).calls, usage(state).input, usage(state).context.current], [1, 7, 123]);
  const before = doc(state);
  assert.equal(state.disableUsage(), true);
  assert.equal(state.disableUsage(), false);
  assert.equal(state.observe(replay), false, 'an equal-timestamp replay cannot enter a new window');
  assert.equal(state.observe(modelCall('new-after-disable', 1, values)), false);
  assert.equal(state.observe(context), false);
  assert.equal(usage(state), null);
  assert.deepEqual(doc(state), before);
  state.observe(event('assistant.idle', 1));
  assert.equal(doc(state).root.idle, start + 1000, 'activity still progresses with the preview off');
});

test('future usage is dropped and a future context report cannot block the next valid report', () => {
  const state = new ObserverState(session, { connectedAt: start, now: () => start });
  state.observe(modelCall('skew-boundary', 120, { inputTokens: 10 }));
  const implausible = modelCall('future', 120.001, { inputTokens: 99 });
  state.observe(implausible);
  assert.deepEqual([usage(state).calls, usage(state).input, usage(state).dropped], [1, 10, true]);
  state.observe(modelCall('future', 2, { inputTokens: 20 }));
  assert.deepEqual([usage(state).calls, usage(state).input], [2, 30], 'a refused event did not reserve the ID');

  state.observe(event('session.usage_info', 1, { currentTokens: 300, tokenLimit: 1000 }));
  assert.equal(usage(state).context.current, 300);
  state.observe(event('session.usage_info', 121, { currentTokens: 900, tokenLimit: 1000 }));
  assert.equal(usage(state).context, null);
  state.observe(event('session.usage_info', 2, { currentTokens: 400, tokenLimit: 1000 }));
  assert.deepEqual(usage(state).context, { current: 400, limit: 1000, at: start + 2_000 });
});
