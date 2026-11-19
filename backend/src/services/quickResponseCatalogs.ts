// ============================================
// Respuestas rápidas compartidas entre líneas: las reglas puras.
//
// Las líneas que comparten no tienen copias que se mantienen iguales: leen y
// escriben UN catálogo, `{accounts}/{aid}/quick_response_catalogs/{cid}/items`.
// Una línea sin compartir sigue con su `whatsapp_sessions/{sid}/quick_responses`
// de siempre. Lo que pasa de un lado al otro (al compartir y al dejar de
// compartir) se decide aquí; el cableado con Firestore y Storage vive en
// quickResponseCatalogService.ts.
//
// Ver CLAUDE.md, "🔗 Respuestas rápidas compartidas".
// ============================================

/** Una línea puede compartir con hasta 19 más: es un tope de cordura, no de producto. */
export const MAX_CATALOG_SESSIONS = 20;

/**
 * El primer build de la app que lee el catálogo compartido. Una app más vieja
 * ve vacía la lista de una línea que comparte (ver "Apps viejas" en CLAUDE.md).
 * **Se fija con el número de build del release que trae esta función.**
 */
export const MIN_BUILD_SHARED_QUICK_RESPONSES = 23;

/** Un dispositivo que no se ve hace más de esto ya no cuenta como del equipo. */
export const DEVICE_STALE_MS = 60 * 24 * 60 * 60_000;

export const CATALOGS_COLLECTION = 'quick_response_catalogs';

// ---------------------------------------------------------------------------
// Quién se une a qué
// ---------------------------------------------------------------------------

export interface SessionLite {
  id: string;
  exists: boolean;
  deleting: boolean;
  /** `quick_responses_catalog` del doc; null si usa la suya. */
  catalogId: string | null;
}

export type ShareRejection =
  | 'not_found'
  | 'deleting'
  | 'in_other_catalog'
  | 'too_few'
  | 'too_many'
  | 'already_shared';

export type ShareDecision =
  | {
      ok: true;
      /** El catálogo al que se unen; null = se crea uno. */
      catalogId: string | null;
      /** En orden: sus respuestas se copian en este orden. */
      joining: string[];
    }
  | { ok: false; reason: ShareRejection; sessionId?: string };

/**
 * Decide a qué catálogo entra cada línea. `from` es la línea desde la que el
 * owner comparte: si ya comparte, las otras se unen a su catálogo; si no, se
 * crea uno y `from` va primera (sus respuestas quedan arriba).
 *
 * `catalogSize`: cuántas líneas tiene hoy el catálogo de `from` (0 si no tiene).
 */
export function decideShare(from: SessionLite, others: SessionLite[], catalogSize: number): ShareDecision {
  if (!from.exists) return { ok: false, reason: 'not_found', sessionId: from.id };
  if (from.deleting) return { ok: false, reason: 'deleting', sessionId: from.id };

  const seen = new Set([from.id]);
  const joining: string[] = from.catalogId ? [] : [from.id];
  let newOthers = 0;
  for (const s of others) {
    if (seen.has(s.id)) continue;
    seen.add(s.id);
    if (!s.exists) return { ok: false, reason: 'not_found', sessionId: s.id };
    if (s.deleting) return { ok: false, reason: 'deleting', sessionId: s.id };
    if (s.catalogId) {
      // Ya está en este mismo catálogo: no hay nada que hacer con ella.
      if (from.catalogId && s.catalogId === from.catalogId) continue;
      // v1: se sale de uno antes de entrar a otro (juntar dos catálogos ya
      // compartidos es otra conversación con el owner).
      return { ok: false, reason: 'in_other_catalog', sessionId: s.id };
    }
    joining.push(s.id);
    newOthers++;
  }

  if (newOthers === 0) {
    return { ok: false, reason: from.catalogId && others.length > 0 ? 'already_shared' : 'too_few' };
  }
  const size = (from.catalogId ? catalogSize : 0) + joining.length;
  if (size > MAX_CATALOG_SESSIONS) return { ok: false, reason: 'too_many' };
  return { ok: true, catalogId: from.catalogId, joining };
}

// ---------------------------------------------------------------------------
// Juntar sin duplicados
// ---------------------------------------------------------------------------

/**
 * Minúsculas, sin acentos (también la ñ: NFD la parte en n + tilde) y con los
 * espacios colapsados. La misma idea que `foldForSearch` de la app.
 */
export function fold(value: unknown): string {
  return String(value ?? '')
    .normalize('NFD')
    .replace(/[̀-ͯ]/g, '')
    .toLowerCase()
    .replace(/\s+/g, ' ')
    .trim();
}

export type AttachmentKind = 'document' | 'video' | 'image';

const ATTACHMENT_FIELDS: Record<AttachmentKind, string> = {
  document: 'documentUrl',
  video: 'videoUrl',
  image: 'imageUrl',
};

