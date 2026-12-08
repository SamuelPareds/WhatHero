// ============================================
// Fotos de perfil de los contactos: las reglas puras.
//
// La foto se pide a WhatsApp (`sock.profilePictureUrl`) y se copia a Storage:
// la URL que devuelve WhatsApp está firmada, caduca y no manda CORS (la web no
// la podría pintar). El cableado con Baileys, Storage y Firestore vive en
// contactPhotoService.ts.
//
// Consultar fotos en masa desde un dispositivo vinculado es la firma de un
// scraper, y el bloqueo lo pagaría el número del cliente. Por eso las consultas
// van de una en una, espaciadas y con tope diario (PhotoQueue), y sólo de
// chats que existen.
//
// Ver CLAUDE.md, "🖼️ Fotos de perfil de los contactos".
// ============================================
import { createHash } from 'crypto';

/** Con foto se revisa cada 3 días; sin foto (casi siempre oculta) cada 7. */
export const PHOTO_TTL_WITH_PHOTO_MS = 3 * 24 * 60 * 60_000;
export const PHOTO_TTL_WITHOUT_PHOTO_MS = 7 * 24 * 60 * 60_000;
/** Un aviso de "cambió su foto" no consulta más de una vez cada 10 min por chat. */
export const PHOTO_FORCED_MIN_GAP_MS = 10 * 60_000;
/** Un chat cuya consulta falló (timeout, conexión) espera esto antes de reintentar. */
export const PHOTO_RETRY_BACKOFF_MS = 30 * 60_000;
/** WhatsApp respondió "demasiadas consultas": la sesión entera deja de preguntar. */
export const PHOTO_THROTTLE_PAUSE_MS = 60 * 60_000;

export const PHOTO_QUEUE_LIMITS = {
  /** Más que esto en cola se descarta: la actividad lo vuelve a pedir. */
  maxQueued: 200,
  /** Entre dos consultas a WhatsApp de la misma sesión. */
  minGapMs: 2_000,
  /** Revisiones por sesión y día UTC (cada una es 1 o 2 consultas). */
  dailyCap: 300,
};

export type PhotoErrorKind = 'none' | 'throttled' | 'retry';

/**
 * Qué significa un fallo de `profilePictureUrl`. Baileys lanza un Boom con el
 * código del IQ en `err.data` (su `statusCode` queda en 500):
 *   401 not-authorized / 404 item-not-found → no hay foto visible para nosotros.
 *   429 rate-overlimit                      → pausar la sesión entera.
 *   lo demás (timeout 408, conexión 428…)   → reintentar ese chat más tarde.
 */
export function classifyPhotoError(err: unknown): PhotoErrorKind {
  const e = err as any;
  const code = Number(e?.data);
  if (code === 401 || code === 404) return 'none';
  if (code === 429 || e?.output?.statusCode === 429) return 'throttled';
  return 'retry';
}

export interface PhotoCheckState {
  /** Epoch ms de la última revisión terminada. undefined = nunca. */
  checkedAtMs?: number;
  hasPhoto: boolean;
}

export function needsPhotoCheck(state: PhotoCheckState, now: number, opts: { force?: boolean } = {}): boolean {
  if (state.checkedAtMs == null) return true;
  const age = now - state.checkedAtMs;
  if (opts.force) return age >= PHOTO_FORCED_MIN_GAP_MS;
  return age >= (state.hasPhoto ? PHOTO_TTL_WITH_PHOTO_MS : PHOTO_TTL_WITHOUT_PHOTO_MS);
}

/** Lo que el backend necesita saber de la foto de un chat. */
export interface ChatPhotoFields {
  remoteJid?: string;
  token?: string;
  hash?: string;
  checkedAtMs?: number;
}

/**
 * Lee `profilePhoto` (y el `remoteJid`, con el que se pregunta) del doc de un
 * chat. Lo raro se ignora: cualquier miembro puede escribir campos del chat.
 */
