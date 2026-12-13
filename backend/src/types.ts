import type { WAMessageKey } from '@whiskeysockets/baileys';

// Quién originó cada mensaje saliente. El frontend muestra `name` arriba del
// bubble (ej. "Samuel", "ai", "bot", "WhatsApp"). El `type` es lo único que
// consume el contexto del asistente/discriminador para decidir routing.
export type SenderType = 'human' | 'ai' | 'bot';

export interface SenderInfo {
  type: SenderType;
  name: string;     // snapshot al momento de envío (no se resuelve en lectura)
  uid?: string;     // sólo cuando type='human' y vino vía app autenticada
  // Id de la burbuja local de la app (sólo envíos del CRM). Se guarda en el doc
  // como `clientTempId` para reconciliar sin depender del ack.
  tempId?: string;
  // 'api': lo mandó un sistema externo con una llave del API pública. Su eco
  // no cuenta como atención: no cede la IA, no resetea pendientes ni marca
  // leído (ver la rama fromMe de handleSessionUpsertedMessage).
  // 'followup': lo mandó el goteo de una campaña de seguimiento. Su eco no
  // cierra la propuesta que lo originó (ver followupCampaignService.ts).
  via?: 'api' | 'followup';
}

/** Rol de un socket dentro de su sesión: el que manda o la línea anterior. */
export type SessionRole = 'primary' | 'previous';

/** Estados que puede tener el doc de sesión en Firestore. */
export type SessionStatus =
  | 'connected'
  | 'reconnecting'
  | 'reconnect_failed'
  | 'disconnected'
  // El owner pidió eliminarla. Lo escribe sólo la lápida (markSessionDeleting);
  // la marca que manda es `deleting_at`.
  | 'deleting';

export interface SessionData {
  sock: any;
  isReady: boolean;
  currentQR: string | undefined;
  // Id del doc de sesión en Firestore (`whatsapp_sessions/{sessionId}`). Es el
  // número con el que se vinculó POR PRIMERA VEZ: tras un cambio de número el
  // doc conserva su id y el número real vive en el campo `phone_number`. Lo que
  // necesite el número propio de verdad debe usar `sock.user.id`.
  sessionId: string | undefined;
  // Número realmente vinculado (`sock.user.id`). Igual a `sessionId` salvo en
  // una sesión que cambió de número. Se conoce tras el primer `open`.
  linkedPhone?: string;
  // 'previous' = línea anterior que quedó conectada tras un cambio de número:
  // sólo recibe, nunca envía ni automatiza, y su estado vive en
  // `previous_lines.{tel}` del doc (ver services/sessionTarget.ts).
  role: SessionRole;
  // Epoch ms del último cambio de número de la sesión (`number_history`). Lo
  // anterior es del número viejo: la cuenta nueva no puede editarlo ni
  // borrarlo para todos ni reaccionarle.
  numberChangedAt?: number;
  reconnectCount: number;
  accountId: string;
  // Proveedor del transporte de WhatsApp: 'baileys' (QR Web) por defecto o
  // 'cloud_api' (Meta WhatsApp Cloud API oficial).
  provider?: 'baileys' | 'cloud_api';
  cloudApi?: {
    phoneNumberId: string;
    wabaId: string;
    accessToken: string;
    // Clave secreta de la app de Meta del cliente: firma sus webhooks. Cada
    // cliente trae su propia app, así que no hay un secreto global.
    appSecret?: string;
    verifiedName?: string;
  };