/** Los tres campos de URL que puede tener una respuesta rápida. */
export const ATTACHMENT_URL_FIELDS = ['imageUrl', 'videoUrl', 'documentUrl'] as const;

/**
 * El adjunto que de verdad se envía. Hay docs viejos con dos URLs a la vez: la
 * prioridad es la del backend al enviar (documento > video > imagen), la misma
 * que `attachmentFromDoc` de la app.
 */
export function primaryAttachment(data: Record<string, any>): { kind: AttachmentKind; url: string } | null {
  for (const kind of ['document', 'video', 'image'] as const) {
    const url = data[ATTACHMENT_FIELDS[kind]];
    if (typeof url === 'string' && url.trim() !== '') return { kind, url };
  }
  return null;
}

export interface QuickResponseItem {
  id: string;
  data: Record<string, any>;
  /**
   * Huella del adjunto principal: el md5 de Storage si se pudo leer, y si no la
   * URL tal cual. Dos líneas con la misma foto tienen URLs distintas y el mismo
   * md5; por eso no basta con comparar URLs.
   */
  attachmentFingerprint?: string | null;
}

export function dedupeKey(item: QuickResponseItem): string {
  const attachment = primaryAttachment(item.data);
  return JSON.stringify([
    fold(item.data.title),
    fold(item.data.text),
    attachment?.kind ?? null,
    attachment ? (item.attachmentFingerprint ?? attachment.url) : null,
  ]);
}

export interface JoinSummary {
  sessionId: string;
  /** Las que trae la línea. */
  total: number;
  /** Idénticas a una que ya está: no se copian. */
  duplicates: number;
  /** Mismo título que otra, distinto contenido: se copian y se avisa. */
  sameTitle: number;
}

export interface JoinPlan {
  /** Lo que se crea en el catálogo, ya con su `order`. */
  toCreate: { id: string; data: Record<string, any>; sessionId: string }[];
  perSession: JoinSummary[];
  /** Cuántas quedan en el catálogo al terminar. */
  finalTotal: number;
}

function orderOf(data: Record<string, any>): number {
  return typeof data.order === 'number' && Number.isFinite(data.order) ? data.order : Number.POSITIVE_INFINITY;
}

function createdAtMs(data: Record<string, any>): number {
  const ts = data.createdAt;
  if (ts && typeof ts.toMillis === 'function') return ts.toMillis();
  if (typeof ts === 'number') return ts;
  return 0;
}

/** Como las ve el operador: por `order`, y a igual `order` (hay repetidos) por antigüedad. */
export function sortForCatalog(items: QuickResponseItem[]): QuickResponseItem[] {
  return [...items].sort(
    (a, b) =>
      orderOf(a.data) - orderOf(b.data) ||
      createdAtMs(a.data) - createdAtMs(b.data) ||
      a.id.localeCompare(b.id),
  );
}

/**
 * Qué se copia al catálogo. Las de cada línea entran después de lo que ya hay,
 * en el orden en que esa línea las veía, y las líneas en el orden de
 * `incoming`.
 *
 * Un id que ya está en el catálogo se salta sin contarlo: es la misma respuesta
 * que una copia anterior alcanzó a crear (retomar tras un reinicio). Saltarla
 * en vez de reescribirla es lo que impide pisar lo que alguien editó entre una
 * pasada y otra.
 */
export function planJoin(
  existing: QuickResponseItem[],
  incoming: { sessionId: string; items: QuickResponseItem[] }[],
): JoinPlan {
  const ids = new Set(existing.map((i) => i.id));
  const keys = new Set(existing.map(dedupeKey));
  const titles = new Set(existing.map((i) => fold(i.data.title)));
  let nextOrder = existing.reduce((max, i) => {
    const o = orderOf(i.data);
    return Number.isFinite(o) ? Math.max(max, o) : max;
  }, -1) + 1;

  const toCreate: JoinPlan['toCreate'] = [];
  const perSession: JoinSummary[] = [];
  for (const { sessionId, items } of incoming) {
    const summary: JoinSummary = { sessionId, total: 0, duplicates: 0, sameTitle: 0 };
    for (const item of sortForCatalog(items)) {
      if (ids.has(item.id)) continue;
      summary.total++;
      const key = dedupeKey(item);
      if (keys.has(key)) {
        summary.duplicates++;
        continue;
      }
      const title = fold(item.data.title);
      if (titles.has(title)) summary.sameTitle++;
      ids.add(item.id);
      keys.add(key);
      titles.add(title);
      toCreate.push({ id: item.id, data: { ...item.data, id: item.id, order: nextOrder++ }, sessionId });
    }
    perSession.push(summary);
  }
  return { toCreate, perSession, finalTotal: existing.length + toCreate.length };
}

// ---------------------------------------------------------------------------
// Storage
// ---------------------------------------------------------------------------

