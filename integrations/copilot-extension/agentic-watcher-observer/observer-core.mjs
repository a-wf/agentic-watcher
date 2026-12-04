// Agentic Watcher native observer — pure, dependency-free core.
//
// Normalizes Copilot CLI session events (as delivered in memory by the
// CLI-injected `@microsoft/copilot-sdk` to `session.on`) into the bounded
// feed document Agentic Watcher reads
// (`macos/CopilotAgentsMonitoring/Sources/CAMCore/Pets/PetNativeFeed.swift`).
//
// Privacy: the SDK hands this process full event payloads in memory. This
// module reads only the allowlisted fields below (`READ_FIELDS`), keeps raw
// request/tool-call IDs in memory only for exact joins, and produces only
// fixed enums, booleans, integer epoch milliseconds, 128-bit SHA-256
// digests and (usage document only) bounded unsigned token counts. No prompt, message,
// question text or schema, answer, command, argument, result, code, file
// path, name, model/provider, cost, raw ID (including `apiCallId`) or
// payload is ever written.
//
// Two documents per observer: the activity document (`document()`, format
// `agentic-watcher-native-feed` version 1, byte-for-byte the schema every
// Agentic Watcher version reads) and a separate, optional usage document
// (`usageDocument()`, format `agentic-watcher-native-usage`, its own file).
// Older apps never look at the usage file, so they keep their activity;
// newer apps read it only for a writer whose activity document they
// accepted, and a bad usage file never affects activity.
//
// No I/O here (unit-testable with plain `node --test`); `extension.mjs`
// joins the session and writes the documents.

import { createHash } from 'node:crypto';

export const FORMAT = 'agentic-watcher-native-feed';
export const VERSION = 1;
/** The separate partial usage preview document (`usage-<writer>.json`). */
export const USAGE_FORMAT = 'agentic-watcher-native-usage';
export const USAGE_VERSION = 1;
export const DIGEST_DOMAIN = 'agentic-watcher-native-v1';
export const MAX_CHILDREN = 32;
export const MAX_PENDING_INPUT = 16;
export const MAX_ASK_CALLS = 32;
/** Marks older than this are omitted (the app refuses marks older than 30 days). */
export const MAX_MARK_AGE_MS = 25 * 86_400_000;
/** Most `assistant.usage` calls counted per connection (then dropped). */
export const MAX_USAGE_CALLS = 1_000_000;
/** Largest per-call token value accepted (else that value is unknown). */
export const MAX_CALL_TOKENS = 1_000_000_000;
/** Largest running sum per token field (a call that would exceed it is dropped). */
export const MAX_TOTAL_TOKENS = 1_000_000_000_000;
/** Largest context-window value accepted (`session.usage_info`). */
export const MAX_CONTEXT_TOKENS = 1_000_000_000;
/**
 * Usage events dated earlier than the connection by more than this are not
 * counted (they precede the observation window).
 */
export const CONNECT_SKEW_MS = 5_000;
/**
 * Usage events dated later than the observer's clock by more than this are
 * implausible (same bound as the app's future skew) and never counted.
 */
export const MAX_FUTURE_SKEW_MS = 120_000;
/**
 * Fixed capacity of the counted-event identity set (memory only, 64-bit
 * digests, never evicted). Once it is full no further call can be proven
 * unique, so no further call is counted (each is dropped instead): the
 * preview never counts one event twice. This also bounds `calls`.
 */
export const MAX_USAGE_EVENT_IDS = 8_192;

/** Exact agent names with a pose (same list as `PetAgentRole.exactNames`). */
const ROLE_BY_NAME = new Map([
  ['reviewer', 'review'],
  ['test-reviewer', 'review'],
  ['tester', 'plan_test'],
  ['planner', 'plan_test'],
]);

/** The only event types handled; every other event is ignored unread. */
/** Events that feed only the usage preview (never activity). */
export const USAGE_TYPES = new Set(['assistant.usage', 'session.usage_info']);

export const HANDLED_TYPES = new Set([
  'session.start', 'session.resume', 'session.shutdown',
  'assistant.turn_start', 'tool.execution_start', 'tool.execution_complete',
  'subagent.started', 'subagent.completed', 'subagent.failed',
  'assistant.idle', 'session.idle',
  'elicitation.requested', 'elicitation.completed', 'human_response.recorded',
  'assistant.usage', 'session.usage_info',
]);
// `assistant.turn_end` is deliberately not handled: it ends one model turn,
// not the foreground loop, and is never idle or success. Permission events
// are not handled: `permission.requested` can precede automatic approval or
// hooks, so it is no proof that a person is being asked.

