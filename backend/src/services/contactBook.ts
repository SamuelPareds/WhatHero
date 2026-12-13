// ============================================
// Agenda del teléfono (sesiones QR): las reglas puras.
//
// WhatsApp manda la agenda completa UNA vez (al vincular, o cuando la pedimos
// con un snapshot) y después sólo los cambios. Por eso la agenda se guarda en
// disco junto a las llaves (contactBookService.ts) y el `contactName` de cada
// chat es una proyección de ella.
//
// Una entrada conoce el teléfono y/o el LID del contacto, y se guarda bajo las
// dos llaves: casi todos los chats nacen de un `@lid` resuelto a teléfono, y a
// veces la agenda sólo trae uno de los dos.
//
// Ver CLAUDE.md, "📇 Nombres de agenda".
// ============================================
import { isConversationalJid, waNumberCandidates } from '../utils/phone';

export const AGENDA_NAME_MAX = 100;
/** Más cambios que esto de una vez (snapshot, vinculación) se aplican con un barrido. */
export const AGENDA_BULK_THRESHOLD = 50;

export interface AgendaEntry {
  name: string;
  /** Dígitos del teléfono (`5215512345678`). */
  pn?: string;
  /** Dígitos del LID (`25370657083508`). */
  lid?: string;
}

export interface AgendaFile {
  names: Map<string, string>;
  /** Epoch ms del último snapshot completo. Sin él, la agenda puede estar incompleta. */
  snapshotAt?: number;
}

/** El nombre tal como se guarda: sin espacios de más y con tope. `null` si no queda nada. */
export function cleanAgendaName(raw: unknown): string | null {
  if (typeof raw !== 'string') return null;
  const name = raw.replace(/\s+/g, ' ').trim();
  if (!name) return null;
  return name.length > AGENDA_NAME_MAX ? name.slice(0, AGENDA_NAME_MAX).trim() : name;
}

/** `5215512345678:3@s.whatsapp.net` → `5215512345678`. */
function jidUser(jid: string): string {
  return jid.split('@')[0].split(':')[0];
}

function isLidJid(jid: unknown): jid is string {
  return typeof jid === 'string' && jid.endsWith('@lid');
}

function isPnJid(jid: unknown): jid is string {
  return typeof jid === 'string' && jid.endsWith('@s.whatsapp.net');
}

/**
 * Un contacto de Baileys (`contacts.upsert` / `contacts.update`) como entrada de
 * agenda, o `null` si no aporta un nombre de agenda: grupos, difusiones, y las
 * entradas que sólo traen `notify` (nombre de perfil, descartado por producto),
 * `verifiedName` o `imgUrl`.
 *
 * `resolveLid` da el teléfono de un LID si ya se conoce (sin red).
 */
export function parseAgendaContact(
  contact: any,
  resolveLid: (lid: string) => string | undefined,
): AgendaEntry | null {
  if (!contact || typeof contact !== 'object') return null;
  const name = cleanAgendaName(contact.name);
  if (!name) return null;

  const jids = [contact.id, contact.phoneNumber, contact.lid].filter((j): j is string => typeof j === 'string' && !!j);
  if (!jids.length || jids.some((j) => !isConversationalJid(j))) return null;

  const pnJid = [contact.phoneNumber, contact.id].find(isPnJid);
  const lidJid = [contact.lid, contact.id].find(isLidJid);
  const lid = lidJid ? jidUser(lidJid) : undefined;
  const pn = pnJid ? jidUser(pnJid) : lid ? resolveLid(lid) : undefined;
  if (!pn && !lid) return null;

  return { name, ...(pn && { pn }), ...(lid && { lid }) };
}

function entryKeys(entry: AgendaEntry): string[] {
  return [entry.pn, entry.lid].filter((k): k is string => !!k);
}

/**
 * Guarda las entradas en la agenda y devuelve las que cambiaron algo. Una
 * entrada que ya estaba igual no se devuelve: no hay nada que proyectar.
 */
export function applyAgendaEntries(book: Map<string, string>, entries: AgendaEntry[]): AgendaEntry[] {
  const changed: AgendaEntry[] = [];
  for (const entry of entries) {
    const keys = entryKeys(entry);
    if (!keys.length) continue;
    if (keys.every((k) => book.get(k) === entry.name)) continue;
    for (const k of keys) book.set(k, entry.name);
    changed.push(entry);
  }
  return changed;
}

/**
 * El nombre de agenda de un chat. Busca el id del chat, después las llaves
 * extra (el LID de su `remoteJid`) y al final el id hermano 52/521 · 54/549:
 * la agenda y el chat pueden haber guardado formas distintas del mismo número.
 */
export function lookupAgendaName(
  book: Map<string, string>,
  chatId: string,
  extraKeys: Array<string | undefined> = [],
): string | undefined {
  for (const key of [chatId, ...extraKeys]) {
    if (!key) continue;
    const name = book.get(key);
    if (name) return name;
  }
  for (const sibling of waNumberCandidates(chatId).slice(1)) {
    const name = book.get(sibling);
    if (name) return name;
  }
  return undefined;
}

/** Ids de chat donde puede vivir una entrada: su teléfono, el hermano y su LID. */
export function chatIdsForEntry(entry: AgendaEntry): string[] {
  const ids = new Set<string>();
  if (entry.pn) for (const id of waNumberCandidates(entry.pn)) ids.add(id);
  if (entry.lid) ids.add(entry.lid);
  return [...ids];
}

/** El LID de un `remoteJid` guardado en un chat (`…@lid`), o undefined. */
export function lidOfRemoteJid(remoteJid: unknown): string | undefined {
  return isLidJid(remoteJid) ? jidUser(remoteJid) : undefined;
}

export function serializeAgenda(book: Map<string, string>, snapshotAt?: number): string {
  return JSON.stringify({ v: 1, snapshotAt: snapshotAt ?? null, names: Object.fromEntries(book) });
}

/** Lee `contacts.json`. Un archivo ausente, corrupto o de otra versión es una agenda vacía. */
export function parseAgendaFile(raw: string | null | undefined): AgendaFile {
  const empty: AgendaFile = { names: new Map() };
  if (!raw) return empty;
  let data: any;
  try {
    data = JSON.parse(raw);
  } catch {
    return empty;
  }
  if (!data || data.v !== 1 || typeof data.names !== 'object' || data.names === null) return empty;
  const names = new Map<string, string>();
  for (const [key, value] of Object.entries(data.names)) {
    const name = cleanAgendaName(value);
    if (key && name) names.set(key, name);
  }
  const snapshotAt = typeof data.snapshotAt === 'number' && data.snapshotAt > 0 ? data.snapshotAt : undefined;
  return { names, ...(snapshotAt && { snapshotAt }) };
}