/**
 * Carpeta del catálogo. Fuera del prefijo de cualquier sesión a propósito:
 * eliminar una línea borra su prefijo entero, y una foto compartida guardada
 * ahí se rompería en las demás. La barra final impide que el prefijo de un
 * catálogo abarque a otro cuyo id empieza igual.
 */
export function catalogStoragePrefix(root: string, accountId: string, catalogId: string): string {
  return `${root}/${accountId}/${CATALOGS_COLLECTION}/${catalogId}/`;
}

/** La carpeta de siempre de una línea sin compartir (la misma que arma la app). */
export function sessionQuickResponsesPrefix(root: string, accountId: string, sessionId: string): string {
  return `${root}/${accountId}/whatsapp_sessions/${sessionId}/quick_responses/`;
}

const DOWNLOAD_URL_PREFIX = 'https://firebasestorage.googleapis.com/v0/b/';

/**
 * La ruta en NUESTRO bucket de una URL de descarga, sólo si es de esta cuenta.
 * Una URL externa (docs viejos) o de otra cuenta devuelve null y se deja tal
 * cual: nunca copiamos un archivo que no es de la cuenta.
 */
export function storagePathFromUrl(url: string, bucketName: string, root: string, accountId: string): string | null {
  if (typeof url !== 'string' || !url.startsWith(DOWNLOAD_URL_PREFIX)) return null;
  const rest = url.slice(DOWNLOAD_URL_PREFIX.length);
  const slash = rest.indexOf('/o/');
  if (slash < 0 || rest.slice(0, slash) !== bucketName) return null;
  let path: string;
  try {
    path = decodeURIComponent(rest.slice(slash + 3).split('?')[0]);
  } catch {
    return null;
  }
  if (path.includes('..')) return null;
  return path.startsWith(`${root}/${accountId}/`) ? path : null;
}

export function downloadUrl(bucketName: string, path: string, token: string): string {
  return `${DOWNLOAD_URL_PREFIX}${bucketName}/o/${encodeURIComponent(path)}?alt=media&token=${token}`;
}

/**
 * A dónde va la copia de un adjunto. El nombre lleva el id de la respuesta
 * (casi siempre ya lo trae: la app sube `{docId}-{ms}.{ext}`), así que dos
 * respuestas nunca se pisan el archivo, y repetir la copia cae en el mismo
 * lugar.
 */
export function copyDestination(sourcePath: string, destPrefix: string, itemId: string): string {
  const name = sourcePath.slice(sourcePath.lastIndexOf('/') + 1);
  return `${destPrefix}${name.startsWith(itemId) ? name : `${itemId}-${name}`}`;
}

// ---------------------------------------------------------------------------
// Apps viejas
// ---------------------------------------------------------------------------

/**
 * ¿Este dispositivo trae una app que no conoce el catálogo compartido?
 * `app_version` es `1.3.5+22`. Sin el campo es más viejo todavía (lo escriben
 * las apps desde hace tiempo); `unknown` es un package_info que falló, y de ese
 * no sabemos nada.
 */
export function isOutdatedAppVersion(appVersion: unknown, minBuild = MIN_BUILD_SHARED_QUICK_RESPONSES): boolean {
  if (appVersion === undefined || appVersion === null || appVersion === '') return true;
  const match = /\+(\d+)\s*$/.exec(String(appVersion));
  if (!match) return false;
  return Number(match[1]) < minBuild;
}

// ---------------------------------------------------------------------------
// Pendientes
// ---------------------------------------------------------------------------

export type PendingOp = 'join' | 'leave';
export type PendingMap = Record<string, { op: PendingOp; rank: number }>;

/** Los pendientes en el orden en que se procesan. */
export function pendingInOrder(pending: unknown, ops: PendingOp[] = ['join', 'leave']): [string, PendingOp][] {
  if (!pending || typeof pending !== 'object') return [];
  return Object.entries(pending as Record<string, any>)
    .filter(([, v]) => v && ops.includes(v.op))
    .sort(([a, va], [b, vb]) => (Number(va.rank) || 0) - (Number(vb.rank) || 0) || a.localeCompare(b))
    .map(([sid, v]) => [sid, v.op as PendingOp]);
}

export const SHARE_ERRORS: Record<ShareRejection | 'not_shared' | 'catalog_missing', string> = {
  not_found: 'Esa línea ya no existe.',
  deleting: 'Esa línea se está eliminando.',
  in_other_catalog: 'Esa línea ya comparte sus respuestas con otras. Primero deja de compartir ahí.',
  too_few: 'Elige al menos otra línea.',
  too_many: `Un grupo comparte entre ${MAX_CATALOG_SESSIONS} líneas como máximo.`,
  already_shared: 'Esas líneas ya comparten estas respuestas.',
  not_shared: 'Esta línea no comparte sus respuestas.',
  catalog_missing: 'No encontramos las respuestas compartidas de esta línea. Inténtalo de nuevo en unos minutos.',
};