/**
 * The only `data` fields ever read, per event type. Message, question text,
 * requested schema, URL, content, response, arguments and results are
 * never read.
 */
export const READ_FIELDS = Object.freeze({
  'subagent.started': Object.freeze(['toolCallId', 'agentName']),
  'tool.execution_start': Object.freeze(['toolName', 'toolCallId']),
  'tool.execution_complete': Object.freeze(['toolCallId']),
  'assistant.idle': Object.freeze(['aborted']),
  'session.idle': Object.freeze(['aborted']),
  'elicitation.requested': Object.freeze(['requestId', 'toolCallId', 'mode', 'elicitationSource']),
  'elicitation.completed': Object.freeze(['requestId']),
  'human_response.recorded': Object.freeze(['requestId']),
  // Numeric token counts only: never `model`, `apiCallId`, `cost`,
  // `copilotUsage`, quota snapshots or any other field.
  'assistant.usage': Object.freeze([
    'inputTokens', 'outputTokens', 'cacheReadTokens', 'cacheWriteTokens', 'reasoningTokens',
  ]),
  'session.usage_info': Object.freeze(['currentTokens', 'tokenLimit']),
});

/** Document key → `assistant.usage` field (input includes cache; reasoning is part of output). */
const USAGE_FIELDS = Object.freeze([
  ['input', 'inputTokens'],
  ['output', 'outputTokens'],
  ['cacheRead', 'cacheReadTokens'],
  ['cacheWrite', 'cacheWriteTokens'],
  ['reasoning', 'reasoningTokens'],
]);

/** First 16 bytes of SHA-256 over the NUL-joined UTF-8 parts, lowercase hex. */
export function digest(parts) {
  const hash = createHash('sha256');
  parts.forEach((part, index) => {
    if (index > 0) hash.update(Buffer.from([0]));
    hash.update(Buffer.from(String(part), 'utf8'));
  });
  return hash.digest('hex').slice(0, 32);
}

/**
 * Canonical identity of a `session-state` directory from a BigInt `lstat`
 * (`{ bigint: true }`): unsigned 32-bit device and inode.
 */
export function homeIdentity(stat) {
  return `${BigInt.asUintN(32, BigInt(stat.dev))}:${BigInt(stat.ino)}`;
}

export function homeDigest(identity) {
  return digest([DIGEST_DOMAIN, 'home', identity]);
}

export function sessionDigest(identity, sessionId) {
  return digest([DIGEST_DOMAIN, 'session', identity, sessionId]);
}

/**
 * The collector's existing per-session agent digest
 * (`SessionEventAdapter.agentDigest`): session \0 "agent" \0 agentId.
 */
export function agentDigest(sessionId, agentId) {
  return digest([sessionId, 'agent', agentId]);
}

/**
 * A well-formed identifier (like `JSONFields.identifier`): a non-empty
 * string of at most 256 UTF-8 bytes without control characters.
 */
export function isIdentifier(value) {
  if (typeof value !== 'string' || value.length === 0) return false;
  if (Buffer.byteLength(value, 'utf8') > 256) return false;
  // eslint-disable-next-line no-control-regex
  return !/[\u0000-\u001f\u007f]/.test(value);
}

export function classifyRole(agentName) {
  if (typeof agentName !== 'string' || agentName.length > 64) return 'other';
  return ROLE_BY_NAME.get(agentName) ?? 'other';
}

/** ISO timestamp → integer epoch ms (null when absent or malformed). */
function parseTime(value) {
  if (typeof value !== 'string' || value.length > 64) return null;
  const ms = Date.parse(value);
  return Number.isFinite(ms) ? Math.trunc(ms) : null;
}

function later(a, b) {
  if (a === null) return b;
  if (b === null) return a;
  return Math.max(a, b);
}

/** An unsigned safe integer within `max`, else null (unknown, never zero). */
function count(value, max) {
  return Number.isSafeInteger(value) && value >= 0 && value <= max ? value : null;
}