export function photoFieldsFromDoc(data: Record<string, any> | undefined): ChatPhotoFields {
  const photo = data?.profilePhoto;
  const checkedAt = photo?.checkedAt;
  const checkedAtMs = typeof checkedAt?.toMillis === 'function' ? checkedAt.toMillis() : undefined;
  return {
    remoteJid: typeof data?.remoteJid === 'string' && data.remoteJid ? data.remoteJid : undefined,
    token: typeof photo?.token === 'string' && photo.token ? photo.token : undefined,
    hash: typeof photo?.hash === 'string' && photo.hash ? photo.hash : undefined,
    checkedAtMs: Number.isFinite(checkedAtMs) ? checkedAtMs : undefined,
  };
}

/** Huella de los bytes del preview: si no cambió, no se vuelve a subir nada. */
export function photoHash(bytes: Uint8Array): string {
  return createHash('sha256').update(bytes).digest('hex').slice(0, 16);
}

/**
 * Dónde vive la foto de un chat. Dentro de `chats/{chatId}/` a propósito:
 * `/delete-chat` y la eliminación de la sesión la borran sin saber que existe.
 * La app arma la misma ruta (`contact_photo.dart`): si cambia aquí, cambia allá.
 */
export function profilePhotoPaths(root: string, accountId: string, sessionId: string, chatId: string) {
  const dir = `${root}/${accountId}/whatsapp_sessions/${sessionId}/chats/${chatId}/profile/`;
  return { dir, thumb: `${dir}thumb.jpg`, full: `${dir}full.jpg` };
}

/**
 * Un aviso de foto que nos importa: el de un contacto. El `id` de Baileys cae
 * en el `hash` del nodo cuando no trae `from` (messages-recv.js), y los grupos
 * no se guardan.
 */
export function isPhotoEventJid(jid: unknown): jid is string {
  return typeof jid === 'string' && (jid.endsWith('@s.whatsapp.net') || jid.endsWith('@lid'));
}

export interface PhotoJob {
  chatId: string;
  /** Un aviso de "cambió su foto": se salta el TTL (no el mínimo de 10 min). */
  force: boolean;
}

/**
 * La cola de una sesión, con el tiempo inyectado. Sólo decide; el que espera y
 * consulta es el servicio.
 */
export class PhotoQueue {
  private readonly pending = new Map<string, PhotoJob>();
  private lastLookupAt = Number.NEGATIVE_INFINITY;
  private dayKey = '';
  private dayCount = 0;
  pauseUntil = 0;

  constructor(private readonly limits = PHOTO_QUEUE_LIMITS) {}

  get size(): number {
    return this.pending.size;
  }

  /** false si ya estaba (se le suma el `force`) o si la cola está llena. */
  enqueue(chatId: string, force = false): boolean {
    const existing = this.pending.get(chatId);
    if (existing) {
      existing.force = existing.force || force;
      return false;
    }
    if (this.pending.size >= this.limits.maxQueued) return false;
    this.pending.set(chatId, { chatId, force });
    return true;
  }

  take(): PhotoJob | undefined {
    const first = this.pending.values().next();
    if (first.done) return undefined;
    this.pending.delete(first.value.chatId);
    return first.value;
  }

  remove(chatId: string): void {
    this.pending.delete(chatId);
  }

  clear(): void {
    this.pending.clear();
  }

  isPaused(now: number): boolean {
    return now < this.pauseUntil;
  }

  pause(now: number, ms: number): void {
    this.pauseUntil = now + ms;
  }

  /** ¿Queda cupo hoy para empezar otra revisión? */
  hasDailyBudget(now: number): boolean {
    this.rollDay(now);
    return this.dayCount < this.limits.dailyCap;
  }

  /** Cuánto esperar antes de la siguiente consulta a WhatsApp (el ritmo). */
  msUntilNextLookup(now: number): number {
    return Math.max(0, this.lastLookupAt + this.limits.minGapMs - now);
  }

  /**
   * Anota una consulta hecha. `newCheck` = es la primera de una revisión
   * (cuenta contra el tope diario); la del tamaño completo no.
   */
  noteLookup(now: number, opts: { newCheck: boolean }): void {
    this.lastLookupAt = now;
    if (opts.newCheck) {
      this.rollDay(now);
      this.dayCount++;
    }
  }

  private rollDay(now: number): void {
    const key = new Date(now).toISOString().slice(0, 10);
    if (key !== this.dayKey) {
      this.dayKey = key;
      this.dayCount = 0;
    }
  }
}
