// Ediciones del cliente que la API oficial no muestra.
//
// En un número Cloud API normal (no Coexistencia), cuando el cliente edita un
// mensaje Meta manda `type: "unsupported"` con `unsupported.type: "edit"`: sin
// el id del mensaje original y sin el texto nuevo. Lo único que se puede hacer
// es avisarle al operador y, cuando se puede, deducir cuál fue. Reglas puras;
// la escritura vive en customerEditService.ts. Ver CLAUDE.md, "Ediciones y
// borrados".

/**
 * WhatsApp deja editar durante 15 min después de enviar. El minuto de margen
 * sólo puede sumar un candidato de más, y eso vuelve "rango" la respuesta:
 * nunca hace nombrar el mensaje equivocado.
 */
export const CUSTOMER_EDIT_WINDOW_MS = 16 * 60_000;

/** Las que se guardan por chat: viajan en el doc del chat, que la lista baja entero. */
export const MAX_CUSTOMER_EDITS = 20;

export const CUSTOMER_EDIT_PREVIEW_MAX = 60;

// Sólo se edita el texto o el pie de una foto, video o documento. Un audio o un
// sticker no tienen qué editar.
const EDITABLE_MEDIA = new Set(['image', 'video', 'document']);

export interface MessageForEdit {
  id: string;
  fromMe: boolean;
  text: string;
  timestampMs?: number;
  revoked?: boolean;
  mediaType?: string;
}

export type EditedCandidate =
  | { kind: 'one'; messageId: string; preview: string }
  | { kind: 'range'; fromMs: number; toMs: number }
  | { kind: 'none' };

export function isEditableByCustomer(m: MessageForEdit): boolean {
  if (m.fromMe || m.revoked) return false;
  if (!m.text.trim()) return false;
  return m.mediaType === undefined || EDITABLE_MEDIA.has(m.mediaType);
}

/** Texto en una línea, cortado para la marca del chat. */
export function editPreview(text: string): string {
  const flat = text.replace(/\s+/g, ' ').trim();
  if (flat.length <= CUSTOMER_EDIT_PREVIEW_MAX) return flat;
  return `${flat.slice(0, CUSTOMER_EDIT_PREVIEW_MAX - 1).trimEnd()}…`;
}

/**
 * Qué mensaje editó el cliente, deducido por la ventana de edición: si en los
 * 15 min previos mandó uno solo editable, es ése. Con varios, sólo se sabe
 * entre qué horas cayó.
 */
export function pickEditedCandidate(messages: MessageForEdit[], editedAtMs: number): EditedCandidate {
  const since = editedAtMs - CUSTOMER_EDIT_WINDOW_MS;
  const candidates = messages.filter(
    (m) =>
      isEditableByCustomer(m) &&
      m.timestampMs !== undefined &&
      m.timestampMs >= since &&
      m.timestampMs <= editedAtMs,
  );
  if (candidates.length === 0) return { kind: 'none' };
  if (candidates.length === 1) {
    return { kind: 'one', messageId: candidates[0].id, preview: editPreview(candidates[0].text) };
  }
  const times = candidates.map((c) => c.timestampMs as number);
  return { kind: 'range', fromMs: Math.min(...times), toMs: Math.max(...times) };
}

/**
 * Agrega la marca a `customer_edits` y conserva las más nuevas. Devuelve null si
 * esa edición ya estaba: Meta reintenta webhooks, y tras un reinicio el dedupe
 * en memoria ya no la recuerda.
 */
export function appendCustomerEdit<T extends { id: string }>(current: unknown, entry: T): T[] | null {
  const list = Array.isArray(current) ? (current as T[]) : [];
  if (list.some((e) => e && typeof e === 'object' && e.id === entry.id)) return null;
  return [...list, entry].slice(-MAX_CUSTOMER_EDITS);
}