/**
 * Partial, memory-only usage preview for one connection: cumulative sums of
 * the `assistant.usage` calls this observer saw since it connected, and the
 * latest root `session.usage_info` context window. Events before the
 * connection or while it was not listening are never seen, so the preview
 * is never complete; it is not billing and never a cost.
 * - A field is null (unknown) once any counted call lacked a valid value
 *   for it; it is never filled with zero.
 * - A call is *dropped* (not counted; `dropped` true) when it is undated,
 *   dated implausibly far in the future, unattributable, has no usable
 *   event identity, has no valid token value, or would exceed a bound.
 *   Every counted field therefore covers exactly the same `calls`.
 * - Every counted event's envelope `id` is remembered (memory only, as a
 *   digest, never written or evicted) for the whole connection, so a
 *   repeated delivery of it is ignored: never counted twice, never
 *   "dropped". When that fixed-capacity set (`MAX_USAGE_EVENT_IDS`) is
 *   full, uniqueness of a new event can no longer be established, so every
 *   further new call is dropped (not counted; `dropped` true) until the
 *   observer process ends (a new observer starts a new preview).
 * - A context report dated implausibly far in the future makes the
 *   context unknown without moving the latest-report time.
 * - Subset fields (cache read/write of input, reasoning of output) that
 *   contradict their whole in one call are unknown for that call.
 */
export class UsagePreview {
  /** `connectedAt` null: a disabled preview (counts nothing, publishes nothing). */
  constructor(connectedAt, now = () => Date.now()) {
    this.connectedAt = Number.isSafeInteger(connectedAt) ? connectedAt : null;
    this.now = now;
    /** digests of every counted event identity (memory only; fixed capacity, never evicted) */
    this.seen = new Set();
    this.calls = 0;
    this.dropped = false;
    /** document key → running sum, or null once unknown */
    this.sums = Object.fromEntries(USAGE_FIELDS.map(([key]) => [key, 0]));
    /** { current, limit, at } or null (none yet, or the latest was malformed) */
    this.context = null;
    this.contextAt = null;
  }

  inWindow(at) {
    return this.connectedAt === null || at >= this.connectedAt - CONNECT_SKEW_MS;
  }

  /** Dated implausibly far ahead of this process's clock. */
  inFuture(at) {
    const now = this.now();
    return !Number.isFinite(now) || at > now + MAX_FUTURE_SKEW_MS;
  }

  /**
   * One `assistant.usage` (`values`: allowlisted raw fields; `eventId`: the
   * envelope `id`, digested at once and never written); returns whether
   * the preview changed.
   */
  noteCall(at, attributable, values, eventId) {
    if (this.connectedAt === null) return false;
    if (at !== null && !this.inWindow(at)) return false;
    if (at === null || this.inFuture(at) || !attributable || !isIdentifier(eventId)) return this.drop();
    // 64 bits suffice: a collision can only make a distinct call look like
    // a repeat (an undercount), never count one call twice.
    const identity = digest([DIGEST_DOMAIN, 'usage-event', eventId]).slice(0, 16);
    // A repeated delivery of a counted event changes nothing.
    if (this.seen.has(identity)) return false;
    // Full identity set: a new call can no longer be proven unique.
    if (this.seen.size >= MAX_USAGE_EVENT_IDS || this.calls >= MAX_USAGE_CALLS) return this.drop();
    const call = {};
    for (const [key, raw] of USAGE_FIELDS) call[key] = count(values[raw], MAX_CALL_TOKENS);
    if (USAGE_FIELDS.every(([key]) => call[key] === null)) return this.drop();
    if (call.input !== null && (call.cacheRead ?? 0) + (call.cacheWrite ?? 0) > call.input) {
      call.cacheRead = null;
      call.cacheWrite = null;
    }
    if (call.output !== null && call.reasoning !== null && call.reasoning > call.output) call.reasoning = null;
    for (const [key] of USAGE_FIELDS) {
      const sum = this.sums[key];
      if (sum !== null && call[key] !== null && sum + call[key] > MAX_TOTAL_TOKENS) return this.drop();
    }
    for (const [key] of USAGE_FIELDS) {
      const sum = this.sums[key];
      this.sums[key] = sum === null || call[key] === null ? null : sum + call[key];
    }
    this.calls += 1;
    this.seen.add(identity);
    return true;
  }

  drop() {
    const changed = !this.dropped;
    this.dropped = true;
    return changed;
  }