  // --- Supervisión de la conexión (ver services/sessionSupervisor.ts) ---
  // Contador monotónico de sockets creados para esta sessionKey. Cada
  // `startSession` lo incrementa y el handler de `connection.update` captura el
  // suyo al nacer: así un socket viejo que emite tarde se descarta comparando,
  // en vez de programar una reconexión que mataría al socket sano que ya tomó
  // su lugar.
  generation: number;
  // Timer del deadline de arranque. Si el socket no da señales de vida (`qr` u
  // `open`) antes de que venza, lo damos por muerto por nuestra cuenta: Baileys
  // puede no avisar NUNCA si el connect TCP queda colgado.
  connectDeadline?: NodeJS.Timeout;
  // Timer del próximo intento de reconexión. Su ausencia, con la sesión
  // desconectada, es la firma exacta de una sesión huérfana: es lo que busca
  // el watchdog.
  reconnectTimer?: NodeJS.Timeout;
  // Vigilante del "socket sordo" (ver armCatchUpWatch). Un socket abierto que no
  // termina de recibir sus pendientes no recibe nada en vivo: WhatsApp lo retiene.
  catchUpTimer?: NodeJS.Timeout;
  // WhatsApp ya entregó los pendientes de este socket (`receivedPendingNotifications`).
  catchUpDone?: boolean;
  // Ya avisamos en el log que este socket está sordo: al recuperarse lo decimos.
  catchUpWarned?: boolean;
  // Epoch ms en que se creó el socket actual.
  socketStartedAt: number;
  // Epoch ms de la última vez que la sesión llegó a `open`. undefined = nunca.
  lastConnectedAt?: number;
  // Último status que escribimos en Firestore. Memo para que el barrido
  // periódico no pague un read por sesión sólo para comparar.
  lastWrittenStatus?: SessionStatus;
  // QR: la agenda del teléfono (teléfono o LID -> nombre), cargada de
  // `auth_info/{sessionKey}/contacts.json` y al día con contacts.upsert/update.
  // Leerla siempre con `lookupAgendaName` (contactBook.ts), nunca con `.get(id)`.
  // Cloud API: caché de nombres de perfil (ver cloudApiService.ts).
  contactNames: Map<string, string>;
  // QR: cuándo llegó la última agenda completa de WhatsApp. Sin él, al conectar
  // se pide un snapshot (ver contactBookService.ts).
  agendaSnapshotAt?: number;
  // Timer para debouncear el barrido de nombres tras un cambio grande de agenda.
  reconcileTimer?: NodeJS.Timeout;
  // Intenciones de envío pendientes (messageId -> sender).
  // Cada entry point (humano API/socket, IA, keyword rules, recordatorios)
  // registra aquí su SenderInfo después del sock.sendMessage. El handler de
  // messages.upsert lo consume para etiquetar el doc en Firestore. Si no hay
  // entry → el mensaje fue enviado desde el WhatsApp oficial del teléfono.
  pendingSenders: Map<string, SenderInfo>;
  // Llaves de los mensajes entrantes que todavía NO confirmamos como leídos
  // ante WhatsApp (contactPhone -> llaves). Se vacía al responderle al chat.
  // Ver readReceiptService.ts para la política completa.
  unreadKeys: Map<string, WAMessageKey[]>;
  aiConfig?: {
    enabled: boolean;
    apiKey: string;
    provider?: 'gemini' | 'openai' | 'deepseek';
    openaiApiKey?: string;
    // DeepSeek habla el protocolo de OpenAI: reutilizamos el SDK de OpenAI
    // con baseURL 'https://api.deepseek.com'. Solo necesitamos su propia key.
    deepseekApiKey?: string;
    systemPrompt: string;
    responseDelayMs: number;
    model: string;
    activeHours?: {
      enabled: boolean;
      timezone: string;
      start: string;
      end: string;
    };
    keywordRules: {
      keyword: string;
      response: string;
      // Adjunto opcional: la regla lleva como máximo uno (imagen O documento),
      // garantizado por el editor del cliente. Prioridad de envío: documento >
      // imagen > solo texto (ver buildRuleMessageContent en index.ts).
      imageUrl?: string;
      documentUrl?: string;
      documentName?: string;
      // Cuándo se dispara la regla:
      //   'incoming' → solo cuando el cliente escribe la keyword (comportamiento histórico).
      //   'outgoing' → solo cuando nosotros (operador o WA Web) enviamos un mensaje con la keyword.
      //   'both'     → en cualquiera de los dos casos.
      // Si el campo no existe en Firestore, se asume 'incoming' por back-compat.
      trigger?: 'incoming' | 'outgoing' | 'both';
    }[];
    discriminator?: {
      enabled: boolean;
      prompt: string;
    };
    // Allowlist de tipos de media que la IA SÍ puede leer.
    // Por defecto todo en false: la IA solo entiende texto. Cuando llega un
    // mensaje con un tipo no permitido se hace handoff a humano para evitar
    // respuestas sin contexto. Stickers y GIFs son siempre decorativos
    // (no controlados por este allowlist).
    mediaAllowlist: {
      image: boolean;
      audio: boolean;
      video: boolean;
      document: boolean;
    };
    // Confirmar lectura en WhatsApp al responderle a un chat. Vive acá porque
    // getAIConfig ya cachea el doc de sesión 60s: leerlo no cuesta un read extra.
    markReadOnReply: boolean;
    loadedAt: number;
  };
}
