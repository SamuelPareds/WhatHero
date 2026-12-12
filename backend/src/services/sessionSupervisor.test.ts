import { test, describe, beforeEach, afterEach, mock } from 'node:test';
import assert from 'node:assert/strict';
import type { SessionData } from '../types';
import {
  initSessionSupervisor,
  armCatchUpWatch,
  noteCatchUpDone,
  clearSessionTimers,
  CATCH_UP_DEADLINE_MS,
} from './sessionSupervisor';

// Vigilante del "socket sordo": un socket abierto que no termina de recibir sus
// pendientes no recibe nada en vivo (incidente del 11-dic-2026, Naya Studio).
describe('armCatchUpWatch', () => {
  const KEY = 'sk-1';
  let sessions: Map<string, SessionData>;
  let warnings: string[];
  let logs: string[];

  const openSession = (generation = 1): SessionData => {
    const session = { generation, isReady: true, sessionId: '5215530532906' } as unknown as SessionData;
    sessions.set(KEY, session);
    return session;
  };

  beforeEach(() => {
    mock.timers.enable({ apis: ['setTimeout'] });
    sessions = new Map();
    initSessionSupervisor({ sessions, db: {} as any, io: {} as any, startSession: async () => undefined });
    warnings = [];
    logs = [];
    mock.method(console, 'warn', (msg: string) => warnings.push(msg));
    mock.method(console, 'log', (msg: string) => logs.push(msg));
  });

  afterEach(() => {
    mock.timers.reset();
    mock.restoreAll();
  });

  test('avisa una vez si a los 2 min no llegaron los pendientes', () => {
    const session = openSession();
    armCatchUpWatch(KEY, session, 1);

    mock.timers.tick(CATCH_UP_DEADLINE_MS - 1);
    assert.equal(warnings.length, 0);

    mock.timers.tick(1);
    assert.equal(warnings.length, 1);
    assert.match(warnings[0], /reteniendo los mensajes en vivo/);

    mock.timers.tick(CATCH_UP_DEADLINE_MS * 5);
    assert.equal(warnings.length, 1);
  });

  test('no avisa si los pendientes llegan a tiempo', () => {
    const session = openSession();
    armCatchUpWatch(KEY, session, 1);
    mock.timers.tick(5_000);
    noteCatchUpDone(KEY, session);

    mock.timers.tick(CATCH_UP_DEADLINE_MS);
    assert.equal(warnings.length, 0);
    assert.equal(logs.length, 0, 'un socket sano no deja log de recuperación');
  });

  test('no arma nada si los pendientes llegaron antes que el open', () => {
    const session = openSession();
    noteCatchUpDone(KEY, session);
    armCatchUpWatch(KEY, session, 1);

    assert.equal(session.catchUpTimer, undefined);
    mock.timers.tick(CATCH_UP_DEADLINE_MS);
    assert.equal(warnings.length, 0);
  });

  test('un socket reemplazado no opina', () => {
    const viejo = openSession(1);
    armCatchUpWatch(KEY, viejo, 1);
    openSession(2); // startSession creó otro socket para la misma llave

    mock.timers.tick(CATCH_UP_DEADLINE_MS);
    assert.equal(warnings.length, 0);
  });

  test('un socket que ya cerró no avisa', () => {
    const session = openSession();
    armCatchUpWatch(KEY, session, 1);
    session.isReady = false;

    mock.timers.tick(CATCH_UP_DEADLINE_MS);
    assert.equal(warnings.length, 0);
  });

  test('tras el aviso, la recuperación queda en el log', () => {
    const session = openSession();
    session.lastConnectedAt = Date.now();
    armCatchUpWatch(KEY, session, 1);
    mock.timers.tick(CATCH_UP_DEADLINE_MS);
    assert.equal(warnings.length, 1);

    noteCatchUpDone(KEY, session);
    assert.equal(logs.length, 1);
    assert.match(logs[0], /vuelve a recibir en vivo/);
  });

  test('clearSessionTimers lo desarma (teardown y retiro)', () => {
    const session = openSession();
    armCatchUpWatch(KEY, session, 1);
    clearSessionTimers(session);

    assert.equal(session.catchUpTimer, undefined);
    mock.timers.tick(CATCH_UP_DEADLINE_MS);
    assert.equal(warnings.length, 0);
  });
});