  /** One root `session.usage_info`; the latest report wins (malformed → unknown). */
  noteContext(at, current, limit) {
    if (this.connectedAt === null) return false;
    if (at !== null && !this.inWindow(at)) return false;
    if (at !== null && this.inFuture(at)) {
      // Implausible time: the current size is unknown, and the time must
      // not hold back later valid reports.
      const changed = this.context !== null;
      this.context = null;
      return changed;
    }
    if (at !== null && this.contextAt !== null && at < this.contextAt) return false;
    const valid = at !== null
      ? { current: count(current, MAX_CONTEXT_TOKENS), limit: count(limit, MAX_CONTEXT_TOKENS), at }
      : null;
    const next = valid !== null && valid.current !== null && valid.limit !== null && valid.limit > 0 ? valid : null;
    if (at !== null) this.contextAt = at;
    const changed = JSON.stringify(next) !== JSON.stringify(this.context);
    this.context = next;
    return changed;
  }

  /** The bounded `usage` document value (null: no preview for this connection). */
  document(floor, heartbeatAt) {
    if (this.connectedAt === null || this.connectedAt < floor || this.connectedAt > heartbeatAt) return null;
    const known = this.calls > 0;
    const value = {
      since: this.connectedAt,
      calls: this.calls,
      dropped: this.dropped,
    };
    for (const [key] of USAGE_FIELDS) value[key] = known ? this.sums[key] : null;
    const context = this.context !== null && this.context.at >= floor ? this.context : null;
    value.context = context === null ? null : { current: context.current, limit: context.limit, at: context.at };
    return value;
  }
}

/**
 * Reads one allowlisted `data` field. Throws on a field outside the list,
 * so a future edit cannot silently widen what is read.
 */
function field(type, data, key) {
  if (!READ_FIELDS[type]?.includes(key)) throw new Error('field not allowlisted');
  return data[key];
}

/** Memory-only observer state for one joined session. */
export class ObserverState {
  /**
   * @param connectedAt integer epoch ms when the observer joined (the start
   *   of the usage preview window); without it no usage preview is kept.
   * @param now this process's clock (implausible future usage times).
   */
  constructor(sessionId, { connectedAt = null, now = () => Date.now() } = {}) {
    if (!isIdentifier(sessionId)) throw new Error('invalid session');
    this.sessionId = sessionId;
    this.clock = now;
    this.usage = new UsagePreview(connectedAt, now);
    this.root = { opening: null, work: null, idle: null, sessionIdle: null, shutdown: null, idleAborted: false };
    this.latestIdle = null;
    /** agent digest → { role, work, end } (least recently updated first) */
    this.children = new Map();
    /**
     * actor-scoped ask_user call key → { agent } (memory only, bounded).
     * Keys pair the event's own attribution (root, or that exact sub-agent)
     * with the raw ID, so the same raw ID from another actor never matches.
     */
    this.askCalls = new Map();
    /** actor-scoped request key → { since, call, agent } (memory only, bounded) */
    this.pending = new Map();
    /** A working actor was evicted (actor list incomplete until session idle). */
    this.childOverflow = false;
    /** An open question was not recorded (unknown until a lifecycle reset). */
    this.inputOverflow = false;
  }

