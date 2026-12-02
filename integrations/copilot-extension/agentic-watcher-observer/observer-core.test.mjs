import assert from 'node:assert/strict';
import test from 'node:test';
import { ObserverState, classifyRole } from './observer-core.mjs';

const start = Date.UTC(2026, 0, 1);
const session = 'synthetic-session-canary';
const rawActor = 'synthetic-actor-canary';
const rawCall = 'synthetic-call-canary';
const rawRequest = 'synthetic-request-canary';
const secret = 'SYNTHETIC_IGNORED_PAYLOAD';

function event(type, seconds, data = {}, agentId) {
  return { type, timestamp: new Date(start + seconds * 1000).toISOString(), data, agentId };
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