  /** Applies one SDK event; returns whether the document changed. */
  observe(event) {
    if (event === null || typeof event !== 'object') return false;
    const type = event.type;
    if (typeof type !== 'string' || !HANDLED_TYPES.has(type)) return false;
    const attribution = event.agentId;
    const isRoot = attribution === undefined || attribution === null;
    if (type === 'assistant.usage' || type === 'session.usage_info') {
      return this.observeUsage(type, event, isRoot || isIdentifier(attribution), isRoot);
    }
    if (!isRoot && !isIdentifier(attribution)) return false;
    const agent = isRoot ? null : agentDigest(this.sessionId, attribution);
    // Exact provenance for joins: this session (one state per joined
    // session), this actor (root or the exact sub-agent) and the raw ID.
    const scoped = (id) => `${agent ?? 'root'}\u0000${id}`;
    const at = parseTime(event.timestamp);
    const data = event.data !== null && typeof event.data === 'object' ? event.data : {};
    switch (type) {
      case 'session.start':
      case 'session.resume':
        if (!isRoot || at === null) return false;
        this.root.opening = later(this.root.opening, at);
        // Explicit lifecycle reset: request context is abandoned (never
        // reported as answered).
        this.clearInput(undefined);
        this.inputOverflow = false;
        return true;
      case 'session.shutdown':
        if (!isRoot || at === null) return false;
        this.root.shutdown = later(this.root.shutdown, at);
        // Explicit termination: request context is abandoned (never
        // reported as answered).
        this.clearInput(undefined);
        this.inputOverflow = false;
        return true;
      case 'assistant.turn_start':
      case 'tool.execution_start':
      case 'subagent.started': {
        if (at === null) return false;
        if (type === 'tool.execution_start') {
          const callId = field(type, data, 'toolCallId');
          if (field(type, data, 'toolName') === 'ask_user' && isIdentifier(callId)) {
            const key = scoped(callId);
            this.askCalls.delete(key);
            this.askCalls.set(key, { agent });
            while (this.askCalls.size > MAX_ASK_CALLS) this.askCalls.delete(this.askCalls.keys().next().value);
          }
        }
        if (isRoot) {
          this.root.work = later(this.root.work, at);
        } else {
          const role = type === 'subagent.started' && isIdentifier(field(type, data, 'toolCallId'))
            ? classifyRole(field(type, data, 'agentName')) : null;
          this.mergeChild(agent, { role, work: at, end: null });
        }
        return true;
      }
      case 'subagent.completed':
      case 'subagent.failed':
        // Ends that sub-agent only (never a success claim); that exact
        // actor's own open questions are abandoned with it (never as
        // answered); nobody else's.
        if (isRoot || at === null) return false;
        this.mergeChild(agent, { role: null, work: null, end: at });
        this.clearInput(agent);
        return true;
      case 'assistant.idle':
        // Foreground idle: root only; never ends sub-agents or other sessions.
        if (!isRoot || at === null) return false;
        this.root.idle = later(this.root.idle, at);
        this.noteIdle(at, field(type, data, 'aborted') === true);
        // Idle is not a request resolution: open questions stay pending
        // until their exact same-actor completion/response or ask call end.
        return true;
      case 'session.idle':
        // Whole-session quiescence: every actor of this session.
        if (!isRoot || at === null) return false;
        this.root.sessionIdle = later(this.root.sessionIdle, at);
        this.noteIdle(at, field(type, data, 'aborted') === true);
        // Not a request resolution either (see assistant.idle). Every actor
        // is quiet now, so the actor list is complete again.
        this.childOverflow = false;
        return true;
      case 'elicitation.requested': {
        // Agent-initiated only (an MCP server's request names its source).
        if (field(type, data, 'elicitationSource') !== undefined) return false;
        const mode = field(type, data, 'mode');
        if (mode !== undefined && mode !== 'form') return false;
        const requestId = field(type, data, 'requestId');
        const callId = field(type, data, 'toolCallId');
        if (!isIdentifier(requestId) || !isIdentifier(callId) || at === null) return false;
        // Exact join with an ask_user call the same actor was seen starting.
        const callKey = scoped(callId);
        if (!this.askCalls.has(callKey)) return false;
        const requestKey = scoped(requestId);
        if (!this.pending.has(requestKey) && this.pending.size >= MAX_PENDING_INPUT) {
          this.inputOverflow = true;
          return true;
        }
        this.pending.set(requestKey, { since: at, call: callKey, agent });
        return true;
      }
      case 'elicitation.completed':
      case 'human_response.recorded': {
        // Exact closure by the same actor only (never a claim that a person
        // answered): another actor's identical raw ID closes nothing.
        const requestId = field(type, data, 'requestId');
        if (!isIdentifier(requestId)) return false;
        return this.pending.delete(scoped(requestId));
      }
      case 'tool.execution_complete': {
        const callId = field(type, data, 'toolCallId');
        if (!isIdentifier(callId)) return false;
        // Only the same actor's own call ends its question.
        const callKey = scoped(callId);
        this.askCalls.delete(callKey);
        let changed = false;
        for (const [requestId, entry] of this.pending) {
          if (entry.call === callKey) {
            this.pending.delete(requestId);
            changed = true;
          }
        }
        return changed;
      }
      default:
        return false;
    }
  }

  /**
   * Usage metadata only (never lifecycle, input or actor state). Sub-agent
   * calls count like root calls (the preview may include them); only the
   * root's context window is kept.
   */
  observeUsage(type, event, attributable, isRoot) {
    const at = parseTime(event.timestamp);
    const data = event.data !== null && typeof event.data === 'object' ? event.data : {};
    if (type === 'assistant.usage') {
      const values = {};
      for (const key of READ_FIELDS[type]) values[key] = field(type, data, key);
      // The envelope `id` is used only for repeat detection (digested at
      // once; never written).
      return this.usage.noteCall(at, attributable, values, event.id);
    }
    if (!isRoot) return false;
    return this.usage.noteContext(at, field(type, data, 'currentTokens'), field(type, data, 'tokenLimit'));
  }

  /**
   * Disables the usage preview for the rest of this observer process (the
   * root it belongs to could no longer be established): everything
   * accumulated is discarded, nothing is counted or published again (no
   * usage document). Activity is unaffected. Idempotent; returns whether
   * the preview was enabled before.
   */
  disableUsage() {
    const wasEnabled = this.usage.connectedAt !== null;
    this.usage = new UsagePreview(null, this.clock);
    return wasEnabled;
  }

  noteIdle(at, aborted) {
    if (this.latestIdle === null || at >= this.latestIdle) {
      this.latestIdle = at;
      this.root.idleAborted = aborted;
    }
  }

  /**
   * Abandons open questions on explicit lifecycle termination/reset only
   * (never as answered): an actor digest → that sub-agent's own,
   * `undefined` → every actor's. Never called for idle.
   */
  clearInput(agent) {
    for (const [requestId, entry] of this.pending) {
      if (agent === undefined || entry.agent === agent) this.pending.delete(requestId);
    }
    for (const [callId, entry] of this.askCalls) {
      if (agent === undefined || entry.agent === agent) this.askCalls.delete(callId);
    }
  }

  mergeChild(agent, marks) {
    const existing = this.children.get(agent) ?? { role: 'other', work: null, end: null };
    if (marks.role !== null && marks.role !== 'other') existing.role = marks.role;
    existing.work = later(existing.work, marks.work);
    existing.end = later(existing.end, marks.end);
    this.children.delete(agent);
    this.children.set(agent, existing);
    if (this.children.size <= MAX_CHILDREN) return;
    // Evict the least recently updated ended actor; evicting a working one
    // would lose state, so the document is then marked overflowed (the app
    // falls back to session logs until the session goes idle).
    const quiet = later(this.root.opening, this.root.sessionIdle) ?? -Infinity;
    let victim = null;
    for (const [key, child] of this.children) {
      const working = child.work !== null && child.work > Math.max(quiet, child.end ?? -Infinity);
      if (!working) {
        victim = key;
        break;
      }
    }
    if (victim === null) {
      victim = this.children.keys().next().value;
      this.childOverflow = true;
    }
    this.children.delete(victim);
  }

  /**
   * The separate usage document (schema: `PetNativeFeed.swift`), or null
   * when this connection has no preview (then no usage file is kept). It
   * repeats the activity document's writer, generation, home and session
   * so the app joins the two exactly; it carries no activity.
   */
  usageDocument({ writer, generation, seq, heartbeatAt, home, session }) {
    const usage = this.usage.document(heartbeatAt - MAX_MARK_AGE_MS, heartbeatAt);
    if (usage === null) return null;
    return { format: USAGE_FORMAT, version: USAGE_VERSION, writer, generation, seq, heartbeatAt, home, session, usage };
  }

  /** The activity document (schema: `PetNativeFeed.swift`; unchanged version 1). */
  document({ writer, generation, seq, heartbeatAt, connected, home, session }) {
    const floor = heartbeatAt - MAX_MARK_AGE_MS;
    const mark = (value) => (value !== null && value >= floor ? value : null);
    const children = [...this.children.entries()]
      .map(([agent, child]) => ({ agent, role: child.role, work: mark(child.work), end: mark(child.end) }))
      .filter((child) => child.work !== null || child.end !== null)
      .sort((a, b) => Math.max(b.work ?? 0, b.end ?? 0) - Math.max(a.work ?? 0, a.end ?? 0))
      .slice(0, MAX_CHILDREN);
    let since = null;
    for (const entry of this.pending.values()) since = since === null ? entry.since : Math.min(since, entry.since);
    since = mark(since);
    const pending = since === null ? 0 : Math.min(this.pending.size, MAX_PENDING_INPUT);
    return {
      format: FORMAT,
      version: VERSION,
      writer,
      generation,
      seq,
      heartbeatAt,
      connected,
      overflow: this.childOverflow || this.inputOverflow,
      home,
      session,
      root: {
        opening: mark(this.root.opening),
        work: mark(this.root.work),
        idle: mark(this.root.idle),
        sessionIdle: mark(this.root.sessionIdle),
        shutdown: mark(this.root.shutdown),
        idleAborted: this.root.idleAborted,
      },
      children,
      input: { pending, since: pending > 0 ? since : null },
    };
  }
}
