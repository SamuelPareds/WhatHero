# 🦸‍♂️ WhatHero - WhatsApp CRM con Superpoderes

## 🎯 Contexto y Objetivo
WhatHero es un **CRM Multi-tenant** de control total que rompe las limitaciones de las APIs oficiales de Meta. Permite gestionar múltiples cuentas de WhatsApp Business desde una única interfaz profesional, integrando persistencia en la nube y preparación para asistentes de IA 24/7.

---

## 🏗️ Arquitectura Multi-Tenant (Escalabilidad SaaS)

El proyecto utiliza una estructura jerárquica para permitir que N usuarios gestionen M cuentas de WhatsApp de forma aislada y segura.

### 1. Estructura de Datos (Firestore)
La "Fuente de Verdad" sigue un patrón de documentos anidados para optimizar costos y velocidad:
`{accountsCollection}/{userId}/whatsapp_sessions/{sessionId}`
- **Colección raíz:** `accounts` en producción, `accounts_dev` en desarrollo (ver sección *Separación de Entornos*).
- **`sessionId` es el número con el que la sesión se vinculó POR PRIMERA VEZ.** Casi siempre coincide con el número actual, pero tras un cambio de número el doc conserva su id y el número real vive en `phone_number` (ver *📲 Cambiar de número*). Para mostrar el número o deducir el país: `sessionPhone()` en Flutter, nunca el id.
- **Atributos de Sesión:** `alias`, `phone_number`, `status`, `session_key`, y tras un cambio de número `number_history`, `previous_lines`, `number_change`. Si comparte sus respuestas rápidas, `quick_responses_catalog` (ver *🔗 Respuestas rápidas compartidas*).
- **Sub-colección de Mensajes:** `chats/{chatId}/messages/{messageId}`.

### 2. El Orquestador de Sesiones (/backend)
- **Tecnología:** Node.js + TypeScript + Baileys + Docker.
- **Multi-instancia:** El backend gestiona un `Map<string, SessionData>` en memoria. Cada sesión es una instancia independiente de Baileys.
- **Persistencia de Sesión:** Las llaves de autenticación se guardan en `/app/auth_info/${sessionKey}`. En producción (Railway), esta carpeta está mapeada a un **Volumen Persistente**.
- **Seguridad:** Las credenciales de Firebase se inyectan vía variable de entorno `FIREBASE_CONFIG` (JSON string).

### 3. El Frontend (/lib)
- **Tecnología:** Flutter Web/Mobile.
- **Gestión de Sesiones:** La app permite navegar entre diferentes `whatsapp_sessions`. El `StreamBuilder` se suscribe dinámicamente al path del `phoneNumber` activo.
- **Conectividad:** Switcher de entorno automático (`kReleaseMode`) para alternar entre Railway y Localhost, y también para escoger la colección Firestore.

---

## 🌐 Separación de Entornos (Dev vs Prod)

Para evitar que el backend local y Railway se pisen entre sí (por ejemplo, el `HealthCheck` marcando como desvinculadas las sesiones del otro), usamos **el mismo proyecto Firebase pero distintas colecciones raíz**. No usamos Flutter flavors — la separación se resuelve con una sola constante en cada extremo.

### Mapeo de entornos

| Entorno | Flutter | Backend | Colección raíz |
|---|---|---|---|
| **Producción** | Release build (APK/AAB/IPA firmado) | Railway (`NODE_ENV=production`) | `accounts` |
| **Desarrollo** | Debug (`flutter run`) | Local (`NODE_ENV=development`) | `accounts_dev` |

### Helpers centralizados

- **Flutter:** `lib/core/config.dart` expone `String get accountsCollection` usando `kReleaseMode`. Se evalúa en tiempo de compilación — el APK/AAB de release no contiene siquiera el string `'accounts_dev'`.
- **Backend:** `backend/src/config/env.ts` exporta `ACCOUNTS_COLLECTION` e `IS_PRODUCTION` leyendo `process.env.NODE_ENV`. Fail-safe: si `NODE_ENV` no está definido, cae en `accounts_dev`.

### Regla obligatoria para nuevo código
**Nunca hardcodear `collection('accounts')`.** Siempre usar el helper:
- En Flutter: `FirebaseFirestore.instance.collection(accountsCollection).doc(...)`.
- En Backend: `db.collection(ACCOUNTS_COLLECTION).doc(...)`.

### Qué comparten y qué no ambos entornos
- ✅ **Compartido:** Firebase Auth (mismo pool de usuarios → puedes loguearte cruzado sin romper nada; solo verás una app vacía si tu `uid` no tiene datos en esa colección).
- ❌ **Aislado:** sesiones de WhatsApp, chats, mensajes, quick responses, configuración de IA y `auth_info` de Baileys (el filesystem local es distinto al volumen persistente de Railway).

---

## 🔐 Listar sesiones: las reglas no son filtros

Cada vez que abrían la app, los miembros del equipo caían en "Bienvenido a WhatHero" en vez de en su última sesión. Al owner nunca le pasó. `SessionDispatcher` buscaba la sesión con `where('status', isEqualTo: 'connected')` a secas, y Firestore rechaza **entera** una consulta que no puede probar para todos sus resultados: un miembro con sesiones específicas sólo puede listar con `allowedUids arrayContains uid`. El `PERMISSION_DENIED` caía a la bienvenida sin un solo log. Fallaba así desde *Permisos por sesiones* (29-jun): con las reglas anteriores a la eliminación de sesiones el emulador también rechaza esa consulta. Se notó cuando los miembros pasaron a tener sesiones específicas, que es como nace todo miembro nuevo.

- **Toda consulta a la colección `whatsapp_sessions` pasa por `AccountContextService().visibleSessionsQuery(accountId)`.** Owner y acceso total: la colección entera. Restringido: `allowedUids arrayContains uid`. La usan `SessionDispatcher` y `AccountsScreen`, que antes tenían cada uno su copia de la regla y sólo uno sabía de permisos. Leer un doc por id no la necesita: `get` se evalúa doc por doc.
- **Sin más filtros ni `orderBy` en esa consulta:** combinarlos con `arrayContains` puede exigir un índice compuesto. Quien llama filtra (`status`, lápidas) y ordena en memoria, porque son pocas sesiones.
- **Un error al leer las sesiones se loguea** (`[SessionDispatcher]` / `[AccountsScreen] No se pudieron leer las sesiones`). Un `permission-denied` ahí es esta trampa.
- **Una pantalla que consulta una colección se prueba con un miembro restringido, no con el owner.** Para el owner todo pasa: `isOwner` corta los OR de las reglas.

### Tests de reglas (`rules-tests/`)
`cd rules-tests && npm test` levanta el emulador de Firestore y prueba `firestore.rules` con cinco tipos de usuario: owner, restringido, acceso total, legacy sin `access` y alguien de otra cuenta. Todo corre en `accounts` **y** `accounts_dev`, para que las dos copias de las reglas no se separen. **Es obligatorio al tocar `firestore.rules` o al agregar una consulta de colección en la app.** También cubre las reglas de la eliminación de sesiones: con las reglas previas a ella fallan 6 casos, que son los huecos que se cerraron ahí.
- Es un paquete aparte y no vive dentro de `backend/`: el Dockerfile instala devDependencies, y el SDK web de `firebase` engordaría cada imagen de Railway.
- Usa el proyecto `demo-whathero`, así que el emulador nunca toca el proyecto real.
- Requiere JDK ≥ 21: `brew install openjdk` y `/opt/homebrew/opt/openjdk/bin` primero en el `PATH` (el `java` que trae macOS es un stub que falla).

---

## 🆕 Registro: `users/{uid}` tiene un solo creador

Del 04-may al 12-nov-2026 el botón "Registrarse" se quedaba cargando para siempre. Firebase avisa del usuario nuevo (`authStateChanges`) en el instante en que lo crea, y debajo de la pantalla de registro `AuthWrapper` arranca `AccountContextService.initFor`, que crea `users/{uid}` si falta. La pantalla de registro también lo creaba, y las reglas sólo dejan **crear** ese doc, nunca editarlo: el segundo `set` era un update rechazado. Su `catch` sólo atrapaba `FirebaseAuthException`, así que el `PERMISSION_DENIED` se escapaba sin apagar el spinner. **Fallaba siempre, no a veces:** antes escribía `accounts/{uid}`, que exige que `users/{uid}` ya exista, así que con cualquier orden una de las dos escrituras se rechazaba. La cuenta sí quedaba creada: al reabrir la app, el usuario entraba.

- **`AccountContextService._createOwnerDoc` es el único lugar de la app que crea `users/{uid}`**, con una transacción de crear-si-falta: si otro lo crea entre la lectura y la escritura, la transacción se repite y usa el doc que encontró. La pantalla de registro no escribe nada en Firestore.
- **El nombre llega por `prepareSignup`**, llamado *antes* de `createUserWithEmailAndPassword`, que es lo único que ocurre antes del aviso de Firebase. Va atado al correo (`signupDisplayNameFor`, tests en `test/signup_display_name_test.dart`) para que un registro fallido no le deje su nombre a otro usuario. También se guarda en el perfil de Auth: si la primera creación falla (sin red), el doc se crea en el siguiente login con ese nombre.
- **Ya no se escribe `accounts/{uid}`** (`email`, `createdAt`, `accountId`): nadie lo leía, y el backend recorre la raíz con `listDocuments()`, que no lo necesita.
- **Las pantallas de auth atrapan cualquier error**, no sólo los de Auth. Uno que se escapa deja el botón cargando sin dejar rastro.
- **Los owners registrados en ese periodo quedaron sin `displayName`**: "Sin nombre" en Miembros y "Usuario" como remitente. `cd backend && npx tsx scripts/backfill-owner-names.ts` los lista sin escribir; con `--apply` copia el nombre del perfil de Auth.
- Las reglas de este flujo viven en `rules-tests/` (*registro: el doc nace una sola vez*).

---

## 🔀 Cambiar de cuenta (el selector del título)

Tocar el nombre de la sesión en la lista de chats ("AC ▾") abre el selector de cuenta. Muestra las sesiones que el usuario puede ver (`visibleSessionsQuery`) en el orden de *Mis Cuentas*, con su estado y sus pendientes, y al final **"Gestionar cuentas"**, que abre *Mis Cuentas*: vincular, miembros, llaves y cerrar sesión.

**Es la única entrada a *Mis Cuentas* desde la lista.** El ícono de la izquierda (`manage_accounts`) se quitó porque repetía "Gestionar cuentas". Por eso **el menú existe aunque haya una sola sesión**, con su flecha: antes, con una, el título no abría nada, y sin el ícono ese usuario (el típico cliente nuevo) no tendría cómo agregar un número, invitar al equipo ni cerrar sesión. **No volver a esconder el menú con una sola sesión.**

### Sólo el dispatcher cambia de cuenta
`SessionDispatcher` (`main.dart`) es el único que decide qué sesión se ve. La cambia reemplazando la `ChatsScreen` raíz (`ValueKey(sessionId)`). Los tres caminos pasan por su `_switchTo`: el selector, una tarjeta de *Mis Cuentas* y un push de otra sesión.

**Nunca se apila una `ChatsScreen` encima de otra.** *Mis Cuentas* lo hacía, con tres problemas:
- La pantalla apilada se quedaba con el `session_key` del momento del toque: tras re-vincular, dejaba de ver los estados de IA.
- La raíz seguía viva debajo.
- Tocar la sesión ya abierta la duplicaba.

Ahora tocar una tarjeta cierra *Mis Cuentas* y cambia la raíz. *Atrás* ya no vuelve a *Mis Cuentas*.
- `ChatsScreen` recibe del dispatcher la lista en vivo (`sessions`) y de ahí saca el nombre, el número y el estado del título, sin un stream propio del doc de sesión. El título usaba `.get('alias')`, que lanza si el doc no tiene alias.
- Las reglas viven en `pickRootSession` (`lib/features/accounts/session_switch.dart`, tests en `test/session_switch_test.dart`).

### La sesión que se ve no se suelta sola
El dispatcher sólo mostraba sesiones `connected`, y cada reintento del backend escribe `reconnecting` (`scheduleReconnect` → `syncSessionStatus`). Una caída de segundos sacaba al operador de su cuenta: saltaba a otra, o a la bienvenida, y perdía el chat abierto y el borrador. Con cuentas de distintos negocios, **el operador podía contestarle al cliente de un negocio desde el número de otro sin darse cuenta.**

La regla de `pickRootSession`, en orden:
1. **Lo pedido** (selector, *Mis Cuentas*, push) se abre con cualquier status: una sesión caída se puede leer.
2. **La que se ve** se queda mientras siga visible, con cualquier status. Si está caída, el subtítulo dice cómo está (`Reconectando...`, `Sin conexión`…) en vez del número. El composer sigue disponible: un envío falla con "WhatsApp no está conectado" y ofrece Reintentar.
3. **Sólo si desaparece** (se eliminó o se perdió el acceso) se elige otra sola. Primero las vivas: `connected`, o `reconnecting` para que abrir la app durante un redeploy no deje al operador en otra cuenta. Entre ellas gana la última usada en el dispositivo.

**Nunca se cambia de cuenta en silencio.**
- Si la sesión desaparece sin que nadie la cambiara, el aviso dice «AC» ya no está disponible. Ahora estás en «Sucursal 2».
- Si se pide una que no está (un push a una sesión eliminada), dice "La sesión … ya no está disponible".
- Un error al leer las sesiones conserva la lista que había: no saca a nadie de su cuenta.
- La bienvenida aparece sólo cuando no hay sesiones visibles. Antes aparecía también si ninguna estaba `connected`, y con el backend caído le pedía al operador que vinculara una cuenta.

### El selector
- `SessionSwitcher` (`lib/features/chat/widgets/session_switcher.dart`). Sus tests (`test/session_switcher_test.dart`) incluyen el AppBar a 360 dp con un alias largo.
- **Los pendientes de cada cuenta se ven sólo con el menú abierto**, con el mismo `PendingChatsBadge` de *Mis Cuentas*. Así no hay listeners permanentes sobre las otras cuentas; el aviso de que otra cuenta te necesita ya lo dan los push.
- El estado y el nombre se derivan igual que en *Mis Cuentas*: `SessionVisual` cruza `status` con `last_sync`, y `sessionDisplayName` usa el alias, si no el nombre verificado de Meta, si no el número.
- En escritorio, cambiar de cuenta con un chat abierto descarta el borrador, igual que tocar otro chat de la lista.

**Fase 2 (no está hecho):** un punto en el título cuando otra cuenta tiene pendientes (exige un listener permanente por cuenta) y atajos de teclado (⌘1…9).

---

## 🌉 El Puente: Socket.io con Rooms
Para garantizar que la data llegue al usuario correcto, implementamos **Rooms**:
- El socket del cliente se une a la sala de su cuenta, `accountId` (el UID del owner; un miembro del equipo entra a la del owner).
- El backend emite eventos (`qr`, `ready`) únicamente a esa sala: `io.to(accountId).emit(...)`.
- **Eventos:** Incluyen un `sessionKey` (UUID) para que el frontend distinja entre múltiples procesos de vinculación simultáneos.
- **Ojo:** la sala `accountId` llega a **todos** los miembros, incluidos los restringidos a otras sesiones. Lo que no deba ver un miembro sin acceso a esa sesión va por salas por sesión con chequeo de acceso, como la presencia del equipo (`tp:{accountId}:{sessionPhone}`, ver *👥 Presencia del equipo*).

---

## 🔍 Discriminador de Intenciones (Intent Filter)
Un sistema inteligente de filtrado que intercepta mensajes ANTES del asistente IA:
- **Configuración:** Por sesión de WhatsApp (en `SessionSettingsPanel`)
- **Reglas:** Usuario escribe en lenguaje natural ("Pasa al humano si pregunta sobre disponibilidad...")
- **Funcionamiento:**
  1. Mensaje llega → Discriminador analiza (Gemini + historial)
  2. Gemini responde "Respuesta: SI" (IA responde) o "Respuesta: NO" (requiere humano)
  3. Si "NO": Marca chat como `needs_human: true`, emite evento Socket.io, NO responde IA
  4. Si "SI": Continúa flujo normal del asistente
- **UI Feedback:** Badge rojo 🟥⚠️ en chats que requieren humano
- **Firestore:** Campos `ai_discriminator_enabled`, `ai_discriminator_prompt`, y `needs_human` por chat
- **Ver guía:** `DISCRIMINATOR_GUIDE.md` (documentación completa con ejemplos)

---

## 🎛️ Estados de IA por Chat (UI Feedback)

Cómo la app comunica visualmente qué está pasando con la IA en un chat abierto. Vive en el AppBar de `ChatsScreen` (subtítulo + franja inferior 2px).

### El toggle del icono `face_retouching_natural` (acción del AppBar)
**2 estados puros — activar / desactivar IA en este chat.** No muta a spinner durante un ciclo de IA: la actividad se comunica abajo (subtítulo + barra), nunca secuestrando el botón de apagado.
- **Aqua sólido** (#10B981): IA auto-on para este chat → tap apaga.
- **Gris** (#9CA3AF): IA auto-off para este chat → tap enciende.
- **Gris atenuado** (alpha 0.4): asistente no configurado a nivel sesión → tap abre `SessionSettingsPanel`.

### Botón `auto_awesome` "Sugerir respuesta con IA" (composer) — tri-estado
Independiente del master switch del auto-responder. Se habilita por **credenciales del provider activo**, no por `ai_enabled`. Permite el modo copiloto (cliente cauteloso que apaga la IA pero quiere ver qué propondría).
- **Aqua sólido**: credenciales + `ai_enabled=true` → `Generar respuesta con IA`.
- **Aqua atenuado** (alpha 0.6): credenciales + `ai_enabled=false` → `Sugerir respuesta con IA (asistente apagado)`. Genera, no envía solo.
- **Gris atenuado**: sin credenciales del provider activo → abre `SessionSettingsPanel`.

Backend: `/generate-ai-response` exige sólo `hasValidApiKey`, no `aiConfig.enabled`.

### Subtítulo + franja inferior — 4 modos con prioridad estricta

| Prioridad | Modo | Cuándo aparece | Subtítulo | Franja 2px |
|---|---|---|---|---|
| 1 | **cancelado** | Usuario apaga la IA durante un ciclo activo | `cancelado` (gris) | Gris sólida |
| 2 | **ciclo IA** | `AiStateService` reporta `buffering`/`thinking`/`responding` | `esperando…` / `pensando…` / `respondiendo…` (aqua) | `LinearProgressIndicator` aqua deslizante |
| 3 | **tu turno** | `sessionAiEnabled && aiAutoResponse && unrespondedCount > 0` | `tu turno` (ámbar) | Ámbar sólida |
| 4 | **reposo** | Ninguno de los anteriores | vacío | invisible (altura constante) |

Transiciones entre modos: `AnimatedSwitcher` 220ms para no saltar.

### Reglas de oro (qué aparece y qué NO)
- **Con IA off para ese chat → nunca aparece "tu turno".** Si la IA está apagada, por default responde el humano todos los mensajes — la etiqueta sería ruido. La condición `needsHuman` exige `aiAutoResponse: true`.
- **Mientras hay ciclo IA → NUNCA aparece "tu turno", aunque haya pendientes.** Es turno de la IA, no del humano. La prioridad lo asegura.
- **El flash "cancelado" sólo dispara si había ciclo IA activo al apagar.** Si la IA estaba ociosa, basta el toast "IA desactivada" — sin flash innecesario.
- **El flash dura 3s exactos**, controlado por `_cancelledTimer` en `_ChatsScreenState`. Pasados esos segundos vuelve al modo "reposo" (no a "tu turno", aunque haya pendientes — IA off).
- **Toast confirmatorio en cada toggle:** verde "IA activada" al encender, gris "IA desactivada" al apagar. El error muestra gris "Error al cambiar IA".

### Socket lifecycle — inicialización canónica
**`SocketService().init(accountId)` vive sólo en `SessionDispatcher` (main.dart)**, único punto de entrada tras el login que conoce el `accountId`. El método es idempotente (guard interno por accountId). 

**No reinicializar en otras pantallas.** El bug histórico (estados IA mudos tras cold start con sesión guardada) existió porque el `init` vivía únicamente en `AccountsScreen.initState`; al saltar directo a `ChatsScreen` el listener `ai_state` nunca se registraba. Si en el futuro se agrega una nueva pantalla raíz post-login, el `init` debe vivir arriba de ella, no dentro.

**El socket no puede morir en silencio.** `socket_io_client` reconecta solo ante un corte de red, pero si el **server rechaza el handshake** hace `destroy()` y no vuelve a intentar nunca. Pasaba al despertar un celular o una laptop tras más de una hora: el token del handshake había vencido, `verifySocketAuth` lo rechazaba y la app quedaba sin estados de IA, sin presencia y sin acks hasta reiniciarla. Tres piezas lo cierran en `socket_service.dart`:
- **`setAuthFn`**: el token se pide en CADA handshake (`getIdToken()` lo renueva sólo si venció). No mutar `io.options['auth']`: funcionaba de casualidad (el Map era el mismo objeto) y nunca refrescaba a tiempo.
- **`enableForceNew()`**: sin él, `IO.io` reutiliza el Manager en cache y devuelve el socket anterior con el auth anterior. Tras cambiar de cuenta (o logout + login) seguía conectando como el usuario de antes.
- **Recuperación manual** (`_scheduleRecovery`, backoff 2-4-8-16-30 s) para `connect_error` con socket destruido y para `'io server disconnect'`. Chequea `identical(socket, _socket)`: un reintento viejo no puede resucitar el socket de otra cuenta.

### Flujo de eventos backend → UI
1. Backend emite `ai_state` con `{sessionKey, contactPhone, state, expectedRespondAt?}` por Socket.io. `emitAiState` (aiService.ts) es el único emisor y registra cada emisión en `aiStateRegistry.ts`.
2. `SocketService` dispatcha al singleton `AiStateService.applySocketPayload(...)`.
3. `AiStateService` (extends `ChangeNotifier`) actualiza el `Map<key, AiChatStatus>` y dispara `notifyListeners()`.
4. Los `ListenableBuilder(listenable: AiStateService(), ...)` en el AppBar y en `_ChatTile` rebuildan.
5. **Al conectar**, el server manda `ai_state_snapshot` con los estados en curso de la cuenta y el cliente **reemplaza** todo (`replaceAll`). `ai_state` se emite una sola vez por transición: sin la foto, quien conectaba a mitad de un ciclo (celular que vuelve de segundo plano, app abierta desde un push) no veía "esperando…" y contestaba encima de la IA.
6. **Latido cada 30 s**: el server re-emite cada estado vivo como un `ai_state` normal (así lo entienden también las apps viejas). "Vivo" lo decide la realidad, no el reloj: una espera mientras su buffer exista, pensando/respondiendo mientras su ciclo no esté cancelado. Los muertos reciben `idle`.
7. Watchdog de 90s en el cliente: si en ese plazo no llega un nuevo evento, el estado vuelve a `idle` solo (evita spinners zombies si se cae el socket). Con el latido, un ciclo largo ya no lo vence.

### Quién apaga el indicador
Cada emisión lleva un `seq` **global**. Un ciclo que termina (bien, con error, derivado o cancelado) apaga el indicador **sólo si la última emisión de ese chat sigue siendo suya** (`releaseAiState`). Si después emitió un buffer nuevo ("esperando…") o un humano ya lo apagó, es de ellos. Antes se decidía con `!cycle.cancelled`, y fallaba en las dos direcciones: el discriminador apagaba el "esperando…" del buffer que sí iba a responder, y un ciclo cancelado por un mensaje que no abría buffer (rancio, regla, media) dejaba "pensando…" pegado 90 s. El `seq` es global a propósito: uno por chat se reinicia al borrarse la entrada y un ciclo viejo podía coincidir con el número del nuevo.

Los estados se buscan por `sessionKey:contactPhone`, así que la `ChatsScreen` necesita el key en vivo. Se lo pasa `SessionDispatcher`, que es el único que la crea (ver *🔀 Cambiar de cuenta*). Cuando *Mis Cuentas* apilaba su propia `ChatsScreen` con el key leído al tocar, re-vincular la sesión dejaba ese chat sin estados de IA.

### Cancelar un ciclo IA desde el cliente
`SocketService().emit('cancel_ai_buffer', {sessionKey, contactPhone})`. **Nunca** usar `sendMessage(...)` — ese método siempre emite `send_message_socket` (handler de mensajes WhatsApp) y rompe con `Unauthorized accountId`. El backend (`cancel_ai_buffer` → `aiBuffers.yieldToHuman`) corta la espera y el ciclo y emite `ai_state: idle`, así que la UI se apaga sola.

---

## ✂️ Respuestas completas (defensa anti-truncamiento)

Tres caminos distintos hacían que el cliente viera media respuesta. Los tres están cerrados en `aiService.ts`; si tocas esa zona, no los reabras.

### 1. El techo de tokens del proveedor
`AI_MAX_OUTPUT_TOKENS = 4000` para la ruta OpenAI-compatible. **Estaba en 1000 y era la causa raíz:** al agotarse, la API devuelve HTTP 200 con el texto cortado a media frase y `finish_reason: 'length'`, que nadie miraba. La ruta Gemini nunca mandó `maxOutputTokens` en generación (usa el default del modelo) y por eso jamás truncó — el límite existía solo donde fallaba.
- Los modelos de razonamiento (GPT-5.x y GPT-6 —5.6 Luna, 6 Luna—, familia o*) **descuentan sus tokens de pensamiento de ese mismo presupuesto**, así que un techo bajo los estrangula. Además rechazan `max_tokens` (exigen `max_completion_tokens`) y solo aceptan la temperatura por defecto: lo resuelve `isReasoningModel()`, y `outputParams()` es el único lugar que arma esos parámetros. **Toda llamada a `chat.completions.create` tiene que pasar por ahí.** Los dos clasificadores (discriminador y agente de seguimiento) mandaban `temperature` y `max_tokens` a pelo: con un modelo de razonamiento eso es un 400 que tumba la llamada, y ambos fallan en silencio (el discriminador deja de aplicar las reglas del operador, el seguimiento no encola a nadie) porque su `catch` devuelve un default.
- **`isReasoningModel()` reconoce por el id** (`gpt-5` a `gpt-9`, `o1` a `o9`). Hasta el 01-dic-2026 sólo miraba `gpt-5`: agregar GPT-6 Luna al panel la habría mandado a la rama sin razonamiento, y cada llamada habría sido un 400. **Un modelo nuevo de OpenAI cuyo id no matchee ese regex falla igual: al agregarlo a la lista del panel, revisarlo.**
- **Techos separados por familia:** 4000 para no-razonadores, `AI_MAX_OUTPUT_TOKENS_REASONING = 16000` para los que piensan (16k porque un esfuerzo medio quema miles de tokens antes de la primera letra, y con 4000 el resultado no era una respuesta cortada sino `truncated: true` con texto vacío). Los clasificadores van con 200 / 2000: su respuesta útil son ~30 tokens, pero el pensamiento sale del mismo presupuesto. **El techo alto es gratis: se factura lo usado, no lo reservado.**
- **Nunca entregar una respuesta con `truncated: true`.** El auto-responder no la envía y deriva a humano (`ai_truncated`); el copiloto lanza `AiError('truncated')` para que el operador no pegue media frase sin darse cuenta.

### 2. El ciclo de IA es cancelable
Un ciclo va desde que dispara el buffer hasta que sale el último chunk — pueden ser 10s. `activeAiCycles` permite cortarlo **durante la generación y entre chunks**: la respuesta contestaba lo anterior y ya nació vieja, así que se descarta y el buffer nuevo genera una que sí atienda lo último. Es lo que hace una persona al ver entrar un mensaje mientras escribe.
- Cancelan: el cliente escribiendo, el humano respondiendo (CRM o celular) y `cancel_ai_buffer`.
- Los chunks ya enviados se quedan; cancelar **no** resetea `unresponded_count` (el mensaje que interrumpió sigue pendiente).
- El `finally` apaga el indicador sólo si sigue siendo suyo (ver *Quién apaga el indicador*). Un ciclo cancelado tampoco escala a humano (`escalateToHuman` sale de entrada): el buffer nuevo re-evalúa la conversación, o el humano ya respondió y un pendiente ahora quedaría fantasma.
- **El humano cancela al PEDIR el envío, no cuando vuelve el eco.** `performSendMessage` llama a `aiBuffers.yieldToHuman` antes de cualquier `await`. Esperar al eco dejaba una ventana (descarga del adjunto + ≥100 ms del buffer de eventos de Baileys + tres escrituras a Firestore, porque el save iba antes del cancel) en la que la IA alcanzaba a contestar encima del humano. Si el envío falla, los mensajes que la IA soltó se cuentan como pendientes.
- **El eco de un envío del CRM no vuelve a ceder.** Mataría el buffer de un mensaje que el cliente mandó entre el envío y el eco, y quedaría sin respuesta y sin contar. Se reconoce porque la etiqueta `'human'` se pone en `pendingSenders` **antes** de enviar, con un id generado por nosotros (`generateMessageIDV2` + opción `messageId`). Los salientes del celular / WA Web sí ceden en el eco, y **antes** del save.
- **Generación con timeout de 120 s** (el SDK de OpenAI esperaba hasta 600 s × 3). Si el proveedor falla o no contesta, `text: null` deriva a humano (`ai_failed`). Antes ese mensaje del cliente se perdía en silencio: ni respuesta ni pendiente.

### La espera ("esperando…") vive en `aiBuffer.ts`, con tests
Era un closure dentro de `startSession` y sus carreras hacían que **la IA contestara después del humano**. Tres reglas, fijadas en `aiBuffer.test.ts`:
1. **Un buffer sólo se borra a sí mismo.** El timer del buffer A borraba del mapa a cualquiera: si el cliente escribía mientras A procesaba, el buffer B quedaba huérfano con su timer armado. La respuesta humana no lo encontraba, no lo cancelaba, y B disparaba igual.
2. **Un timer cuyo buffer ya no está en el mapa no hace nada.**
3. **Un buffer que ya está respondiendo no recibe mensajes**: el siguiente abre uno nuevo. Antes se empujaba también al array del ciclo en vuelo y los pendientes se contaban doble.

**La IA cede el turno a quien escribe.** Mientras un operador tiene texto en el composer de ese chat (presencia del equipo, `isComposingIn`), la espera no dispara: re-chequea cada 3 s. Retoma sola cuando el operador envía (la IA se cancela), borra, sale del chat o pasan 3 min sin tocar la app. El flujo de adjunto (caption + subida) también cuenta como escribiendo. **Sólo "esperando…"**: un ciclo que ya piensa o responde sigue, y lo cubre la guarda de choque.

El disparo usa la sesión viva (`sessions.get(sessionKey)`), no la capturada al llegar el mensaje: tras una reconexión la capturada tiene el socket muerto.

### 3. Los chunks propios no son "el humano tomó el control"
Cada chunk que manda la IA vuelve por `messages.upsert` como `fromMe`. Esa rama cancelaba el buffer que el cliente acababa de crear al escribir durante el envío: **su mensaje se perdía sin respuesta y sin quedar marcado como pendiente**. `isAiSentMessage(id)` (set con TTL de 60s) desactiva ahí el cancel y el reset. **Se puebla ANTES de enviar**, con un id generado por nosotros: la rama `fromMe` cede la IA antes del save, y una etiqueta puesta después del envío sólo llegaba a tiempo gracias a los 100 ms que Baileys demora el eco.

**Chunking:** el envío en grupos de 2-3 párrafos con pausas es intencional y **no se toca** — humaniza la conversación. Un chunk que falla se reintenta una vez; si no sale, el chat se deriva a humano (`send_failed`) en vez de quedar mudo en un `console.error`.

---

## 📥 Ingesta de mensajes entrantes (defensa anti-pérdida)

Un `messages.upsert` **no es un mensaje: es un lote**. Baileys bufferea los eventos durante el handshake (`socket.js`, `ev.buffer()`) y los vacía de golpe cuando WhatsApp avisa que terminó de entregar lo pendiente (`CB:ib,,offline`). El backlog completo acumulado durante una caída llega en **un único evento con un array de N mensajes**.

- **Nunca leer `m.messages[0]`.** Fue el bug: cada redespliegue de Railway, cada reconexión y cada blip de red descartaba en silencio todo el backlog menos el primer mensaje. El cliente los veía en su WhatsApp y para WhatHero nunca existieron. Sin log, sin contador, sin rastro.
- El listener recorre **todo** `m.messages` de forma **secuencial** (los buffers de IA y los contadores de pendientes dependen del orden) y llama a `handleUpsertedMessage(raw, m.type)` con un `try/catch` **por mensaje**: uno que falle no puede llevarse puesto al resto del lote.
- Log `[Upsert] Lote de N mensajes (type=…)` cuando `N > 1` — es el termómetro de cuánto backlog está entrando por reconexión.

### Las tres guardas de `handleUpsertedMessage`
1. **Stub `CIPHERTEXT` → se descarta con `console.warn`.** Baileys emite el mensaje aunque no lo haya podido descifrar y en paralelo le pide un reintento al emisor. Ingerirlo escribía una burbuja vacía y sumaba un pendiente fantasma que se volvía a sumar cuando llegaba el reintento ya descifrado. El warn (con el `key.id`) es el único rastro si el reintento nunca llega.
2. **Dedupe por `key.id`** (`processedMessageIds`, TTL 10 min). El vaciado del backlog se solapa con el tráfico vivo y un mismo id puede re-entregarse; reprocesarlo duplicaba `unresponded_count` y podía hacer que la IA contestara dos veces. **El stub `CIPHERTEXT` sale ANTES de registrarse a propósito**, para que su reintento —mismo id, ya descifrado— sí se procese. Las ediciones, revokes y reacciones tienen id propio de sobre (el target va en `protocolMessage.key` / `targetMessageKey`), así que el dedupe no las toca.
3. **Mensajes rancios no disparan automatismos.** `AI_STALE_MESSAGE_MINUTES` (default 15) define la ventana. Fuera de ella el mensaje se guarda y queda como pendiente, pero no dispara IA, keyword rules ni cancelación del ciclo en curso: llegó tarde a una conversación que ya siguió sin él, y la IA no sabe disculparse por una demora de tres horas. `type === 'prepend'` (relleno de historial) es siempre rancio. Un `messageTimestamp` ausente o ilegible se trata como fresco (fail-open: no bloqueamos una respuesta por un timestamp raro).

---

## 👁️ Confirmaciones de lectura (la bandeja del teléfono como red de seguridad)

WhatHero es un dispositivo vinculado: **todo mensaje que ingiere sigue contando como NO leído en el WhatsApp del teléfono** hasta que alguien emita el recibo. Nadie lo emitía, así que la bandeja crecía sin techo y dejaba de servir para nada — justo cuando es el único lugar donde aparecen los mensajes que WhatsApp nunca nos entregó.

**Política (`backend/src/services/readReceiptService.ts`): se marca leído SÓLO cuando respondemos.** Un chat sin responder se queda no-leído **a propósito**. Así lo que sigue en negrita en el teléfono es exactamente lo que falta atender, y el filtro "No leídos" se vuelve una lista corta y accionable en vez de un cementerio.

- **Un solo punto de emisión:** la rama `fromMe` de `messages.upsert`, junto al `resetUnrespondedCount` que ya vivía ahí. Cubre todas las vías de salida —CRM, IA, keyword rules, recordatorios, follow-ups y el celular del operador— sin hooks dispersos por cada entry point.
- **Va SIN el guard `isOwnAiChunk`**, al revés que el reset del contador: si contestó la IA, contestamos nosotros. Los chunks 2 y 3 encuentran el registro vacío y no hacen nada, así que se deduplica solo.
- **El registro (`session.unreadKeys`) se llena con TODO entrante**, antes de cualquier corte por rancio o por IA no elegible, y también con el switch apagado: si el usuario lo enciende, la primera respuesta arrastra lo acumulado. Topes de 50 llaves por chat y 2000 chats por sesión (evicción del más viejo) para que un proceso de semanas no se infle.
- **`sock.readMessages()` respeta la privacidad de la cuenta sin preguntarla:** manda `'read'` (palomitas azules) si el usuario tiene las confirmaciones activadas y `'read-self'` si no. En ambos casos la bandeja del teléfono se limpia, así que la decisión **no se expone en la UI**.
- **Un fallo de red devuelve las llaves al registro** para que el próximo envío reintente. Un blip no debe dejar el chat en negrita para siempre.
- **`POST /mark-chat-read`** hace lo mismo sin enviar nada: lo usa el botón "Listo" del CRM, porque cerrar un pendiente sin responder también tiene que limpiar el teléfono. Respeta el mismo switch.

**Coherencia con `unresponded_count`:** un recordatorio o follow-up saliente marca leído, igual que ya reseteaba el contador de pendientes. Todo saliente cuenta como "atendido" en ambos sistemas — si algún día eso cambia, tiene que cambiar en los dos a la vez.

**Switch:** `mark_read_on_reply` en el doc de sesión, default `true`, editable en *Ajustes de Sesión → General → Sincronización con WhatsApp*. Se lee dentro de `getAIConfig` (que ya cachea el doc 60s) para no pagar un read extra. Si la config no se puede leer, falla cerrado: no se toca el estado de lectura del teléfono.

---

## ✓ Dirección y entrega del mensaje (✓, ✓✓ gris, ✓✓ aqua)

El operador tiene que poder distinguir de un vistazo lo que **salió** de lo que **entró**. Se resuelve con el mismo patrón asimétrico de WhatsApp: el saliente lleva palomita delante, el entrante va limpio. Sin palomita = habló el cliente = probablemente es tu turno. La palomita además dice hasta dónde llegó: ✓ salió, ✓✓ gris entregado, ✓✓ aqua leído (o el audio se escuchó), igual en QR y en Cloud API.

- **La pinta un solo widget, `DeliveryTick`** (`lib/features/chat/widgets/delivery_tick.dart`, tests en `test/delivery_tick_test.dart`), en tres lugares: la burbuja saliente (`message_bubble.dart`, junto al timestamp), el sticker y el preview de la lista de chats (`_ChatTile`). La sección "Chats" del buscador lo hereda porque reusa `_buildChatTile`. Hasta dic-2026 el sticker pintaba siempre ✓.
- **Sin acuse es la ✓ sola**, y no es mentira: WhatsApp lo aceptó y no sabemos más. Los mensajes de antes de los acuses se quedan así, y uno viejo pasa a ✓✓ si el cliente lo lee después.
- **En la burbuja la palomita convive con dos estados en vuelo** que vienen de `PendingMessagesService`: 🕓 `pending` (emitido, sin ack del backend) y ⓘ rojo `failed` ("No se envió"; tap o long-press → Reintentar / Copiar / Eliminar, ver *🔁 Mensajes que no salieron*).
- **La lista lee `lastMessageFromMe`** del chat doc, escrito por `saveMessageToFirestore` dentro del `set` que ya hacía (cero writes extra) y recalculado por `recalcChatLastMessage` cuando se borra el último mensaje. **Es `bool?`: `null` en chats sin mensajes nuevos desde que existe el campo** → no se pinta nada y se auto-repara con el siguiente mensaje. No se hizo backfill a propósito: un chat sin actividad es un chat que nadie está mirando.

### Los acuses: un solo escritor para los dos providers
**`applyDeliveryStatuses` (`backend/src/services/deliveryStatusService.ts`) es el único que escribe** `deliveryStatus` en el doc del mensaje y `lastMessageDelivery` en el del chat. Lo llaman el webhook de Cloud API y la cola de Baileys. Las reglas son puras y viven en `deliveryStatus.ts` (tests en `deliveryStatus.test.ts`):
- **Sólo avanzan** (`isDeliveryStatusAdvance`, en una transacción). Los acuses llegan desordenados (Meta lo avisa; el buffer de eventos de Baileys se queda con el último aunque sea menor), y un `delivered` tardío que pisara un `read` volvería gris la ✓✓ aqua.
- **Nunca crean un doc.** Un `set(merge)` resucitaría un mensaje borrado o escribiría sobre una lápida. Sin doc, el acuse vuelve como `missing` y quien llama decide si reintentar.
- **`lastMessageDelivery: {id, status, ts}` lleva el `id` del mensaje**, y la app sólo lo pinta si coincide con `lastMessageId` (`chatListDeliveryStatus`). Así un mensaje nuevo nunca hereda el ✓✓ del anterior, y `saveMessageToFirestore` no tiene que borrarlo en cada mensaje. Se escribe para el mensaje que ya es el último o para uno más nuevo que el último que el chat conoce (su guardado todavía no escribió el chat), nunca para uno más viejo que el que ya muestra. `sent` no se escribe en el chat: es la ✓ que la lista ya pinta. `recalcChatLastMessage` lo pasa al nuevo último sin lecturas extra.
- **Cloud API:** el webhook manda `sent`, `delivered`, `read` y `failed` (con `deliveryError`). Un fallo al escribir el acuse tiene su propio `catch`: no puede saltarse la marca de marketing (#131050) que viene después.

### QR: los acuses de Baileys (`backend/src/services/baileysReceipts.ts`)
En chats 1:1 Baileys los emite como **`messages.update` con `update.status` numérico** (3 entregado, 4 leído, 5 reproducido; `handleReceipt` en `messages-recv.js`). `message-receipt.update` es sólo para grupos y estados, que no guardamos: no hace falta escucharlo. El listener vive en `startSession`, junto a `messages.upsert`, y sólo encola.
- **Sólo cuentan los de mensajes nuestros (`key.fromMe`).** Un `read` con `fromMe: false` es nuestro propio teléfono leyendo un entrante (lo que manda `readReceiptService`), y el 2 (`SERVER_ACK`) es otro dispositivo nuestro. Los demás `messages.update` (ediciones, revokes, encuestas) no traen `status`.
- **Ventana de 1 s** (`RECEIPT_WINDOW_MS`): junta "entregado + leído" de un cliente con el chat abierto y los 2-3 chunks de la IA en **una** transacción por chat. El flush no corre dos veces a la vez.
- **El acuse le puede ganar al guardado** (el eco espera la etiqueta del remitente y hace tres escrituras; con backlog, la cola de upserts lo atrasa segundos). Se reintenta a los 3, 10 y 30 s y después se suelta con un log `[Receipts] Sin mensaje …`. Ese log en el flujo normal es señal de que el chat se está resolviendo mal.
- **Cómo encuentra su chat:** primero un índice en memoria `messageId → chatId` que llena `saveMessageToFirestore` al guardar cada saliente (exacto aunque el acuse llegue como `@lid` sin mapeo); si no está (tras un reinicio), **`resolveChatIdForJid`**, la misma resolución LID que usa el guardado. El JID del acuse viene crudo (con `:device`, sin `remoteJidAlt`) y se normaliza con `jidNormalizedUser`. **Si el guardado y los acuses resolvieran distinto, un acuse buscaría su mensaje en otro chat: no duplicar esa lógica.**
- **Acuses fundidos en el upsert.** Si el mensaje y su acuse caen en el mismo lote (backlog al reconectar), Baileys funde el estado en `message.status` y **no emite** `messages.update`. `handleSessionUpsertedMessage` lo toma de los `fromMe` justo después del guardado.
- **Un ack con error (`handleBadAck`, status 0) sólo va al log** (`[Receipts] WhatsApp respondió con error …`). Baileys sólo dice "el dispositivo no pudo mostrar el mensaje", y un "No se entregó" falso haría que el operador lo reenvíe y el cliente lo reciba dos veces. Con los acuses activos, un mensaje que se queda en ✓ ya dice algo.
- **Lo que no cubre:** un redeploy pierde lo que estaba en la ventana de 1 s (el backend no maneja SIGTERM, y Baileys ya le confirmó el acuse a WhatsApp, que no lo reenvía). Ese mensaje se queda un paso atrás hasta su siguiente acuse.

**Costo:** por saliente, 1 o 2 transacciones (≈ 2-4 lecturas y 2-4 escrituras: el mensaje y, si es el último, el chat). Una respuesta de la IA en 3 chunks suele ser una transacción por acuse. Más una lectura por operador con ese chat o la lista abierta, por cambio. Con 1 000 salientes al día por sesión son centavos al mes.

**Fase 2 (no está hecho):** mostrar `failed` en QR cuando el log diga qué códigos de error significan de verdad "no llegó", volver a marcar Pendiente un chat cuyo saliente no se entregó (en Cloud API tampoco se hace) y la hora de entregado / leído en un "Info. del mensaje".

---

## 🔁 Mensajes que no salieron (Reintentar · Copiar · Eliminar, sin duplicar)

Un texto del operador se pinta como burbuja local (`PendingMessagesService`) con un `tempId` y pasa a "No se envió" si el backend devuelve error o no hay ack en 25 s. **Tap y long-press** sobre ella abren la misma hoja (`_showFailedSendSheet` en `messages_view.dart`, compartida con los internos): Reintentar, Copiar texto, Eliminar.

**Del 9-jul al 12-oct esa hoja no se podía abrir.** El `onTap` de reintentar quedó en el `GestureDetector` de la burbuja de **audio**, y las burbujas optimistas son siempre de texto; el long-press salía de entrada con cualquier `sendStatus`. Un mensaje fallido era un callejón sin salida. `test/failed_message_bubble_test.dart` lo fija: **una burbuja nueva tiene que alcanzar `onFailedActions` desde su propio `GestureDetector`**.

### Hacer alcanzable el reintento destapaba un duplicado
La burbuja local se reconciliaba **sólo** por el `messageId` del ack. Si el ack se pierde (socket que se cae entre el emit y la respuesta, lo típico en un celular), el mensaje **sí** salió, el eco crea el doc con ✓ y a los 25 s la burbuja local pasa a fallida al lado. Un toque en Reintentar y el cliente lo recibía dos veces. Dos piezas lo cierran:

1. **El eco trae el `tempId`.** `sendAsHuman` lo pone en la etiqueta de `pendingSenders` (la misma que ya iba antes del envío) y `saveMessageToFirestore` lo guarda como `clientTempId` dentro del `set` que ya existía: cero escrituras extra. La app reconcilia por `realMessageId` **o** `clientTempId`, así que la burbuja se va al llegar el eco (≈1 s) aunque el ack nunca llegue, y el timeout de 25 s ni dispara. El operador no ve un falso "No se envió".
2. **El backend deduplica por `uid:tempId`** (`sendDedupe.ts`, tests en `sendDedupe.test.ts`): un reintento con el primer envío en vuelo recibe la misma promesa; uno de algo que ya salió recibe el mismo `messageId` durante 10 min sin reenviar; uno de algo que falló sí reenvía. El `uid` sale del handshake/middleware, no del payload. **Envuelve a `performSendMessage` completo**: un reintento deduplicado no vuelve a hacer ceder a la IA (mataría el buffer de un mensaje que el cliente mandó después). Vive en memoria; un redeploy a mitad de un envío no queda cubierto.

- **Reintentar pasa por `_confirmIfCollision()`**, como todo envío de la vista. Mismo `tempId` y payload: la burbuja vuelve al relojito en su lugar.
- **Eliminar no pide confirmación:** es local (el cliente nunca lo recibió) y Copiar está justo arriba.
- **`describeSendError`** traduce el motivo para el operador ("WhatsApp no está conectado", "Sin conexión con el servidor"); lo desconocido se muestra crudo. Reglas en `test/pending_messages_service_test.dart`.

### Los adjuntos van siempre por HTTP
Por socket, el toast "✓ Archivo enviado" salía apenas se emitía, y si el backend fallaba el `message_sent_error` llegaba sin `tempId` y se descartaba: el operador creía que el cliente tenía el archivo. Sin burbuja optimista para adjuntos, el socket no aportaba nada. Ahora `_sendMediaOverHttp` (composer y respuestas rápidas con archivo) espera el 200 antes del toast. **Un timeout es el único fallo ambiguo** (el backend pudo mandarlo igual) y lo dice: "No sabemos si salió: revisa el chat antes de reenviarlo".

**Fase 2 (no está hecho):** persistir las fallidas entre reinicios (hoy recargar la pestaña las pierde), burbuja optimista para adjuntos con reintento sin volver a elegir el archivo, y un dedupe que sobreviva a un redeploy.

---

## ⚡ Respuestas rápidas (el selector "/")

### El catálogo vive en memoria
Con mala red, el selector `/` del composer tardaba en aparecer. Cada apertura hacía un `.get()`, y el `.get()` por defecto **espera al servidor aunque el caché tenga los docs**. Además, al cerrarse el selector se tiraba el catálogo, así que el viaje (y N lecturas facturadas) se pagaba en cada `/`. La persistencia de Firestore ya estaba activa en móvil: el problema era no usarla.

- **`QuickResponsesCatalog`** (`lib/core/services/quick_responses_catalog.dart`) es un listener sobre `quick_responses.orderBy('order')` (o sobre los items del catálogo, si la línea comparte: ver *🔗 Respuestas rápidas compartidas*). **Su dueño es `ChatsScreen`**, que hay una por sesión. Arranca al abrir la sesión, no al primer `/`: el catálogo llega mientras el operador lee la lista. `MessagesView` se recrea por chat y sólo filtra lo que ya está en memoria. `loaded` distingue "no hay respuestas" de "todavía no llegó".
- **En móvil funciona sin red**, también en arranque en frío: el primer snapshot sale del caché persistente. En web hay una carga por sesión abierta, en segundo plano. Las ediciones de Ajustes, de otro operador o de otro dispositivo llegan solas.
- **Costo:** N lecturas por sesión abierta + 1 por doc cambiado, en vez de N por cada `/`.
- **Sin `holdCacheUntilServer`, a propósito.** La lista de chats lo necesita porque su caché es un subconjunto que dejó otro listener. Aquí la única consulta sobre `quick_responses` (y sobre los items de un catálogo) es la colección entera (este listener y el `.get()` de respaldo del editor): el caché es la lista completa, a lo más un poco vieja. **Una consulta filtrada nueva sobre cualquiera de las dos rompe esa garantía**, y el selector podría abrir con sólo una parte.
- **Sin persistencia en web, también a propósito:** sería un cambio global (todos los listeners, IndexedDB, varias pestañas) y llevaría la trampa del caché parcial a cada lista.
- **Si el listener muere por un error** (permisos), se loguea `[QuickResponses]`, se conserva lo último y el siguiente `/` lo reabre. Un corte de red no es un error de listener: Firestore reconecta solo.
- La regla del listado vive en `rules-tests/` (*el restringido lista las respuestas rápidas de su sesión*).

### Buscar sin acordarse del título
Con muchas respuestas nadie se acuerda del título exacto. **La búsqueda mira el título, el texto y el nombre del archivo adjunto, sin mayúsculas ni acentos** (también los combinados de un texto NFD, y la ñ como n). Vive en `quick_response_search.dart` (tests en `test/quick_response_search_test.dart`) y la usan los tres lugares: el `/`, el buscador del panel y la lista de Ajustes. Si una se separa, el operador encuentra algo en un lado y en el otro no.
- **El `/` también busca en el contenido, con las del título primero.** El Enter de siempre (`/gra` + Enter → "Gracias") sigue eligiendo lo mismo, y `/anticipo` encuentra la respuesta que lo menciona aunque se llame "Promo".
- **El buscador del panel (🔍) admite frases**: el token `/` termina en el primer espacio. Abre con lo ya escrito después del `/`. Los espacios y saltos de línea del texto guardado no rompen una frase.
- **Una fila encontrada por su contenido muestra el pedazo que coincidió** (`previewSnippet`), resaltado. Sin eso mostraría el saludo del inicio y nadie entendería por qué apareció.
- Con el `/` a secas, un filtro sin resultados no abre el panel (no estorba a quien escribe un mensaje que empieza con `/`). Con el buscador abierto sí se queda, y dice que no hay nada.

### El panel flota encima de la conversación
Como en WhatsApp: **el historial se queda quieto atrás** en vez de encogerse. Va en el `Stack` de la conversación, pegado abajo, así que sigue al composer aunque crezca (6 líneas, "respondiendo a…", la presencia del equipo) sin un offset fijo. Crece con lo que haya **hasta la mitad de la pantalla**, dejando 56 px de conversación a la vista (`_quickResponsesOverlay`). Con el teclado del celular abierto eso es casi todo el espacio libre.
- **El estado vive en `QuickResponsePicker`** (`quick_response_picker.dart`, tests en `test/quick_response_picker_test.dart`) y lo pinta `QuickResponsePickerPanel` (`widgets/quick_response_picker_panel.dart`, tests en `test/quick_response_picker_panel_test.dart`). Antes cada tecla, flecha y hover era un `setState` de `MessagesView` entero. **No volver a meter ese estado en `MessagesView`.**
- **El resaltado sigue al mismo `id`** cuando el catálogo cambia con el panel abierto (`keepHighlight`). Volver arriba haría que un Enter a mitad de ↑/↓ eligiera otra plantilla. Sólo un filtro o una búsqueda nuevos vuelven arriba.
- **Elegir, enviar, pasar a modo interno o reemplazar el texto del composer sueltan el token** (`release`). Cuidado con lo que cambia el texto sin pasar por `onChanged`: "Sugerir respuesta con IA" y "Descartar" del borrador de seguimiento dejaban el `/` abierto apuntando al texto viejo, y el Enter insertaba una plantilla encima de la sugerencia. **Un camino nuevo que reemplace el texto del composer llama a `_picker.release()`.**
- **El panel absorbe sus toques**: la conversación cierra el teclado con un toque en cualquier parte vacía, y un toque en el encabezado no debe.
- **Las flechas, el Tab y el Enter son del selector sólo si hay filas**: un buscador sin resultados no se traga el Enter.
- La vista previa de imagen del diálogo de envío (respuesta con adjunto) cae a la ficha de archivo si la foto no carga: el envío no la necesita (el backend baja el archivo).

### "Editar" y el atrás
"Editar" abre la lista de respuestas (`openQuickResponsesEditor`, la única forma de abrirla: también la usa el ⚡) **ya filtrada por lo que se estaba buscando**, con el catálogo en memoria (abre al instante). Al volver, el composer está intacto y el selector muestra lo editado.
- **El atrás sube un nivel:** editor → lista → chat. El editor no se cerraba con el atrás: la hoja entera se iba y se perdía lo escrito. Mientras guarda no hace nada (cerrar el editor borraría el adjunto que el doc está por usar). Arrastrar la hoja hacia abajo sí la cierra entera.
- **Con el selector abierto, el primer atrás lo cierra (como Esc)** y el chat sigue ahí. No es otro `PopScope`: `ChatsScreen` le pregunta a `ChatBackHandler` (`system_back.dart`) cuando el paso es cerrar el chat. La vista nueva se registra antes de que la vieja se desmonte, y la vieja sólo se borra si sigue siendo la registrada. En escritorio sin revisión detrás, el atrás del navegador sigue saliendo como siempre (ahí está Esc).

**Fase 2 (no está hecho):** crear una respuesta nueva directo desde "Ninguna respuesta tiene «…»", y editar la resaltada en un gesto (hoy "Editar" abre la lista filtrada y hay que tocarla).

---

## 🔗 Respuestas rápidas compartidas entre líneas

Una empresa con dos líneas (AgendaCool tiene dos) capturaba sus respuestas en cada una y las mantenía iguales a mano. Ahora el owner elige qué líneas comparten, y lo que se edita en una se ve en todas al instante. Se entra por la franja de arriba del editor (⚡ o "Editar" del `/`): "Compartir" y, si ya comparte, "Gestionar".

### Un catálogo, no copias que se mantienen iguales
Las líneas que comparten leen y escriben **la misma colección**: `{accounts}/{aid}/quick_response_catalogs/{cid}/items/{id}`, con la misma forma de doc que `quick_responses`. Sincronizar copias se descartó: conflictos si dos editan a la vez, réplicas que fallan a medias, adjuntos duplicados y apps viejas editando una copia que nadie replica.
- **Una línea sin compartir sigue exactamente como antes** (`whatsapp_sessions/{sid}/quick_responses`). No hubo migración.
- **`QuickResponsesLocation`** (`lib/core/utils/quick_responses_location.dart`, tests en `test/quick_responses_location_test.dart`) **es el único lugar que arma esas rutas**, en Firestore y en Storage. El catálogo, el editor y sus adjuntos salen de ahí. **Nunca armar a mano la ruta de `quick_responses`:** en una línea que comparte esa colección está vacía y las reglas no dejan escribirla.
- **El editor exige el catálogo** (`openQuickResponsesEditor(catalog:)`), porque el catálogo sabe dónde viven hoy las respuestas. `ChatsScreen` lo muda (`retarget`) en `didUpdateWidget` cuando cambia el `quick_responses_catalog` de la línea en la lista en vivo del dispatcher: el `/` pasa a lo nuevo sin reabrir la sesión.
- **Un editor abierto cuando se comparte no guarda** (`_moved`): su adjunto ya subió a la carpeta vieja y la colección vieja ya no acepta escrituras. Con la lista a la vista se pasa solo a lo nuevo; con una respuesta abierta avisa y hay que cancelar.
- Un catálogo de una sola línea es válido, y la app lo trata como "sin compartir".

### Lo hace el backend, en este orden (`quickResponseCatalogService.ts`)
`POST /quick-responses/share {fromSessionId, sessionIds, dryRun?}` y `POST /quick-responses/unshare {sessionId}`, **sólo el owner** (tocan varias líneas a la vez). Las reglas puras y sus tests viven en `quickResponseCatalogs.ts` / `.test.ts`.
1. **La invariante:** `sid ∈ catalog.sessionIds ⟺ session.quick_responses_catalog == cid`. Siempre se escriben juntos, en una transacción, y sólo el backend los escribe (las reglas lo niegan a la app).
2. **Primero el cambio de catálogo, después la copia.** La transacción apunta las líneas al catálogo y anota `pending.{sid} = join`. Desde ahí las reglas niegan escribir en la colección propia, así que lo que alguien edite mientras se copia no se pierde. Después se copian sus respuestas: se crean **con el mismo id**, se salta un id que ya existe (así repetir la copia no pisa una edición) y recién al final se borran de la colección propia.
3. **Juntar sin duplicados** (`planJoin`). Una respuesta idéntica (título y texto plegados, tipo de adjunto y **md5** de Storage, porque la misma foto en dos líneas tiene URLs distintas) no se copia. Si tiene el mismo título pero otro contenido, quedan las dos y la hoja lo avisa antes de confirmar. Lo que entra va después de lo que ya había.
4. **Los adjuntos se copian en el servidor** (`file.copy`) a `{accounts}/{aid}/quick_response_catalogs/{cid}/`, con un token nuevo. **Esa carpeta está fuera de la de cualquier sesión a propósito:** eliminar una línea borra su carpeta entera, y la foto compartida se rompería en las demás. Los archivos viejos de la línea no se borran al copiar (un envío en curso los usa): se van cuando se elimine la línea.
5. **`dryRun` es la única implementación del plan.** La app sólo muestra lo que devuelve, sin duplicar la regla de duplicados.
6. **Dejar de compartir** saca a la línea (`pending = leave`) y le copia todo el catálogo a su colección propia, adjuntos incluidos. Nunca escribe en una lápida.
7. **Un reinicio a mitad no pierde nada:** `resumeQuickResponseCatalogs()` corre al arrancar y en el barrido de 15 min. Termina los `pending`, purga catálogos sin líneas y saca de la lista a una línea que ya no apunta al catálogo. Si una copia falla, también se reintenta a los 30 s.
- Un candado en memoria por cuenta serializa compartir, dejar de compartir, eliminar y el barrido (proceso único, como la presencia).
- v1: una línea que ya comparte con otras no se pasa a otro grupo sin dejar de compartir antes (`in_other_catalog`).

### Reglas (`rules-tests/`, *respuestas rápidas compartidas entre líneas*)
- **Usa el catálogo quien vea alguna de sus líneas:** el owner, el de acceso total, o un restringido con permiso a una de ellas (`canUseCatalog`: `access.sessions.keys().hasAny(sessionIds)`). Ese mismo puede editarlo, aunque el cambio se vea en líneas que él no ve: el editor lo dice ("el cambio se ve también en…").
- El doc del catálogo no lo escribe nadie desde la app, y nadie cambia `quick_responses_catalog` en la sesión: si se pudiera, un restringido se metería a un catálogo ajeno sumando su línea.
- **Una línea que comparte no escribe en su `quick_responses`** (también el owner): es lo que protege la copia del paso 2 y lo que hace inofensiva a una app vieja.
- Un catálogo sin líneas se está purgando: se lee, pero no se escribe.

### Eliminar una línea que comparte
El diálogo de eliminar pregunta qué hacer con las respuestas compartidas: **"Dejarlas en «Sucursal 2»" viene marcado**, y "Borrarlas también" es la elección explícita (tests en `test/delete_session_dialog_test.dart`). No deja eliminar hasta saber con quién comparte, y si no lo puede averiguar, elimina con la opción por defecto.
- Viaja como `quickResponses: 'keep' | 'delete'` en `/sessions/delete`; cualquier otro valor (o una app vieja que no lo manda) es `keep`. Se guarda en la lápida (`deleting_quick_responses`) y lo aplica el job (`detachSessionFromCatalog`) antes de borrar el doc, así que sobrevive a un reinicio.
- `keep` sólo saca a la línea; si era la última, el catálogo se purga. `delete` deja al catálogo sin líneas y lo purga: las otras quedan sin respuestas.
- El doc vacío que borra un cambio de número (`dropEmptySessionDoc`) también sale de su catálogo.

### Apps viejas
Una app anterior a esta función lee la colección propia: en una línea que comparte la ve **vacía** y no puede escribir. Es un fallo visible y seguro; lo peligroso sería mostrar un precio viejo que el operador le mande al cliente. Antes de confirmar, la hoja dice cuántos dispositivos del equipo con acceso a esas líneas tienen una versión anterior (`devices.app_version` < `MIN_BUILD_SHARED_QUICK_RESPONSES`, vistos en los últimos 60 días). **Esa constante se fija con el build del release que trae esta función.**

**Despliegue:** backend → reglas → app. Ninguna consulta nueva necesita índice compuesto.

**Fase 2 (no está hecho):** elegir respuesta por respuesta en qué líneas aparece (la dirección de cada sucursal), compartir etiquetas (los chats guardan `labelIds` de su propia sesión) y pasar una línea de un grupo a otro sin dejar de compartir antes.

---

## 💬 Escribir primero (chat con un número que nunca escribió)

El FAB de la lista de chats abre `NewChatSheet`: bandera + código de país a la izquierda, número nacional a la derecha. El operador escribe **sus 10 dígitos de siempre** y nosotros armamos el E.164.

**El país por defecto sale del número de la propia sesión** (`countryForE164(sessionId)`): un cliente mexicano abre el panel ya en 🇲🇽 y uno colombiano en 🇨🇴, sin configurar nada. La bandera va SIEMPRE junto al `+52` porque en Windows el emoji no renderiza y el código tiene que seguir diciendo todo.

### El campo se limpia solo (`normalizeTyped`, `lib/core/utils/phone_input.dart`)

Quien ya sabe de códigos los pega incluidos; quien no sabe, no los pone. Las dos formas funcionan porque el campo guarda **siempre** el número nacional pelado y quita lo que sobre, avisando qué quitó: `+52`, el `521` legacy, el `549` argentino, el `0` de marcado nacional. Pegar un `+57` estando en 🇲🇽 mueve el selector a Colombia solo.

**Manda el largo, no el prefijo.** Un número que ya cabe en el rango nacional del país se respeta intacto aunque empiece con los mismos dígitos que su código de país — sin esa regla, un `5212345678` mexicano legítimo perdería sus primeros dígitos. Cuando nada encaja, no tocamos nada: preferimos que el operador vea su número raro a recortárselo por nuestra cuenta. Las reglas viven en `test/phone_input_test.dart`; es lógica sutil y silenciosa cuando falla.

### `onWhatsApp` es la fuente de verdad, no una tabla de prefijos

`POST /resolve-contact` verifica el número **antes** de abrir el chat. Es obligatorio, y cierra dos fallas que terminan igual: el operador esperando una respuesta que nunca va a llegar.

1. **Número sin WhatsApp:** el envío se acepta, el eco vuelve, se crea el chat doc con el mensaje adentro y su palomita ✓. Todo parece bien. Nunca llega nada.
2. **México/Argentina:** hay cuentas registradas como `521` y otras como `52`, y desde afuera no se puede saber cuál. Si mandamos a la variante equivocada, el eco vuelve con el JID que WhatsApp considera bueno y el mensaje se guarda en **otro chat doc** del que la app está mostrando: el operador ve su mensaje desaparecer.

Ninguna se arregla con una tabla de prefijos más lista. Se arreglan preguntando: `onWhatsApp` devuelve el JID canónico (`node.attrs.jid` del USync) y omite de la lista a los que no existen. Mismo principio que `resolveWaVersion()` — **no adivinamos, preguntamos**.

- **`onWhatsApp` es variádico y lo aprovechamos:** `waNumberCandidates()` arma las dos variantes y ambas viajan en **una sola** consulta USync. Cuál existe deja de ser decisión nuestra.
- **El `chatId` que abre la app es el que devolvió WhatsApp**, no el que se tecleó: es el mismo bajo el que `saveMessageToFirestore` guardará el eco, así que pantalla y Firestore no pueden desincronizarse.
- **Si ya existe chat bajo el id hermano, gana el hermano.** Abrir el canónico partiría el historial en dos. `performSendMessage` lee el `remoteJid` guardado en ese doc, así que el envío sigue saliendo por donde ya salía.
- **Rate limit de 20/min por sesión.** Consultar números en masa es la firma de un spammer y WhatsApp banea por eso; el costo lo pagaría la cuenta del cliente. Sólo se consulta con acción explícita del operador, **nunca por tecla**.

### El chat no existe hasta que se manda el primer mensaje

`NewChatSheet` **no escribe nada en Firestore** y el botón dice "Abrir chat", no "Enviar": abrimos la conversación vacía (`selectedChatPhone`) y el operador escribe con el composer de siempre. El doc lo crea el eco del primer saliente, como cualquier otro chat. Si se arrepiente y no escribe, no queda basura en la lista.

Por eso el toggle de IA del chat abierto usa `set(merge)` y no `update`: en un chat recién abierto todavía no hay doc, y un `update` sobre un doc inexistente tira excepción.

---

## 🔎 Buscar un chat pegando el número (cola de dígitos)

El operador copia el número de WhatsApp Web, de un correo o de otro CRM y lo pega en el buscador. Lo pegado viene en E.164 con separadores y **sin el `1` móvil mexicano** (`+52 55 1234 5678`); lo guardado es el JID pelado (`5215512345678`). Como texto plano no coincide **nada**: ni el `+`, ni los espacios, ni el `521`. El chat existía y la búsqueda decía que no.

**No se comparan números, se compara la cola de dígitos** (`lib/core/utils/phone_search.dart`). Se le quita al término todo lo que no sea dígito y se toman los **últimos 10** — el nacional más largo de la región. Eso deja fuera el código de país y el prefijo móvil sin tocar el número en sí, así que las dos formas colapsan en la misma cadena y da igual cuál de las dos esté guardada.

- **10 es un techo, no un largo.** Un número más corto usa todos sus dígitos (`min(10, los que haya)`); nunca se rellena. Brasil móvil tiene 11 con la nona: recortarle el dígito de área no rompe nada, la cola sigue siendo un sufijo del guardado, que es lo único que la comparación necesita.
- **Es `contains`, no `endsWith`**, para que escribir a mano los primeros dígitos siga encontrando. Con 10 dígitos la distinción es teórica.
- **El guard `_phoneLike` es lo que evita inundar la lista.** Sólo se interpreta como teléfono lo que es dígitos + puntuación (`+ - ( ) . espacio`) con al menos un dígito. Sin él, buscar "Ana 2" daría una cola de `2` que coincide con casi todos los chats. Si hay letras, se busca como texto contra nombre y nota, igual que siempre.
- **La cola se calcula una vez por build de la lista, no por chat.** Se compara contra `phoneNumber` y también contra `contactName` (hay contactos guardados con su propio número como nombre); la nota conserva su búsqueda de texto literal.
- Las reglas viven en `test/phone_search_test.dart`. Es lógica silenciosa cuando falla: si se rompe, la búsqueda no da error, sólo dice que el chat no existe.

---

## 📞 Copiar el número de un contacto (para pegarlo en un CRM)

Tocar el número en *Info. del contacto* copia **`+525561642726`**: código de país y número, sin separadores y sin el `1` móvil mexicano, como lo copia WhatsApp. El operador lo pega en su CRM (AgendaCool) y el CRM arma el link `wa.me`. Tocar el nombre copia el nombre: cada línea tiene su propio `GestureDetector` (antes uno solo envolvía las dos y el nombre copiaba el teléfono). Tests en `test/contact_info_header_test.dart`.

**Hasta el 01-dic-2026 se copiaban los últimos 10 dígitos.** Con un mexicano funcionaba, pero AgendaCool le pone `+52` a todo número sin `+`: un cliente de EE.UU., Colombia o Cuba terminaba en un link mexicano que no es de nadie, sin ningún aviso. Con el `+`, el CRM sabe de qué país es.

- **`phoneToCopy` (`phone_input.dart`, tests en `test/phone_input_test.dart`) es el único lugar que arma ese texto.** Todo lugar nuevo que copie un teléfono pasa por ahí.
- **Compacto, sin espacios.** Un generador de `wa.me` que no limpie espacios se rompe con `+52 55 …`. El encabezado del panel lo muestra agrupado con `displayPhone` para leerlo, y el aviso dice exactamente lo que se copió.
- **Sólo sobra el `1` mexicano.** El `9` argentino se conserva, aunque `displayPhone` lo esconde: es parte del número internacional de un celular de Argentina y `wa.me` sin él no llega. No unificar las dos funciones.
- **Un LID sin resolver no se copia.** Si el backend no supo el teléfono de un contacto `@lid`, usa el LID como id del chat (`saveMessageToFirestore`). Esos dígitos no son un teléfono: el panel dice "WhatsApp no compartió su número" y no copia nada. Se reconoce porque el `remoteJid` del chat es `<chatId>@lid`. Un LID ya resuelto deja el teléfono como id y ése sí se copia.
- **Pendiente en AgendaCool:** su `PhoneInput` sólo reconoce 15 países y Cuba (+53) no está. Pegar `+53…` no detecta el país y el número no se guarda, sin que el formulario avise.

---

## 📇 Nombres de agenda (sesiones QR)

El chat muestra el nombre con que el operador guardó al cliente en la agenda del teléfono (`contactName`). Hasta el 13-dic-2026 eso fallaba "a veces": en una sesión de producción sólo 472 de 2 819 chats tenían nombre. **El nombre de perfil de WhatsApp (pushName) se ignora a propósito**, por decisión de producto.

**WhatsApp manda la agenda completa una sola vez** (app state `critical_unblock_low`, un `contactAction` por contacto), y después sólo los cambios. Cuatro cosas la perdían:
- **Vivía en RAM:** cada redeploy la borraba, y desde ahí todo chat nuevo de un contacto guardado antes nacía sin nombre.
- **Al vincular a veces ni llegaba.** Si el historial no llega en 20 s, Baileys rc.9 pasa a Online sin la sincronización inicial del app state (*Timeout in AwaitingInitialSync*). La firma en `creds.json` es `accountSyncCounter: 0`, sin `processedHistoryMessages` y sin `app-state-sync-version-critical_unblock_low.json`. La agenda llegaba recién cuando alguien guardaba un contacto en el teléfono.
- Cuando sí llegaba, el buffer de Baileys fundía la agenda de las conversaciones existentes dentro de `messaging-history.set`, que no escuchamos.
- Un contacto que llegaba como `@lid` se guardaba bajo el LID, mientras su chat vive bajo el teléfono.

- **La agenda se guarda en disco**, en `auth_info/{sessionKey}/contacts.json`, junto a las llaves. Es estado del dispositivo vinculado: sobrevive a los redeploys y muere con la vinculación (eliminar, retirar duplicados, cambiar de número). Cero Firestore. El guardado **nunca crea la carpeta**: una sesión retirada no puede resucitar su `auth_info`.
- **Una vez por vinculación se pide el snapshot** (`captureFullAgenda`, 60 s después del primer `open`). Borra la versión local de `critical_unblock_low` y re-sincroniza, igual que Baileys ante un error de LTHash, y llega un `contacts.upsert` con todos los contactos. Así se recuperaron las sesiones vinculadas antes del cambio sin re-escanear. **Si el snapshot falla se restaura la versión anterior**, para no cortar los cambios sueltos, y se reintenta en el próximo arranque. `snapshotAt` en el archivo marca que ya se hizo. Al terminar, un barrido aplica los nombres.
- **Cada entrada se guarda bajo su teléfono y su LID.** El teléfono sale del `pnJid`, del id o del store LID de Baileys (`getPNForLID`, local). **Nunca se alimenta el mapa LID global con el teléfono de la agenda:** si viniera en la otra forma (52 vs 521), los mensajes nuevos irían a otro chat.
- **Se lee con `lookupAgendaName`, nunca con `contactNames.get(id)`.** Busca el id del chat, el LID del `remoteJid` y el número hermano 52/521. Lo usan el guardado de mensajes y `/resolve-contact`.
- **Hasta 50 cambios** (guardar o renombrar en el teléfono) van con `update` directo a los chats posibles, sin leer la colección. **Más** (snapshot) van con un barrido de los chats (`select`), que escribe sólo lo distinto. Siempre `update`, nunca `set(merge)`: un chat borrado no renace. Antes cada contacto guardado leía la colección entera.
- **Sólo el socket principal de una sesión QR.** La línea anterior no escribe nombres. Cloud API usa `contactNames` como caché de nombres de perfil (ver *☁️ Cloud API*).
- **Lo que no se detecta:** borrar un contacto del teléfono. Baileys entrega la operación REMOVE igual que un SET con el nombre viejo, así que el nombre se queda.
- Reglas en `contactBook.ts` (tests en `contactBook.test.ts`); disco, Firestore y snapshot en `contactBookService.ts`.

**Fase 2 (no está hecho):** mostrar el nombre de perfil como respaldo («~Ana») en un campo propio que nunca pise el de agenda, y editar el contacto de la agenda desde WhatHero (`chatModify({contact})`).

---

## 🖼️ Fotos de perfil de los contactos

Cada contacto era un círculo aqua con su inicial. Ahora la lista, el encabezado del chat y la info del contacto muestran su foto de WhatsApp, cuando la tiene y es visible para el número del negocio (muchos la ocultan: ahí sigue la inicial). Lo pidió el producto para que el operador reconozca a sus clientes como en WhatsApp.

### Se copia a Storage, no se enlaza
`sock.profilePictureUrl` devuelve una URL de `pps.whatsapp.net` firmada que **caduca** y, casi seguro, **sin CORS**: en web (CanvasKit) no se pintaría. El backend la baja y la sube a `{accounts}/{aid}/whatsapp_sessions/{sid}/chats/{chatId}/profile/thumb.jpg` (96 px, lista y encabezado) y `full.jpg` (640 px, info y visor), con `Cache-Control: private, max-age=31536000`.
- **Dentro de `chats/{chatId}/` a propósito:** `/delete-chat` y la eliminación de la sesión la borran sin saber que existe.
- **Dos tamaños porque en móvil `Image.network` no tiene caché de disco:** un arranque en frío con 15 filas baja ~75 KB en vez de ~900 KB. No hizo falta `cached_network_image`.
- **Rutas fijas y token nuevo en cada subida:** la URL cambia con cada foto, así que ninguna caché sirve la anterior y no se acumulan versiones.

### En el doc del chat va sólo un token
`profilePhoto: {token, hash, checkedAt}`. Sin `token` = no hay foto visible. La app arma la URL con la misma ruta (`contactPhotoOf`, `lib/core/utils/contact_photo.dart`; tests en `test/contact_photo_test.dart` y `contactPhotos.test.ts` comparan **la misma URL literal**: si una ruta cambia, la otra también).
- **Por qué no la URL:** `_listenChats` baja la colección entera; dos URLs serían ~1,5 MB más por carga en una sesión de 3 000 chats. Y las reglas dejan a cualquier miembro escribir campos del chat: con un token (validado como UUID) lo peor que puede hacer es que se vea la inicial, no que la app cargue una imagen de otro sitio.
- **La ruta sale del id del doc, nunca de `phoneNumber`:** un chat que nació como LID conserva el LID en ese campo.
- El bucket es el de `Firebase.app().options` en la app y `FIREBASE_STORAGE_BUCKET` (default el mismo) en el backend. Si Railway apuntara a otro bucket, ninguna foto cargaría.

### Cuándo se pregunta (`contactPhotoService.ts`, reglas puras en `contactPhotos.ts`)
Consultar fotos en masa desde un dispositivo vinculado es la firma de un scraper, y el bloqueo lo paga el número del cliente. **Sólo se pregunta por chats que existen**, de a una (≥2 s entre consultas), con tope de 300 revisiones al día por sesión.
- **Disparadores:** un mensaje guardado (entrante o saliente, en `saveMessageToFirestore`, tras el `set` del chat), un operador que abre el chat (la presencia, ver *👥 Presencia del equipo*) y el aviso de WhatsApp `contacts.update {imgUrl: 'changed' | 'removed'}` (hasta ahora se descartaba porque `extractContactInfo` exige `name`). El id del aviso puede ser un LID y se resuelve con `resolveChatIdForJid`, igual que un mensaje.
- **Al conectar,** una vez por proceso y 60 s después (para no competir con el backlog), los 50 chats más recientes. Es lo que eligió el producto: la parte de arriba de la lista con foto desde el primer día, el resto conforme hay actividad. **No recorrer la lista entera.**
- **TTL:** 3 días con foto, 7 sin foto (casi siempre está oculta). Un aviso de "cambió" se salta el TTL pero no más de una vez cada 10 min por chat. "Quitó" no consulta nada: borra nuestra copia.
- **Una revisión:** preview → misma huella (`hash`) que la guardada: sólo se anota `checkedAt`. Otra huella: también el tamaño completo, se suben los dos y se escribe el token nuevo.
- **Errores** (el código del IQ viene en `err.data`): 401/404 = sin foto visible; 429 = pausa la sesión entera 60 min con un log `⚠️`; lo demás (timeout, conexión) reintenta ese chat en 30 min.
- El doc del chat se lee **una vez por chat y arranque**; después vive en memoria (≤5 000 chats por sesión).
- **Cloud API no expone la foto de los clientes:** esas sesiones se quedan con la inicial y no consultan nada. La línea anterior de un cambio de número tampoco.

### Lo que no se puede romper
- **Sólo `update` sobre el chat, nunca `set(merge)`:** un chat borrado mientras se revisaba no puede renacer.
- **Si el contacto oculta o quita su foto, dejamos de mostrarla:** se anota sin token y se borran los archivos.
- **Contador por chat contra `/delete-chat`:** `forgetContactPhoto` lo sube antes de borrar la carpeta, y una revisión que lo ve cambiar no escribe y borra lo que alcanzó a subir.
- **Consolidación de LID:** la foto no viaja al chat del teléfono (sus archivos viven en la carpeta del LID). Se borran **sólo** `profile/thumb.jpg` y `full.jpg` del LID, nunca `chats/{lid}/`: los mensajes movidos siguen apuntando a su media ahí. El chat del teléfono la vuelve a pedir.
- El hash compara los bytes del preview. Si algún día WhatsApp sirviera bytes distintos para la misma foto, se resubiría en cada revisión (el log diría "foto actualizada" una y otra vez): ahí habría que comparar la ruta de la URL sin la query.

### En la app
- **`ContactAvatar`** (`lib/core/widgets/contact_avatar.dart`): la inicial siempre debajo, la foto encima (`gaplessPlayback`, sin `errorBuilder` visible). Si no carga, se ve la inicial. No usar `cacheWidth` en la chica: en móvil se bajaría dos veces.
- **Lista:** el token se lee en `_buildChatTile`, que ya llama a `data()` una vez por fila construida. **Nunca en los contadores, los filtros ni `navOrder`.**
- **Encabezado del chat (`ChatHeaderTitle`):** foto + nombre + subtítulo de la IA. Tocarlo abre la info del contacto, como en WhatsApp. **En celular (<600 dp) el ⓘ se quitó:** con la foto, al nombre le quedaban ~22 dp junto a las flechas de la cola. En escritorio el ⓘ se queda.
- **Info del contacto:** la foto chica (ya en memoria por la lista) debajo de la grande; tocarla abre `FullscreenImage` **sin botones de guardar ni copiar** (el enlace lleva un token que sirve para siempre a quien lo reciba). `FullscreenImage` (`widgets/fullscreen_image.dart`) es el mismo visor de las fotos del chat.

**Despliegue:** backend → app. Sin reglas ni índices nuevos; las apps viejas ignoran `profilePhoto`.

**Fase 2 (no está hecho):** foto en la sección "Mensajes" del buscador, en las tarjetas de seguimiento y en "Para ti" (con un lookup sobre `_chats.value` que llame `data()` sólo a los docs encontrados), y la foto en los push.

---

## 📋 La lista de chats sólo se pinta con lo que confirma el servidor

Al pasar de una sesión a otra desde *Mis Cuentas*, la lista aparecía medio segundo con **puros chats pendientes**, todos con su badge naranja, y después se completaba en orden. El operador creía tener una montaña de chats sin contestar.

**Un listener nuevo de Firestore entrega primero lo que haya en el caché local, y ese caché no es "la colección un poco vieja": son los docs que OTROS listeners dejaron ahí.** El badge de cada tarjeta de *Mis Cuentas* (y de cada fila del selector de cuenta) escucha `chats where unresponded_count > 0`, y sigue vivo mientras se cierra la animación al cambiar de cuenta. El primer snapshot de `orderBy('lastMessageTimestamp')` traía exactamente los pendientes. En web pasa en cada entrada (caché en memoria: al soltar un listener, sus docs se borran). En móvil el caché persiste y lo que se veía primero era la lista de la última visita, con contadores viejos.

- **`holdCacheUntilServer`** (`lib/core/utils/hold_cache_until_server.dart`, tests en `test/hold_cache_until_server_test.dart`) retiene los snapshots `fromCache` hasta el primero del servidor. Desde ahí pasa todo, también el `fromCache` de una caída de red.
- **Exige `includeMetadataChanges: true`.** Si el caché ya estaba completo, el servidor sólo confirma metadata, y sin esa opción ese aviso no llega nunca: la lista se quedaría los 2 s en el spinner (la misma trampa que `ReplyCollisionDetector.settle`). Costo aceptado: un rebuild extra de la lista cuando el servidor confirma cada escritura de este dispositivo (Listo, etiqueta, nota, IA) y en cada cambio de conectividad.
- **Margen de 2 s.** Si el servidor no contestó (sin conexión), se pinta lo guardado; si llega después, actualiza. En móvil, abrir en frío muestra hasta 2 s de spinner en vez de la lista vieja al instante. Es a propósito: la lista vieja con contadores viejos es la que asusta.
- **Arreglar el badge no bastaba.** Cualquier otro listener sobre `chats`, de hoy o futuro, y el caché persistente de móvil reproducen lo mismo. La defensa va en quien pinta.

### Nunca un `.snapshots()` dentro de `build`
La lista creaba su stream en `build()`. `StreamBuilder` ve un stream distinto en cada rebuild y se re-suscribe: cada tecla del buscador, cada chat abierto, cada cambio de filtro. En web, soltar el listener borra sus docs del caché, así que cada re-suscripción volvía a empezar del caché parcial y a pedirle al servidor la colección entera.
- **La lista se escucha una sola vez, en `initState`** (`_listenChats`), y se pinta con un `ValueListenableBuilder` sobre `_chats`. No con un `StreamBuilder` sobre un stream guardado: `_buildChatsList()` se monta en dos ramas (móvil / escritorio) y al cruzar los 600 px se monta de nuevo, y un stream no se puede escuchar dos veces.
- **El badge de *Mis Cuentas*** (`_PendingChatsBadge`) crea su stream en `initState` por lo mismo. Tiene `didUpdateWidget` porque las tarjetas no llevan key y una puede reusarse para otra sesión.
- **La conversación (`MessagesView`) también:** su stream se creaba en `build`, y cada `setState` de la vista (enviar, el modo interno, la IA, el selector `/` en cada tecla) soltaba el listener de los mensajes y abría otro. Ahora `_messagesStream()` lo cachea por límite: sólo paginar o saltar a un mensaje (que suben `_messageLimit`) abren uno nuevo.
- Quedan streams de un solo doc creados en `build` (el doc de la sesión en el AppBar, el del chat abierto). No parpadean porque ese doc ya vive en el caché de otro listener. Una lista nueva va como `_chats`.

---

## 📥 Pendientes / Listos (la bandeja como lista de trabajo)

"Listo" siempre sacó el chat de *Pendientes*, pero la lista volvía a *Todos* en cada montaje: nadie trabajaba ahí y "Listo" sólo apagaba el badge. Ahora la vista elegida se recuerda y existe *Listos*, para que un operador vacíe *Pendientes* como bandeja de trabajo (inbox zero).

### La vista y los chips se combinan
El primer elemento de la fila de filtros es un **desplegable con la vista** (`InboxViewDropdown`: Todos / Pendientes / Listos, tests en `test/inbox_view_dropdown_test.dart`), siempre resaltado. Los chips de al lado (*Con notas*, etiquetas) filtran **dentro** de ella: *Pendientes* + VIP = los pendientes con VIP. Es lo que cualquiera espera al ver un desplegable junto a chips; con el chip reemplazando a la vista, "Pendientes ▾ · VIP" habría mostrado VIPs ya atendidos.
- **Seguimiento es la excepción: ignora la vista** (`chatIsVisible`). El agente encola chats cuyo último mensaje fue ayer sin importar quién habló al final, así que la cola mezcla pendientes y listos: combinada con Pendientes perdería parte, y su chip (que cuenta la cola entera) prometería chats que no se ven. Mientras está activo, el desplegable se ve atenuado; elegir una vista sale de Seguimiento.
- **Los contadores dicen lo que vas a ver:** *Con notas* cuenta dentro de la vista; Pendientes (en la píldora sólo con esa vista: al lado de "Todos" se leería como el total) y Seguimiento cuentan toda la sesión.
- **Tocar el chip activo lo apaga** (`_toggleChip`): ya no hay chip "Todos" al cual volver.
- **Los textos vacíos nombran la vista** ("Ningún chat pendiente tiene la etiqueta VIP") y "Ver todos" conserva el chip: sin VIP pendientes, muestra todos los VIP.

### Pendiente o Listo

**Listos es la otra mitad de Todos, no un estado propio.** Un chat es Pendiente (`unresponded_count > 0 || marked_pending`) o Listo; no hay punto medio. Pasa a Listos si responde un humano o la IA, o con "Listo". Vuelve a Pendientes cuando el cliente escribe y nadie le contesta. Sin campo nuevo, sin backend y sin backfill. **`isChatPending` (`lib/features/chat/chat_filter.dart`) es la única definición de pendiente**: estaba copiada en cuatro lugares, y si una se separa un chat queda en los dos filtros o en ninguno. Reglas en `test/chat_filter_test.dart`.

- **Con texto en el buscador, la vista no acota** (`matchesInboxView(searching:)`). Son estados, no criterios: con Pendientes como vista guardada, buscar a un cliente ya atendido decía que no existía. *Con notas* y las etiquetas sí acotan, como siempre.
- **La vista se guarda por usuario** en `users/{uid}/prefs/ui.chat_inbox_view` (`'todos' | 'pendientes' | 'listos'`), para todas sus sesiones y dispositivos (`UserPrefs`, `user_prefs_service.dart`). Los chips no se guardan: son consultas del momento, y una etiqueta es de una sesión. Un valor desconocido abre en Todos, y Todos es el default: nadie actualiza la app y ve "desaparecer" sus chats.
  - **No va en `users/{uid}`:** ese doc respalda los custom claims (`memberOfAccounts`) y sólo lo escribe el backend. `prefs/ui` tiene su propia regla (cada quien el suyo) y su test en `rules-tests/`. La raíz `users` es compartida entre dev y prod, así que la vista también: es inocuo.
  - **Se carga en `AccountContextService.initFor`**, en paralelo con `users/{uid}` y con tope de 2 s: la lista abre directo en la vista guardada, sin pasar un instante por Todos. Es un listener: un cambio en otro dispositivo se sigue solo. `clear()` lo suelta en el logout para que el siguiente usuario no herede la vista.
  - **Reglas antes que la app** (`firebase deploy --only firestore:rules`). Si la app llega primero no se rompe: abre en Todos y loguea `[UserPrefs]`.
- **"Listo" y "Pendiente" llevan Deshacer** (`showUndoSnackBar`, tests en `test/undo_snack_bar_test.dart`). En Pendientes y Listos el chat se va al instante, y un swipe sin querer no puede ser un viaje sin retorno.
  - **Un SnackBar con acción no se cierra solo:** Flutter lo deja fijo por default (`persist ?? action != null`). Sin `persist: false`, Deshacer quedaba pegado y el teléfono nunca se marcaba leído. El "Reintentar" rojo de la IA (`_showAiError`) tenía el mismo bug.
  - **El teléfono se marca leído al cerrarse el aviso sin Deshacer**, no antes: si se deshace, el chat sigue pendiente y tiene que seguir en negrita allá. Cerrar la pestaña en esos 4 s lo deja en negrita hasta la próxima respuesta. Aceptado.
  - **Deshacer restaura con `increment(prevCount)`**, no con el valor previo: un mensaje que entró en esos segundos se suma en vez de pisarse.
  - **Un aviso nuevo reemplaza al anterior** (`hideCurrentSnackBar`), que se confirma: cinco "Listo" seguidos no son 20 s de avisos en fila.
- **Pendientes vacío dice "Bandeja limpia" y ofrece "Ver todos"**, igual que Listos vacío: con la vista guardada, quien entra y ve la pantalla vacía tiene que poder salir sin buscar el desplegable.

**Pendiente conocido:** el badge de *Mis Cuentas* cuenta sólo `unresponded_count > 0` (ignora `marked_pending`), así que puede diferir del contador de Pendientes.

**Fase 2 (no está hecho):** "Listo" dentro del chat abierto, para cerrar un "gracias 👍" sin volver a la lista (ver *Recorrer chats*).

---

## ⇅ Recorrer chats sin volver a la lista (cola congelada)

Revisar la bandeja de ayer costaba dos gestos por chat: back a la lista, encontrar dónde te quedaste, entrar al siguiente. Encontrar dónde te quedaste era el caro, porque **la lista se mueve debajo de los pies**: la ordena `lastMessageTimestamp descending`, así que contestar un chat lo manda al puesto 1, y en *Pendientes* además lo saca del filtro al poner `unresponded_count: 0`. La referencia visual se evapora justo por haber hecho el trabajo.

Por eso el stepper del AppBar (`ChatNavStepper`, ↑ 4/12 ↓) **no camina la lista viva**. Camina `_navQueue`: una **foto** del orden filtrado, copiada en `_openChatFromList` en el momento de entrar desde la lista.

- **Congelada es la característica, no un atajo.** Contestar reordena y filtra la lista real; la cola no se entera y tu posición sobrevive. ↑ te devuelve al chat que acabas de contestar **aunque ya no figure en el filtro**, porque la cola conserva a los que salieron.
- **Sale del mismo `filteredChats`** que pinta la lista ([`chats_screen.dart`](lib/features/chat/chats_screen.dart)), o sea con vista + chip + búsqueda ya aplicados: funciona igual en *Todos*, *Pendientes*, *Listos*, *Seguimiento*, *Con notas* y cualquier etiqueta, sin código por filtro.
- **Sin cola no hay flechas.** Abrir por push, desde la galería de medios, desde un hit de la sección "Mensajes" o con "Nuevo chat" limpia la cola: ninguna de esas aperturas es una posición dentro de una secuencia, y un `4/12` ahí sería mentira. El guard `_hasNavQueue` exige además que el cursor apunte al chat abierto.
- **Cambiar de vista o de chip a mano** (`_setInboxView`, `_toggleChip`) la limpia — la secuencia que recorrías ya no es la que se ve. Que *Seguimiento* se apague solo (cuando el agente vacía la cola) **no** la limpia a propósito: el usuario no cambió de contexto, y es justo el momento en que perder las flechas dolería.
- **La geometría manda sobre la semántica:** la lista es reciente↑ / antiguo↓, así que ↓ avanza hacia lo más viejo. Chevrones verticales, no flechas ←→.
- **El contador es la mitad del valor y no cuesta nada.** Responde el "¿dónde me quedé?" que era el dolor original y comunica sin palabras que recorres una secuencia congelada. `_navQueue.length` cuenta una lista en RAM que salió del `snapshot` que la lista **ya** tenía suscrito: cero lecturas extra a Firestore.
- **La cola guarda sólo `d.id`, nunca un campo del documento.** Se arma en cada build de la lista —que rebuildea con cada mensaje entrante— y recorre *todos* los chats, no los ~10 que el `ListView` construye perezosamente. Leer un campo obligaría a `d.data()`, que reconstruye el mapa completo del doc en cada llamada: en "Todos" con miles de conversaciones son miles de deserializaciones por mensaje recibido. La primera versión pagaba eso **dos veces por chat** para precargar el nombre del contacto en el tooltip de la flecha; el tooltip se quitó, no valía su precio. El id del doc **es** el número (el backend siempre escribe en `.doc(phoneNumber)`), así que abrir por id abre el mismo chat.
- **Cambiar de chat limpia `_jumpToMessageId`/`_jumpToTimestamp`** (`_clearJumpTarget`): un salto a mensaje pertenece al chat del que salió, y MessagesView intentaría anclar en un id que no vive en la conversación nueva.
- **Borrar un chat lo saca de la cola** y corrige el índice: las flechas no pueden aterrizar en una conversación que ya no existe.

### Los atajos (`ChatNavShortcuts` escucha el teclado, no el foco)

**⌥↑/⌥↓ en Mac, Alt+↑/Alt+↓ en Windows y Linux — y también ⌘↑/⌘↓.** Van con modificador porque las flechas solas ya son del selector de respuestas rápidas del composer. `includeRepeats: false` para que mantener la flecha no atraviese la cola de un tirón.

- **⌘ está atado a propósito.** En Mac la tecla "alt" es Option (⌥), pero mucha gente llama alt a Command; equivocarse no debería costar el atajo.
- **No depende del foco: es un handler de `HardwareKeyboard`, no un `Shortcuts`.** `Shortcuts` sólo oye las teclas que **suben desde el widget enfocado**, y el foco se escapaba del detalle por tres caminos. Los tres dejaban el atajo sordo sin un solo error:
  1. **`unfocus()` sobre un scope manda el foco al scope PADRE.** Con el foco en el `FocusScope` del detalle (el estado normal al abrir un chat), un tap en la conversación lo sacaba por arriba.
  2. **Abrir un chat desde la lista** hace `FocusScope.of(context).unfocus()` sobre el scope de la ruta, que queda por encima del detalle.
  3. **La web mueve el foco sola.** Cuando el DOM pierde el foco (al cerrarse el input de texto, por ejemplo), `View` estaciona el foco de Flutter en la raíz. Cuando lo recupera, se lo da al primer campo enfocable en orden de lectura, casi siempre el buscador de la lista.

  El motor web escucha el teclado en `window`, así que las teclas **llegan igual**; lo que fallaba era a quién se las entregaba el árbol de foco. Hubo dos parches en esa línea: un `FocusScope(autofocus)` y luego "no dejar escapar el foco". Cada uno tapaba un camino y dejaba otro abierto; pelear con el foco de la web es perder. **No volver a colgar este atajo del foco.**
- **Sin el foco para acotarlo, se apaga explícitamente en tres casos:**
  - **Hay una ruta encima** (diálogo, hoja, visor de fotos): `ModalRoute.isCurrent`. Todos los paneles del chat son rutas, así que salen solos.
  - **`enabled: false`**: lo que tapa el detalle **sin** ser ruta. Hoy son dos, ambas en desktop: la galería de medios y la info del contacto cuando no cabe al lado del chat y va encima (`shortcutsEnabled: !_showMediaVault && !(showContact && !contactBeside)`). Al lado del chat la info no tapa nada y las flechas siguen: el panel sigue al chat abierto. **Una capa nueva de ese tipo tiene que apagarlo igual**, o las flechas cambiarán de chat a ciegas debajo de ella.
  - **Escribiendo, las flechas son del texto.** Con el foco en un input que ya tiene texto (`_isEditingText` busca un `EditableTextState` arriba del foco), ⌘⇧↑, ⌘↑ y ⌥↑ llegan al editor: seleccionar hasta el inicio para borrar un párrafo, ir al final, saltar de párrafo. Fue un bug: el operador seleccionaba con ⌘⇧↑, aterrizaba en otra conversación y **perdía lo que llevaba escrito**, porque el borrador muere con el chat (`MessagesView` va con `ValueKey` por chat).
    - **No basta con los modificadores.** En el framework ⌘⇧↑ nunca coincide con el binding de ⌘↑ (`SingleActivator` exige `shift: false`, y el test lo confirma). Pero en Chrome sobre Mac llegaba ⌘↑ a secas, porque el ⇧ se atrasa en el acorde. Devolviendo `false`, el navegador aplica el **evento DOM real** (con su ⇧ verdadero) al `<textarea>`.
    - **Costo conocido y aceptado:** con texto escrito, el atajo no navega hasta que envías o vacías el composer. Navegar ahí tiraba el borrador de todos modos. Sin foco en el input (tocar la conversación hace `unfocus()`) vuelve a navegar aunque haya texto: ahí las flechas no tienen nada que editar.
- **Un test que enfoca a mano lo que el app no enfoca es un test que miente.** El primero pasaba con `autofocus: true` en su `TextField` y por eso no vio nada. El grupo *el foco no manda* de `test/chat_nav_stepper_test.dart` reproduce cada escape: escribir y borrar, tocar la conversación dos veces, foco estacionado en la raíz. También fija los dos apagados: una ruta encima y `enabled: false`.

**Cuidado con el ancho del AppBar:** el stepper comparte fila con la foto y el nombre del contacto (`ChatHeaderTitle`) y el toggle de IA; en celular el ⓘ ya no está (ver *🖼️ Fotos de perfil*). `test/chat_nav_stepper_test.dart` arma ese AppBar con el encabezado real, fija que quepa en un teléfono de 360dp con un nombre largo y que al nombre le queden ≥64 dp con el contador "128/340". Si algo engorda, revienta con un `RenderFlex overflow` o con ese ancho, en vez de degradar el título en silencio.

**Fase 2 (no está hecho):** "siguiente y marcar Listo" en un gesto para el filtro *Pendientes* (un tap accidental cerraría un pendiente real), y auto-scroll de la lista al chat activo en desktop.

---

## ⬅️ El botón atrás (Android y navegador)

Hasta el 12-nov-2026, el atrás de Android con un chat o la galería abiertos **sacaba de la app**. El chat y la galería no son rutas: son estado de `ChatsScreen`, que es la ruta raíz, y la raíz no puede hacer pop. Sólo la flecha del AppBar cerraba el chat.

- **Un solo `PopScope`, el de `ChatsScreen`.** Flutter llama al `onPopInvoked` de **todos** los `PopScope` de una ruta: uno por capa haría dos cosas con un solo atrás (cerrar el chat y además la revisión).
- **`systemBackStep`** (`lib/features/chat/system_back.dart`, tests en `test/system_back_test.dart`) actúa sobre lo que está arriba en pantalla: galería al frente → chat (en móvil, o en escritorio con la revisión detrás) → revisión de seguimiento (Revisar → Campañas → cerrar) → salir. **En escritorio, un chat sin revisión detrás sale de la app como siempre**: es la vista normal y no tiene flecha.
- **El atrás y la flecha hacen lo mismo** (`_closeChat`). Lo que estuviera debajo (lista, galería, revisión) reaparece tal como estaba.
- **Las capas van en un `Stack` de estructura fija** (contenido, revisión, galería; el orden es qué tapa a qué). Antes el `Stack` aparecía y desaparecía con la galería, y en móvil eso recreaba la lista y perdía su scroll.
- **Lo que una ruta hace gratis con lo que tapa, una capa lo hace con `LayerVisibility`** (`ExcludeFocus` + `Offstage`): lo tapado no se pinta, no recibe toques, no anima, el lector de pantalla no lo lee y **suelta el foco**. Sin eso, el teclado del buscador quedaba encima de la revisión, o lo tecleado iba a un campo escondido.
- **Una capa nueva** (algo que tapa la lista o el chat sin ser ruta) entra en ese `Stack` con `LayerVisibility`, en `systemBackStep` y en el `enabled` de `ChatNavShortcuts` si tapa el detalle en escritorio. La galería todavía usa `Offstage` a secas.

**Fase 2 (no está hecho):** que el atrás cierre primero el buscador de la lista.

---

## ↩️ Ir al mensaje citado (tocar la cita de una respuesta)

Tocar la franja "Cliente / hola" de una respuesta lleva al mensaje original y lo resalta, aunque esté a cientos de mensajes, como en WhatsApp. No hizo falta tocar el backend: `quotedMessageId` es `contextInfo.stanzaId`, el `key.id` del original, que es justo el id de su doc en `messages/`.

**Un solo camino para saltar: `_goToMessage`** (`messages_view.dart`). Lo usan la cita, el buscador (`jumpToMessageId`) y la flecha de volver. Hacer el recorrido por fuera dejaría afuera las tres defensas de abajo.

- **`_jumpSeq`: gana el último salto.** Cada salto lo incrementa y todo lo async de un salto viejo se descarta. Antes un guard (`_jumpPreparing`) descartaba en silencio el segundo `_prepareJump`, y si el primero terminaba en "no encontrado" ponía `_pendingJumpId = null` y mataba al segundo.
- **Ya cargado = cero lecturas.** Si el original está en lo pintado (`_timeline`, el caso normal porque casi siempre se cita algo reciente), no hay `.get()` ni `count()` y el salto es inmediato. Si no está, el `.get()` del doc decide si existe y su `timestamp` alimenta el `count()` que sube `_messageLimit`: la cita no guarda la hora del original y no hace falta.
- **No encontrado** (llegó antes de vincular WhatHero, se borró del historial): toast "Ese mensaje no está en el historial de WhatHero".
- **Costo conocido:** una cita de hace 1 500 mensajes sube el límite a 1 505 y paga esas lecturas una vez, igual que un resultado viejo del buscador. Bajarlo exige una ventana paginada en los dos sentidos, que reescribe la lista.

### Llegar de verdad (`jump_to_message.dart`, tests en `test/jump_to_message_test.dart`)
**No volver a `jumpTo(índice / total × maxScrollExtent)` + `ensureVisible`.** El `maxScrollExtent` de un `ListView.builder` es una **estimación**: el promedio de lo que ya construyó por la cantidad de ítems. En un chat con fotos (~300 px) entre textos (~70 px) ese cálculo cae pantallas lejos: el destino no se construye, `ensureVisible` no tiene contexto y el operador aterriza en otra parte **sin ningún aviso**. Con alturas de chat real fallaba a 150, 300 y 550 mensajes de distancia.

`revealListItem` usa lo único exacto: al hacer `jumpTo`, `RenderSliverList` acomoda uno por uno los hijos que atraviesa, así que la posición donde cae es real. Cada paso mira qué índices quedaron construidos (`IndexProbe` envuelve **cada** ítem y los anota en un `BuiltIndexTracker`), decide hacia dónde está el destino y corrige con la altura media de lo construido. Acota por bisección, así que no puede oscilar. Llega en 4 a 8 frames.
- **Un ítem nuevo de la lista va envuelto en `IndexProbe`**, con el mismo `index` que recibe el `itemBuilder`. Sin él, el recorrido cree que ese índice no existe.
- `indexOf` se vuelve a calcular en cada paso: un mensaje que entra a mitad del salto corre los índices.
- `_revealingSeq` apaga la paginación de `_scrollListener` durante todo el recorrido, no sólo la animación, y sólo lo libera el salto que lo puso.

### El resalte no recrea la burbuja
`JumpTarget` envuelve **siempre** a toda burbuja de WhatsApp, no sólo al destino. El resalte anterior envolvía el ítem sólo mientras duraba; al cambiar el padre, Flutter destruía y recreaba la `MessageBubble`, y las fotos y los videos (destino típico: "📷 Imagen") parpadeaban al empezar y al terminar. Ahora sólo cambian un color y un hermano del hijo: el ancla (`Positioned.fill`) existe sólo en el destino, y el resalte empieza **al llegar**, no antes.

### La cita en la burbuja (`message_bubble.dart`, tests en `test/message_bubble_quote_test.dart`)
- **El long-press no se intercepta:** sobre la cita sigue abriendo el menú del mensaje.
- **En una burbuja `failed` la cita no salta.** Ahí todo toque abre Reintentar / Copiar / Eliminar (ver *Mensajes que no salieron*). En `pending`/`sent` sí salta, porque el original existe.
- **Los stickers muestran su cita** (`onBubble: false`, colores del entrante porque van sobre el fondo del chat). Antes la respuesta con sticker perdía a qué respondía.

### Volver a la respuesta
Cada cita tocada apila el mensaje desde el que se tocó (`_returnStack`). Mientras haya algo, la flecha de bajar regresa ahí, paso a paso en citas encadenadas, y recién después va al fondo. Se vacía al volver abajo, al enviar y al cambiar de chat. La burbuja en vuelo no apila: ya está al fondo.

---

## 📜 Subir por el historial del chat

La conversación se lee con `.limit(_messageLimit)`: empieza en 30 y sube de 30 en 30 al llegar arriba (`messages_view.dart`). Hasta dic-2026 **todo chat se quedaba en 60 mensajes**. Un chat de 1 041 mensajes desde mayo solo dejaba subir hasta hace cuatro días, sin ningún aviso.

- **Solo el stream vigente dice si hay más arriba:** `_hasMore` se decide solo con `ConnectionState.active`. Al subir el límite, `StreamBuilder` repinta primero con los docs del límite anterior (estado `waiting`): 30 docs contra un límite de 60 se leían como "ya no hay más", y nada lo regresaba a `true`.
- **Va en los dos sentidos** (`_hasMore = messages.length >= _messageLimit`). Si el caché entrega una página corta, la del servidor con lo que faltaba lo corrige. No le pongas `holdCacheUntilServer`: metería 2 s de espera en cada página.
- **No lo vuelvas a poner en `false` desde otro lado.** Un `false` que nada regresa es justo el bug.

---

## 🔎 Buscador de mensajes (`message_index`)

La sección "Mensajes" del buscador consulta `whatsapp_sessions/{sid}/message_index`. El backend lo escribe al guardar cada mensaje con texto (`writeMessageIndexEntry`), y el histórico de antes de la función entra con `/backfill-message-index`. Firestore resuelve una sola palabra: el token más largo, con `array-contains` y `timestamp desc`. La frase completa se filtra en la app.

- **Lee por tandas** (`message_search_pager.dart`, tests en `test/message_search_pager_test.dart`). Páginas de 50 hasta juntar 20 coincidencias, acabarse el índice o leer 4 páginas: un toque cuesta como máximo 200 lecturas. "Buscar más atrás" sigue desde el último doc leído (`startAfterDocument`). El pie dice hasta qué fecha llegó, o "No hay más coincidencias".
- **Por qué:** antes eran 50 y ya. "hola" tenía 7 354 coincidencias en una sesión y solo salían las de ese día. Una frase se filtraba después del límite y podía decir "sin coincidencias" aunque existiera más atrás.
- **`_searchSeq` descarta lo que llegue de una búsqueda anterior,** incluido un "Buscar más atrás" en vuelo, y `stillWanted` deja de leer páginas que nadie va a ver.

---

## 📅 La fecha flotante (de qué día es lo que estás leyendo)

En un día con muchos mensajes, para saber de qué fecha era uno había que subir hasta su separador. Ahora, al deslizar, arriba flota la fecha del mensaje que pasa por debajo, como en WhatsApp. Se va 1,8 s después del último movimiento: si se quedara fija, taparía siempre la parte de arriba de la burbuja superior. También aparece en los saltos (cita, buscador) y dice de qué día es el mensaje al que llegaste.

- **No es un encabezado fijado de verdad** (`SliverPersistentHeader` en un `SliverMainAxisGroup` por día). La lista es `reverse: true` y un encabezado fijado se pegaría abajo. Además, partirla en grupos cambiaría los índices de los que depende el salto (`jump_to_message.dart`). Es una píldora encima de la lista (`StickyDayHeader`, `lib/features/chat/sticky_day_header.dart`) que mira qué día pasa por debajo.
- **Nunca dos fechas apiladas arriba.** Si el separador real asoma en la zona de la píldora, la flotante se esconde y se ve ése. Sin mensaje bajo la píldora (el hueco arriba de un chat corto, el spinner de "cargar más"), no hay fecha. Las reglas están en `stickyDayAt`.
- **Un ítem nuevo de la lista va envuelto en `DayProbe`** con su día, igual que en `IndexProbe`. Sin él, la fecha flotante no lo ve. El separador se registra solo (`DaySeparator`).
- **Se mide después del frame**, con las posiciones que dejó el layout, y nunca con `setState` dentro de la notificación de scroll: puede llegar en medio de un layout. El temporizador se reinicia con cada movimiento y no espera al `ScrollEnd`: si la lista se reemplaza a medio scroll, ese aviso puede no llegar y la píldora quedaría pegada.
- **El formato es el de WhatsApp:** `Hoy`, `Ayer`, `sáb 7 de nov` y, de otro año, `mié 31 de dic de 2025` (`formatDayLabel`). Los separadores de la lista usan el mismo, así que la flotante y el separador no cambian de forma al reemplazarse. Antes decían `07-11-2026`.
- **Los días se cuentan en UTC** (`calendarDaysAgo`, que también usa la lista de chats). En un país con horario de verano, la medianoche del día del cambio está a 23 h de la anterior, y `difference().inDays` daba 0: un mensaje de ayer decía "Hoy".
- `test/sticky_day_header_test.dart` recorre una conversación de cuatro días y comprueba **en cada posición** que la fecha sea la del mensaje de abajo, o que haya un separador real en su lugar.

---

## 👥 Presencia del equipo (quién está en un chat y quién está respondiendo)

Dos operadores abrían el mismo chat sin saberlo y el cliente recibía dos respuestas. Ahora cada uno ve, en la lista y sobre el composer, si un compañero **está en ese chat** o **está respondiendo**, y un choque real ("te respondieron mientras escribías") lo frena antes de enviar.

**Alcance: sólo WhatHero, por decisión de producto.** No se intenta adivinar actividad de WhatsApp Web ni del teléfono (desde un dispositivo vinculado no se ve quién es ni si está escribiendo). Que el equipo trabaje en WhatHero es decisión del dueño de la empresa. La única excepción es gratis: un mensaje enviado desde el teléfono llega etiquetado `senderName: 'WhatsApp'`, y la guarda de choque lo trata como cualquier otra respuesta ajena.

### Efímero, en memoria, sin Firestore

La presencia viaja por Socket.io y el backend la guarda en memoria (`presenceRegistry.ts` es el estado puro; `presenceService.ts`, el cableado). **Cero lecturas y escrituras de Firestore por presencia**, salvo el chequeo de acceso (cacheado) y el nombre (el mismo cache de `resolveHumanSender`).

- **Un evento de ida y uno de vuelta.** El cliente manda `team_presence_set {clientId, sessionPhone|null, chatId|null, composing}` con su estado **completo**; el server responde a la sala `team_presence {sessionPhone, viewers:[…]}` con el estado **completo de la sesión**. No hay deltas que puedan desordenarse, ni watch/unwatch que olvidar: la sesión del set decide a qué sala entra el socket.
- **La entrada muere con el socket. No hay heartbeat, a propósito.** El ping/pong de Socket.io retira a los clientes muertos en ≤45 s, y el cliente reenvía su estado en cada conexión (`PresenceReporter.onConnected`), así que un redeploy de Railway se reconstruye solo. Un heartbeat no arreglaba ningún fallo real y Chrome estrangula los timers de las pestañas ocultas: la presencia habría parpadeado.
- **Salas por sesión con chequeo de acceso** (`memberAccess.ts`, que también usa `computeAllowedUids` de las notificaciones: un solo lugar decide quién ve qué sesión). Quitarle una sesión a un miembro (`PATCH …/access`) lo saca de la sala en el acto (`revalidatePresenceAccess`).
- **Proceso único.** Con réplicas en Railway esto necesitaría el adapter de Redis y un registro compartido.
- **Todo handler va envuelto en `.catch`** y cada set lleva un número de secuencia por socket: tras cada `await` se descarta si llegó uno más nuevo o si el socket se cerró. Sin eso, un set lento podía pisar a uno posterior o resucitar a un socket muerto.
- **Token bucket (20, +5/s) que no pierde el último estado:** lo frenado se aplica igual cuando hay ficha. Tirarlo dejaría al equipo viendo un chat que ya no es.

### Qué cuenta como "estar" y "responder" (`presence_reporter.dart`)

- **`composing` = el composer tiene texto**, no "tecleó hace N segundos". Cambia unas dos veces por mensaje, sin throttle ni timers en el server. El borrador del agente de seguimiento cuenta: el operador está a punto de mandarlo.
- **`clientId` por pestaña, no el socket ni el uid.** Al reconectar llega un socket nuevo antes de que muera el viejo, y el registro retira al "fantasma" de la misma pestaña. En el cliente, `othersIn` excluye **mi `clientId`**, no mi uid: en equipos que comparten login, "tu usuario en otro dispositivo" es otra persona y se muestra así.
- **Registro por pantalla + `TickerMode`.** Al cambiar de cuenta hay dos `ChatsScreen` vivas un instante: `SessionDispatcher` monta la sesión nueva antes de desmontar la vieja. Además, bajo *Mis Cuentas* la raíz sigue rebuildeando. Manda la última registrada que está en pantalla (`TickerMode.valuesOf(context).enabled`: se apaga bajo rutas opacas, sigue encendido bajo diálogos, hojas y visores de fotos). `ActiveChatTracker` tenía el mismo bug; ahora sólo reporta en pantalla y su `dispose` sólo limpia si el rastreador es suyo.
- **Salir de un chat se anuncia al instante.** Hubo una espera de 5 s para que el nombre no parpadeara al volver enseguida, y en uso real hacía lo contrario de lo que buscamos: dos operadores en el mismo chat se quedaban esperándose para ver quién soltaba primero. Sólo atrasaba un dato cierto ("ya salí"); pasar de un chat a otro nunca la tuvo. **No volver a ponerla.** Lo que sí espera es la ausencia: app oculta o en segundo plano, 15 s (cubre el selector de fotos y el alt-tab). `inactive` (blur de la ventana web) **no** es ausencia. Sin tocar la app 3 min = ya no estás en el chat, o un escritorio abandonado bloquearía al equipo. En móvil el teclado en pantalla no genera eventos de tecla: los cambios del composer cuentan como actividad.
- **Ausente sólo suelta el chat, no la sesión:** sigues viendo la lista y la presencia de los demás.
- En desktop, la galería de medios tapa el detalle sin ser ruta: mientras está abierta no estás "en" ese chat.
- Con el socket caído, `TeamPresenceService` vacía la presencia a los 10 s si no reconecta: mostrar la última foto sería mentir.

### La guarda de choque (`reply_collision.dart`)

Cubre lo que la presencia no alcanza: dos personas escriben a la vez, una envía primero y la otra pulsa Enter sin mirar arriba.

- **Se detecta por llegada, nunca por reloj.** Un mensaje es nuevo si aparece **arriba** del primer id ya conocido en el snapshot anterior. Paginar agrega ids abajo y borrar el más reciente "asciende" a uno viejo: ninguno de los dos cuenta. Sólo se deserializan los docs nuevos.
- **Los primeros 3 s tras abrir el chat sólo aprenden la baseline**: el snapshot del servidor que sigue al del cache es la conversación poniéndose al día, no respuestas nuevas. No basta con `isFromCache`: si el cache ya estaba al día, Firestore no manda el snapshot del servidor (sólo cambió metadata) y la baseline nunca se fijaría.
- **Choque = mensaje saliente ajeno mientras el composer tiene texto.** Excluye `bot` (reglas y recordatorios). "Mío" es `senderUid == mi uid` **y** que esta vista haya enviado algo en los últimos 2 min; no sirve `PendingMessagesService` porque los adjuntos no llevan `tempId` y la burbuja se purga al llegar el doc.
- **Franja ámbar + diálogo al enviar, sólo en choque real.** `_confirmIfCollision()` es el único punto por el que pasa cada envío de la vista (Enter, botón, adjunto, respuesta rápida). "Revisar" tiene el foco (un Enter reflejo no manda la segunda respuesta) y marca el choque como visto: el siguiente Enter envía.
- **Depende de que el eco traiga el `senderUid` correcto.** `performSendMessage` resuelve el remitente **antes** de `sock.sendMessage`: Baileys emite el eco dentro del propio envío y `saveMessageToFirestore` sólo espera ~60 ms la etiqueta. Resolverlo después metía en esa carrera una lectura de `users/{uid}` con el cache frío, y el mensaje del operador quedaba como "WhatsApp" y sin `senderUid`. **No volver a moverlo después del envío.**

### UI
- Violeta `teamViolet` (#8B5CF6) para el equipo; ámbar `collisionAmber` para el choque. No chocan con el aqua de la IA, el ámbar de "tu turno" (que vive en el AppBar) ni el rojo de "requiere humano".
- **Sobre el composer** (`TeamPresenceBanner`, prioridad choque > respondiendo > en el chat): ahí se decide escribir o no, y sigue a la vista aunque subas a leer el historial. **El AppBar no se toca**: tiene su sistema de cuatro modos y el test de 360 dp.
- **En la lista:** "Ana está respondiendo…" reemplaza la línea de preview (como el "escribiendo…" de WhatsApp) y una inicial violeta abajo a la derecha del avatar dice que alguien está dentro (arriba a la derecha es de los pendientes).
- Las reglas viven en `test/reply_collision_test.dart`, `test/presence_reporter_test.dart`, `test/team_presence_service_test.dart` y `backend/src/services/presenceRegistry.test.ts` (`cd backend && npm test`).

**Abrir un chat también pide su foto de perfil:** `handleSet` llama al `onChatOpened` que recibe `initPresence` (después del chequeo de acceso), y las fotos revisan la de ese contacto si le toca (ver *🖼️ Fotos de perfil*). Va como callback para que `presenceService.ts` siga sin tocar Firestore.

**La IA espera a quien escribe:** mientras un operador tiene texto en ese chat, la IA en "esperando…" no dispara (ver *La espera vive en `aiBuffer.ts`*). El riesgo de "el operador abandona y el cliente queda sin respuesta" lo acota la propia presencia: borrar, salir, ocultar la app o 3 min sin actividad sueltan el turno.

**Fase 2 (no está hecho):** la asignación explícita de chats ("tomar chat").

---

## 🔒 Mensajes internos del equipo (hablar dentro del chat sin que el cliente lo vea)

El equipo se pasaba a WhatsApp para coordinarse ("dile que sí a la promo", "¿me ayudas con este chat?") y después volvía a WhatHero a contestar. Ahora se habla **dentro de la conversación**: el candado 🔒 del composer cambia a modo interno, el mensaje queda como tarjeta violeta centrada en el chat y le llega a quien elijas por push, por un badge en la lista y por la bandeja "Para ti".

### Nunca en `messages/`
Viven en una colección plana de la sesión: `whatsapp_sessions/{sid}/internal_messages/{id}` con `chatId`. **No se mueven a `chats/{id}/messages`.** Todo lo que lee ahí le habla al cliente o habla de él: el historial de la IA, el discriminador, el agente de seguimiento, el preview y la ✓ de la lista, los pendientes, el buscador, la guarda de choque. Un interno ahí adentro es una fuga esperando su turno: la IA repitiéndole al cliente "dile que no, es muy insistente". Separados, ningún camino tiene que acordarse de filtrarlos. **Plana** para que la bandeja sea una sola consulta (`recipientUids array-contains`) y no una por chat.

- **El backend es el único que escribe** (`POST /internal-messages`, `internalMessages.ts`): fija el autor, sólo avisa a quien ve la sesión (`sessionTeam` en `memberAccess.ts`, la misma regla que la presencia y las notificaciones) y manda el push. **El id lo genera la app**: un reintento choca con el original (`create` → `ALREADY_EXISTS`) en vez de duplicar mensaje y aviso.
- **Dos índices compuestos** en `firestore.indexes.json` (`chatId + timestamp` para la conversación, `recipientUids + timestamp` para la bandeja). Se despliegan **antes** que el código (`firebase deploy --only firestore:indexes`): sin ellos las dos consultas fallan. **La firma de que faltan: el autor ve su interno y nadie más lo ve, ni el destinatario, aunque le llegue el push.** El autor sólo está viendo su copia local en vuelo, que nunca se reconcilia; al recargar a él también se le va. Pasó en el primer despliegue (08-oct-2026). La consola del navegador muestra `[Interno] No se pudieron leer los internos` con el link de Firestore para crear el índice.
- **Lo que mueve o borra un chat tiene que mover o borrar sus internos.** `/delete-chat` los borra (si no, al volver a escribir el cliente el chat renace con el mismo id y reaparece la conversación interna) y la consolidación de LID les cambia el `chatId` (`repointInternalMessages`).
- **El badge es `internal_unread.{uid}` en el doc del chat**: el backend suma por destinatario con `update` (nunca `set`: un chat abierto con "Nuevo chat" todavía no tiene doc y quedaría uno fantasma). La app lo borra desde el stream del chat abierto, así se apaga entre por donde entre (lista, push, flechas, buscador, bandeja), y en la misma escritura deja `internal_seen_at.{uid}`. La bandeja no guarda "leído" por mensaje: si un chat tiene N sin ver, son sus N internos más nuevos.
- **Todo el equipo con acceso a la sesión ve todos los internos del chat**, no sólo los destinatarios: la conversación no filtra por `recipientUids` a propósito (es la coordinación del equipo sobre ese cliente). Los destinatarios sólo deciden a quién le llega el aviso.

### Borrar un interno
**Sólo su autor** (`POST /internal-messages/delete`, el backend compara `authorUid`; la app ni ofrece la opción en los ajenos). Ni el destinatario ni el owner, por ahora: los permisos finos vienen después. Tocar o mantener presionada la tarjeta abre Copiar / Eliminar; uno que no salió abre Reintentar / Descartar. Mientras se envía no se puede borrar: el `create` todavía podría llegar después y resucitarlo.
- **El badge de quien no lo vio se descuenta, el de quien ya lo vio no se toca** (`unreadAfterDelete`). Restar siempre se comería el badge de un interno más nuevo; no restar dejaría a Mayra con un 1 que apunta a la nada. Se decide con `internal_seen_at`: si lo vio después de que llegó, ese interno ya no está en su contador. Va en una transacción con el doc del chat para no pisar un interno que llegue al mismo tiempo.
- **Desaparece al instante** (`isDeleting`) y vuelve a su lugar con el motivo si el servidor falla.
- **El push que ya salió no se retira**: si el destinatario no lo abrió, sigue en la bandeja de su teléfono con el texto. El diálogo de confirmación lo dice.

### El composer en modo interno
- **El modo es pegajoso: después de enviar NO vuelve solo a "responder al cliente".** Volver solo es la falla cara (el siguiente mensaje para el compañero le llega al cliente); quedarse es la barata (lo que era para el cliente sale violeta, a la vista, y no le llega a nadie de afuera). Se sale con la ✕, con el candado o cambiando de chat. Por lo mismo, citar un mensaje en modo interno **no** cambia de modo: avisa.
- **Escribir un interno no cuenta como "respondiendo"** (`composing` exige `!_internalMode`): el compañero vería "respondiendo…" y se quedaría esperando, y la IA en "esperando…" le cedería el turno a alguien que no le está contestando al cliente. Tampoco pasa por la guarda de choque, no cierra el seguimiento del agente ni toca los pendientes.
- **"Avisar a" por defecto:** quien está en el chat (presencia). Si no hay nadie y el equipo es de dos, el compañero. Si no, nadie, y la franja lo dice. Sin compañeros con acceso a la sesión el candado ni aparece.
- En modo interno se esconden el clip, el botón de IA y las respuestas rápidas `/`: v1 es sólo texto.

### La bandeja "Para ti"
- **Escritorio:** franja de 48 px a la derecha con contador y flechita; desplegada mide 320 px y se recuerda por dispositivo. **Sólo se despliega al lado si el chat conserva ≥420 px** (`_minDetailWidth`); si no, la franja la abre flotando encima. No aplastar el detalle: su AppBar está probado a 360 dp.
- **Móvil:** ícono con contador en el AppBar de la lista, abre el panel desde la derecha. **Sin gesto de arrastre** (`endDrawerEnableOpenDragGesture: false`): le robaría el deslizamiento "Listo / Pendiente" de los chats.
- Es **por sesión**: los internos de otra sesión llegan por push, que al tocarse cambia de sesión.

### El push
`reason: 'internal_message'`, título `🔒 Autor · Contacto`. **Sólo a dispositivos con `uid` de un destinatario** (`requireUid`): al revés que la atención humana, un teléfono legacy sin dueño conocido no lo recibe. **Tag propio** (`whathero:internal:…`, también en el service worker web) para no reemplazar en la bandeja del teléfono un aviso de "atención humana" del mismo chat. El banner en primer plano sale violeta. El `apns-collapse-id` de todos los pushes es un hash del tag: APNs corta en 64 bytes y el tag de un chat mexicano mide 65, así que se perdía el último dígito del chat.

Las reglas viven en `backend/src/services/internalMessages.test.ts` y `test/internal_timeline_test.dart`.

**Fase 2 (no está hecho):** adjuntos, editar internos, permisos para borrar los de otro (owner / admin), retirar el push de un interno borrado, citar un mensaje del cliente dentro de un interno, "pedir ayuda" desde la lista sin abrir el chat, modo interno con la sesión desvinculada (hoy el composer entero se esconde), y que la IA lea instrucciones internas (delicado: necesita su propio diseño).

---

## 📤 Llevarse la evidencia (copiar y guardar fotos y videos)

Una foto abierta a pantalla completa era un callejón sin salida: los dos visores
(`_FullscreenImage`, `_FullscreenVideo` en `message_bubble.dart`) tenían el `AppBar` sin
`actions`, y el menú de long-press sólo ofrecía "Copiar" con la guarda `text.isNotEmpty`, o
sea **nada en una foto sin caption**. El operador que necesitaba adjuntar esa foto a un
correo tenía que salirse de WhatHero.

La acción vive en `lib/core/services/media_transfer.dart`, una fachada con import
condicional calcada de `notification_sound.dart`. **Tiene que ser import condicional y no
`if (kIsWeb)`**: la rama nativa importa `dart:io`, `path_provider` y `gal`, que no compilan
en web; la web importa `package:web`, que no compila en móvil. Con un `if` el compilador
tendría que tragarse las dos. La UI entra por un solo archivo,
`lib/features/chat/widgets/media_actions.dart`, en los cuatro puntos donde aparece: los dos
visores, el menú de long-press y la galería de medios.

| | Web (Chrome/Edge) | Android / iOS |
|---|---|---|
| Foto | Copiar imagen · Descargar · Copiar enlace | Guardar en Fotos · Copiar enlace |
| Video | Descargar · Copiar enlace | Guardar en Fotos · Copiar enlace |

### Las tres cosas que se van a olvidar

1. **El `<a download>` necesita bajar los bytes primero.** El atributo `download` **se
   ignora en URLs cross-origin**, y Storage es otro origen que el Hosting: sin el `fetch`,
   Chrome abre la foto en una pestaña en vez de descargarla con nuestro nombre. Funciona
   porque `firebasestorage.googleapis.com` responde `access-control-allow-origin: *` — el
   token de la URL es la credencial, no hace falta tocar el CORS del bucket ni mandar auth.
2. **Hay que transcodificar a PNG para copiar.** Chrome sólo admite `image/png` en el
   portapapeles y las fotos de WhatsApp son JPEG, así que van por `createImageBitmap` →
   `OffscreenCanvas` → `convertToBlob`. Se hace `await` de los bytes y después `write`; la
   variante de pasarle una `Promise<Blob>` sin resolver al `ClipboardItem` es la única que
   acepta Safari (ahí el `await` consume el gesto del usuario), pero convierte cualquier
   fallo en un rechazo genérico y perdemos el diagnóstico. Si entra Safari de escritorio al
   alcance, son dos líneas.
3. **No hay copiar-imagen en el celular, y es a propósito.** El único paquete serio que lo
   hace es `super_clipboard`, que mete la cadena de compilación de Rust (cargokit) en cada
   release de iOS y Android. Demasiado peaje para un gesto que en el teléfono casi nadie
   usa: ahí se guarda en el carrete y se adjunta desde la galería. **Si alguien agrega
   "copiar imagen en Android", que sepa que ése es el costo.** `canCopyImage` es la
   constante que apaga el botón, no un `if` de plataforma disperso por la UI.

**El plugin de galería es `gal` y se eligió por lo que NO trae:** `dependencies: []` y
`darwin/gal/Package.swift`, o sea SPM puro — no reabre CocoaPods (ver *Dependencias iOS*).
Al tocar esta zona, el chequeo obligatorio después del `pub get` es que los xcconfig sigan
teniendo una sola línea y que no haya reaparecido `ios/Podfile`.

### Detalles con motivo

- **La extensión sale de la URL, nunca del `mediaType`** (`lib/core/utils/media_file_name.dart`).
  El backend guarda en `…/<messageId>.<ext>`, así que la URL ya sabe si ese "video" es un
  mp4. Deducirla del tipo daría un `.jpg` con bytes de webp: un archivo que no abre en
  ningún lado y sin error que lo delate. Las reglas viven en `test/media_file_name_test.dart`.
- **Un GIF se guarda como `.mp4`, porque eso es.** WhatsApp los manda como video con
  `gifPlayback`; renombrarlo a `.gif` daría un archivo roto.
- **Los stickers quedan fuera** aunque reusen `_FullscreenImage`: son webp y iOS los
  rechaza en Fotos. Por eso el visor recibe sus `actions` por parámetro en vez de armarlas
  adentro — no sabe qué está mostrando, y quien lo abre decide.
- **La guarda es "hay URL y no falló", no `mediaStatus == 'ready'`.** Espeja la condición
  con la que la burbuja ya habilita el tap al visor (`hasFullRes`). Con el `== 'ready'`
  estricto habría fotos que se abren a pantalla completa pero sin botón para guardarlas, y
  se rompería con los docs viejos que no tienen el campo.
- **Las acciones reciben el `ScaffoldMessengerState`, no el `BuildContext`.** Bajar un video
  son 16 MB: para cuando termina, la hoja se cerró y el visor puede estar cerrado. Capturado
  antes del `await`, el toast sale igual y no hay `mounted` que chequear.
- **El permiso de Fotos se pide ANTES de bajar los bytes.** Si el operador dice que no, no
  le gastamos sus datos. `NSPhotoLibraryAddUsageDescription` en el `Info.plist` no es
  opcional: sin esa clave la app **crashea** en el primer guardado, no falla.
- **Si el navegador niega el portapapeles, se copia el enlace** y el toast lo dice. Un solo
  fallback cubre los tres modos de fallo (permiso, pestaña sin foco, sin soporte) sin tener
  que distinguirlos. Ojo: ese enlace lleva el token de Storage y sirve para siempre para
  quien lo reciba.

**Fuera de alcance a propósito:** audios y documentos siguen con "Abrir archivo" y
`launchUrl`. En móvil la galería no los acepta, así que el mismo botón se comportaría
distinto según el tipo de archivo.

---

## 🎞️ Videos salientes: tamaño y duración

Baileys mide las **imágenes**, pero de un **video** sólo saca la miniatura con ffmpeg: `width`,
`height` y `seconds` quedan vacíos. Sin `seconds` la burbuja del cliente dice `0:00`. Y como el eco
`fromMe` es de donde `mediaService` saca `mediaWidth/Height/Duration`, la burbuja saliente de WhatHero
quedaba en 16:9 y `0:00`.

- **`probeVideo()` (`backend/src/utils/videoProbe.ts`) mide con `ffprobe` justo antes de enviar**, en
  la rama `videoUrl` de `performSendMessage`, el único punto por donde sale video (composer y
  respuestas rápidas). **Todo camino nuevo que mande video tiene que pasar por ahí.** El binario viene
  en el mismo `apk add ffmpeg` que usa Baileys para la miniatura.
- **En Cloud API el eco es sintético:** lo arma el adaptador (`cloudApiService.ts`), que copia esas
  medidas al `videoMessage` igual que Baileys. Hasta el 27-oct-2026 no las copiaba y la burbuja
  saliente de Cloud API quedaba en 16:9 y `0:00`.
- **Manda cómo se VE el video, no cómo está guardado.** ffprobe da los píxeles guardados y dos marcas
  del archivo los corrigen: la rotación (un vertical de la cámara del iPhone viene como 1920×1080 más
  −90°; sin intercambiar ancho y alto llegaría horizontal) y la proporción de píxel (ver abajo).
- **Va por archivo temporal, no por stdin.** Los `.mov`/`.mp4` de iPhone traen el `moov` al final, y
  por un pipe no se puede llegar ahí.
- **Fail-open:** si `ffprobe` falla o no existe (en la Mac de dev no está), el video sale sin medidas
  y queda `[probeVideo] No se pudo medir` en el log. Si aparece en Railway, la imagen perdió el binario.
- Los videos enviados antes de esto no se corrigen; no hay backfill.

### "En iPhone el video se ve cuadrado y aplastado" → es el archivo, no el código

Pasó el 22-sep-2026 con un tutorial comprimido en **HandBrake**. Con *Anamórfico: Automático* (su
default), al bajar un video vertical a 1080 de alto HandBrake conserva el ancho guardado y agrega una
marca de píxel no cuadrado (caja `pasp`): el archivo guardaba **1076×1080** y pedía mostrarse como
**533×1080**. Android, el mini reproductor de iOS y QuickTime respetan la marca; **el reproductor de
WhatsApp en iPhone no**: dibuja los píxeles guardados. Por eso sólo falla en iPhone y parece bug nuestro.

- **Arreglo: reexportar** con *Dimensiones → Anamórfico: Off*. `probeVideo` ya manda el ancho corregido
  (la burbuja sale con la forma correcta), pero todo indica que ese reproductor mira los píxeles y no
  el mensaje, así que desde el backend no hay arreglo seguro.
- **Diagnóstico sin pedirle el archivo al cliente:** al enviarlo, Railway loguea
  `[probeVideo] Video anamórfico (SAR …)`. Con el archivo en la Mac: `avmediainfo video.mp4`; si
  `Encoded Pixels` ≠ `Presentation Dimensions`, es esto.
- **Recodificar en el backend lo resolvería para todos**, pero cuesta CPU y segundos en cada envío. Se
  descartó mientras sea un caso raro; si empieza a repetirse, ése es el camino.

### "Por Cloud API el video falla con #131053" → es HEVC, no el MIME

Pasó el 27-oct-2026 con el mismo tutorial, ya reexportado sin anamórfico pero con el codificador
**H.265** de HandBrake. Meta acepta la subida y segundos después el webhook lo marca fallido:
`Video file uploaded with mimetype as video/mp4, however on processing it is of type video/mp4,
videoCodec=hevc, audioCodec=aac`. Engaña: el MIME está bien, lo que Meta rechaza es el códec.

- **Cloud API sólo acepta video H.264 + audio AAC** (una pista de audio o ninguna), ≤16 MB. Por QR el
  mismo archivo sale porque Baileys no valida nada: por eso nunca había fallado.
- **Arreglo: reexportar en H.264** (HandBrake: *Video → H.264 (x264)*, perfil Main o Baseline, *Web
  Optimized*). Con `avmediainfo`, la pista de video tiene que decir `H.264 'avc1'`, no `HEVC 'hvc1'`.
- **La burbuja corta el error en una línea.** El texto completo vive en `deliveryError`, en el doc del
  mensaje.
- `probeVideo` ya corre ffprobe antes de enviar: con su `codec_name` se podría frenar un HEVC en
  sesiones Cloud API con un aviso al instante, o recodificarlo. No se hizo, con el mismo criterio que el
  anamórfico.

---

## 📱 Versión de WhatsApp Web (defensa anti-405)

El backend se declara ante WhatsApp como una versión concreta de WhatsApp Web (`2.3000.<revisión>`). WhatsApp **corta las versiones viejas cada pocas semanas**, y cuando lo hace caen todas las sesiones a la vez con `405 Connection Failure` — sin poder siquiera generar un QR para revincular. Pasó el 28-jul-2026 con las 3 cuentas de producción.

- **Nunca usar `fetchLatestBaileysVersion()` directo.** Esa función parsea un `.ts` de GitHub por número de línea y, si falla, devuelve un valor viejo con `isLatest: false` sin avisar. Fue la causa raíz de la caída.
- **Siempre usar `resolveWaVersion()`** de `backend/src/config/waVersion.ts`. Cadena: `WA_VERSION` (env) → `web.whatsapp.com/sw.js` → pin de Baileys → `WA_VERSION_FLOOR`. Descarta cualquier fuente que devuelva algo más viejo que el piso, y trata `isLatest: false` como fallo.
- **Diagnóstico y emergencias:** `cd backend && npm run check:wa` (agrega una versión como argumento para probarla antes de usarla).
- **Ver runbook completo:** `backend/WA_VERSION_GUIDE.md`.

### Logs de Baileys
El logger raíz (`index.ts`) aplica `redact` sobre los campos base64 gigantes de `histNotification` (el bootstrap del history sync pesa ~50 KB por línea). Se redactan campos puntuales en vez de subir el nivel a `warn` a propósito: durante la caída del 405 el dato que reveló la causa (`appVersion`) venía en una línea `info`. Para silenciar sólo a Baileys sin tocar los logs propios: `BAILEYS_LOG_LEVEL=warn` en Railway.

---

## 🔌 Supervisión de la conexión (nadie se queda sin quien lo reconecte)

El 03-sep-2026 una sesión de producción pasó **26 horas** mostrando "Reconectando…" sin que nadie la estuviera reconectando. El log entero del incidente son tres líneas:

```
17:39:34  [Reconexión] Intento 1/10 para d34a3443 (code: 428)
17:39:37  [startSession] d34a3443 → handshake con WA Web 2.3000.1046734560
          ...silencio absoluto durante 26 horas
```

El socket de ese reintento quedó colgado en `CONNECTING`. Baileys emite `connection.update {connection:'close'}` **sólo** desde su `end()`, y `end()` se dispara únicamente desde los handlers del WebSocket (`open`, `close`, `error`, `CB:*`). Si el connect TCP se traga los paquetes —un SYN sin respuesta, un blackhole en el NAT de salida— no ocurre ninguno y `end()` no corre jamás. El `handshakeTimeout` de la librería `ws` tampoco cubre eso: mide el upgrade HTTP, ya con TCP+TLS establecidos.

**El bug de fondo no era de Baileys, era nuestro.** El reintento N+1 lo disparaba exclusivamente el `close` del intento N: una cadena de un solo eslabón que apostaba toda la recuperación a que una librería de terceros avisara siempre que falla. El día que no avisó no había timer, ni watchdog, ni segunda opinión — ni un log que lo delatara.

### La regla: Baileys informa, el supervisor decide

Toda la lógica vive en `backend/src/services/sessionSupervisor.ts`. **Ninguna reconexión se agenda fuera de `scheduleReconnect()`.** Tres capas redundantes a propósito:

1. **Deadline de arranque** (`armConnectDeadline`, 60s) — un socket que no da señales de vida se da por muerto sin esperar a Baileys. Un `qr` o un `open` lo desarman: a partir de ahí supervisan el `qrTimeout` de Baileys y el watchdog.
2. **Scheduler propio** — `restartSession` envuelve a `startSession` en un `try/catch` que reprograma. Antes iba sin `await` ni `.catch()`: una excepción ahí era una unhandled rejection, que en Node 20 tumba el proceso.
3. **Watchdog** (`sweepSessions`, cada 2 min) — busca la firma exacta del incidente: sesión no conectada **y sin ningún timer armado**. Excepción: la que está mostrando un QR no está huérfana, está esperando a un humano.

**Se reintenta indefinidamente** (backoff 3s→5min). El viejo tope de 10 intentos borraba la sesión del Map a los 21 minutos y dejaba el fantasma. Una caída de red puede durar horas y exigirle al cliente que escanee un QR por eso es peor producto: reintentar es gratis, mentir no.

### El `status` de Firestore es una proyección, no un log de eventos

Se escribía sólo desde `connection.update`, así que cuando el evento no llegó quedó congelado en `reconnecting` para siempre. Ahora `projectStatus()` lo **deriva del estado en memoria** y el barrido lo recalcula cada 2 minutos: no puede desincronizarse.

- `connected` ⟺ `isReady` · `reconnecting` ⟺ caída hace <10 min · `reconnect_failed` ⟺ caída hace >10 min (el backend **sigue** intentando) · `disconnected` ⟺ no está en el Map.
- **`writeSessionStatus()` es el único escritor de ese campo** (más la lápida de `markSessionDeleting`, en el mismo archivo). No escribir `status` desde ningún otro lado.
- **Siempre `update`, nunca `set(merge)`.** El status no crea el doc: lo crea `initializeSession` al conectar. Con `set(merge)` una escritura en vuelo resucitaba como tarjeta fantasma una sesión recién eliminada.
- Mientras el estado es `reconnecting` se refresca `last_sync` cada barrido aunque nada cambie. Ese **heartbeat es lo que le permite a la app distinguir "el backend sigue intentando" de "el doc lleva horas congelado"**. Late sólo en esa ventana de 10 min para que una sesión muerta durante días no cueste una escritura cada dos minutos.
- `sweepFirestoreGhosts()` (cada 15 min y al bootear, **después** de restaurar sesiones) es lo único que paga reads: corrige docs que afirman tener sesión viva cuando en memoria no hay ninguna. Reemplaza al viejo HealthCheck, que sólo miraba `status == 'connected'` y por eso era ciego a los atascados en `reconnecting`.

### Un socket principal por sesión

- **Teardown antes de reemplazar.** Antes no se hacía en ningún lado: cada reconexión apilaba un socket zombi con sus listeners intactos, capaz de escribir sobre el estado del socket sano. El orden importa — primero `ev.removeAllListeners()`, después `end()`.
- **`generation`**: cada socket nace con un número y su handler captura el suyo. Un socket viejo que emite tarde se descarta comparando, en vez de programar una reconexión que mataría a su reemplazo.
- **`retireDuplicateSessions`**: re-vincular genera un `sessionKey` nuevo, y el anterior se quedaba vivo peleando por la misma cuenta de WhatsApp *y* resucitando en cada arranque desde su `auth_info`. Al conectar, toda otra sesión del mismo doc **y el mismo rol** se retira con sus credenciales. El rol existe desde el cambio de número: la línea anterior que quedó recibiendo comparte doc con el principal a propósito, y re-vincular uno no puede tumbar al otro.

### `meta.json` guarda el doc, no sólo la cuenta

El doc de la sesión (`sessionId`; los `meta.json` previos al 09-oct-2026 lo llaman `phoneNumber` y se leen igual) sólo se conocía tras el primer `open`, y **todas** las escrituras de estado colgaban de `if (session.sessionId)`. En un arranque en frío eso significaba que una sesión que moría antes de conectar no podía ni reportar su propia caída. Ahora se persiste al conectar y se hidrata al arrancar.

Eso además desactiva una bomba: la rama `408 && !session.sessionId` borraba `auth_info` tratándolo como "QR abandonado" — y en un arranque en frío **toda** sesión restaurada tenía el número vacío, así que un timeout al bootear **destruía credenciales válidas**. Ahora la condición mira también `meta.json`: sólo se limpia lo que nunca llegó a vincularse.

### En la app: el botón de re-vincular no se esconde nunca

`_SessionVisual` (`accounts_screen.dart`) deriva el chip de `status` **cruzado con `last_sync`**: si dice `reconnecting` pero no late hace más de 5 min, el spinner deja de prometer algo que nadie está intentando y pasa a "Sin respuesta". Y el botón de re-vincular aparece en **cualquier** estado que no sea conectado. Esconderlo durante `reconnecting` fue lo que dejó al cliente sin salida: la única acción que arreglaba el problema era justo la que la UI ocultaba.

---

## 📡 Recepción en vivo (el `<status>` y los lotes offline)

Del 11 al 12-dic-2026 Naya Studio estuvo `connected` sin recibir nada en vivo. Los mensajes de los clientes, y también lo que contestaban desde el teléfono, entraban **en lotes cada ~50 min**, con hasta 3 h de atraso. Lo que salía del CRM sí salía. La IA dejó de contestar, pero no por ella: todo llegaba rancio (>15 min, ver *Ingesta*) y quedaba pendiente sin pasar por la IA. El operador lo vivió como "ya no entran mensajes y todo pasa al humano". Ni la app ni el log decían nada.

**No hubo deploy nuestro.** WhatsApp empezó a mandarle a algunas cuentas un stanza nuevo, y Baileys 7.0.0-rc.9 tenía dos bugs que se alimentan entre sí. Los dos ya estaban arreglados upstream y se portaron a `backend/patches/@whiskeysockets+baileys+7.0.0-rc.9.patch` (cada cambio lleva `[WhatHero patch]` y el número de PR):

1. **El `<status>` sin ack** ([#2858](https://github.com/WhiskeySockets/Baileys/issues/2858) → PR #2958, 7.0.1). WhatsApp manda los estados de los contactos como un stanza `<status>`. rc.9 no lo manejaba y nunca lo confirmaba. Mientras no se confirma, el servidor retiene los pendientes y todo lo que llega en vivo, y a los ~50 min corta con `Stream Errored (ack)`. Al reconectar lo reenvía y el ciclo se repite. El parche lo pasa por `handleMessage` (`CB:status` en `messages-recv.js`): Baileys lo confirma y nuestro filtro `isConversationalJid` lo descarta antes de Firestore.
2. **Un solo lote de pendientes** ([#2954](https://github.com/WhiskeySockets/Baileys/issues/2954) → PR #3014, 7.2.0). Al conectar, rc.9 pedía un `offline_batch` de 100 y nunca otro. Con más pendientes, el servidor retiene el resto, **en vivo incluido**, hasta la siguiente reconexión. El parche (`socket.js`) sigue pidiendo lotes hasta `<ib><offline/>`, como WhatsApp Web.
3. **Blindaje del procesador offline** (como 7.0.2): un stanza que lanzaba error dejaba la cola trabada el resto de la conexión.

Además, rc.9 retiene sus eventos hasta `<ib><offline/>`, y si no llega los suelta por timeout a los 30 s. Por eso cada lote se escribía ~30 s después de un `connected_at` nuevo.

### Cómo reconocerlo
- **En Firestore:** el `createTime` del doc del mensaje menos su `timestamp` es el atraso de llegada. Sano es 0. En el incidente, los mensajes se escribían todos en el mismo minuto, cada ~50 min, y `connected_at` cambiaba con cada lote.
- **En el log de Baileys:** `Stream Errored (ack)` a los ~50 min de cada `open`, y `offline preview received` sin su `handled N offline messages/notifications`. Con `BAILEYS_LOG_LEVEL=warn` no se ven.
- **El vigilante (`armCatchUpWatch` en `sessionSupervisor.ts`, tests en `sessionSupervisor.test.ts`)**: si un socket lleva 2 min abierto sin `receivedPendingNotifications`, deja `⚠️ [Supervisor] … WhatsApp está reteniendo los mensajes en vivo`. Si después se recupera, lo dice con un `✅`. **Sólo avisa, a propósito:** si la causa persiste, cada socket nuevo nace sordo y un reinicio automático entraría en bucle. Es el log que faltó en el incidente.

### Al tocar Baileys
**Subir a 7.2.1 está pendiente** y no se hizo junto al arreglo para no correr una migración con producción caída. Trae los tres arreglos, avisos de seguridad (7.0.2) y arreglos de LID. Lo que hay que resolver antes:
- 7.0.2 renombra los archivos de llaves (`:` → `-`): probar que el `auth_info` actual sigue sirviendo sin re-escanear.
- libsignal 7 viene reescrito.
- Desde 7.1.0 Baileys **reconecta solo**, y eso choca con el supervisor ("Baileys informa, el supervisor decide").
- `useMultiFileAuthState` queda obsoleto.

Al subir, el parche se borra entero, pero antes hay que comprobar que la versión nueva trae los tres arreglos y el de `decode-wa-message.js` (el `messageSecret` de los mensajes del propio teléfono).

---

## 📲 Cambiar de número (la sesión se queda, el número cambia)

Un cliente pierde su línea (en México por no registrarla, por bloqueo de WhatsApp, por robo) y consigue otra. Antes, vincular la nueva abría una sesión vacía y la vieja se quedaba "Desvinculada" con todo el historial, y la configuración había que rehacerla. Ahora **el número nuevo entra en la misma sesión**: chats, mensajes, notas, etiquetas, respuestas rápidas, asistente, reglas y permisos del equipo siguen ahí.

### No se copia nada: el doc conserva su id

`phone_number` pasa a decir el número nuevo y `number_history: [{phone, until}]` guarda el anterior. **No se mueve ni un documento.** Reglas, `access.sessions` de los miembros, salas de presencia, pushes, Storage, índices y `last_session_id` siguen apuntando al mismo id y funcionan sin tocarlos. Es instantáneo y no tiene estado intermedio que reanudar.

**Copiar todo a `{nuevo}` y borrar el viejo se descartó** tras una revisión contra el código. Cada paso perdía datos de una forma distinta: carreras con los mensajes que entran en vivo, la consolidación LID borrando un chat a media copia, escrituras en vuelo de la sesión vieja (la subida de media reintenta), un `BulkWriter` sin `catch` que tumba el proceso, reanudar a mitad del borrado, pendientes resueltos que reaparecen. Copiar tampoco permitía la línea anterior en el mismo chat (abajo).

**El precio:** el id del doc deja de ser siempre el número real. En el backend `SessionData.sessionId` es el doc y `linkedPhone` el número; lo que necesite el número propio de verdad usa `sock.user.id`. En Flutter, `sessionPhone(data, id)` (`lib/core/utils/session_phone.dart`) y `displayPhone()` para mostrarlo.

### A qué doc escribe una sesión al conectar (`backend/src/services/sessionTarget.ts`)

La decisión es pura (`decideSessionTarget`) y sus reglas viven en `sessionTarget.test.ts`:

1. **Reconexión:** el doc quedó fijado en `meta.json` en el primer `open` → ese doc, sin leer nada.
2. **Con intención** (`/start-session {intoSessionId, allowNumberChange?, keepPrevious?}`, persistida en `meta.json` porque `startSession` se re-ejecuta en cada reintento previo al `open`):
   - mismo número → relink;
   - otro número **sin** `allowNumberChange` → rechazo `wrong_number`. **Un QR leído con el teléfono equivocado nunca cambia el número de una sesión.**
   - otro número con `allowNumberChange` (sólo el owner) → cambio, salvo `stale` (el número del doc cambió mientras se escaneaba), `in_use` (ya es el número de otra sesión) o `has_history` (el número nuevo ya trabajó por su cuenta: juntar dos historiales es fase 2). Si existía un doc `{nuevo}` vacío, se borra.
3. **Vinculación normal ("Agregar número"):** si el número vive en una sesión migrada, vuelve a ella (`where phone_number ==`); si es un número reemplazado, `number_replaced` (su id está ocupado por la sesión que hoy usa otro número).

Un rechazo emite `link_rejected`, hace `logout()` (sale de "Dispositivos vinculados" del teléfono escaneado) y **no toca Firestore**.

### La línea anterior "sólo recibe"

Si el WhatsApp anterior sigue vivo (perdió la SIM pero no la cuenta), el owner elige dejarlo **recibiendo** (default) o desconectarlo. Su socket pasa a `role: 'previous'` (persistido en `meta.json`):

- **Lo que llega cae en el mismo chat** con `previousNumber`, la burbuja lo marca "📵 a tu número anterior", suma pendiente y manda push `previous_number`. **Nunca lo contesta la IA ni una regla:** responderían desde el número viejo.
- **Nunca envía:** el cron de recordatorios y seguimientos, `performSendMessage` y el disparo del buffer de IA exigen `role === 'primary'`. Sin ese corte, con dos sockets en el mismo doc los recordatorios salían **dos veces**.
- **Su estado vive en `previous_lines.{tel}`**, nunca en `status`/`session_key` (son del principal: pisarlos haría que la app mande por el socket equivocado). `writeSessionStatus` sigue siendo el único escritor y decide según el rol.
- **Es temporal por naturaleza:** WhatsApp desvincula los dispositivos vinculados si el teléfono principal pasa ~14 días sin conectarse, o cuando alguien registra ese número. Una línea caída hace más de 10 min al momento del cambio (el número bloqueado reintentando con 403) no se conserva. Ajustes › Perfil la muestra y la desconecta (`POST /sessions/previous-line/disconnect`).

### Lo que se pausa y lo que se bloquea

- **Seguimientos y recordatorios quedan apagados** al cambiar (`number_change.pausedAutomations`, con aviso en Ajustes). Un número recién estrenado que manda decenas de mensajes a gente que no lo tiene guardado es lo que WhatsApp castiga con un bloqueo. **No volver a encenderlos solos.**
- **Editar, borrar para todos y reaccionar** a un mensaje del número anterior (antes del último `until`, o llegado por la línea anterior) no se ofrecen en la burbuja **y el backend responde 409** (`isPreviousNumberMessage`): la cuenta nueva no es su dueña, WhatsApp descarta la acción en silencio, pero nuestro eco sí la registraba (un "eliminar para todos" borraba el doc mientras el cliente lo conservaba). La guarda va en el backend porque las apps ya instaladas no traen la de la UI. Responder sí se puede: la cita viaja con su texto.

### En la app

- **Puntos de entrada (sólo el owner):** re-vincular una tarjeta pregunta "¿el mismo o uno nuevo?"; el FAB pregunta "¿Este número reemplaza a otro?" **antes** del QR (es el momento natural de quien perdió su línea, y evita llegar a `has_history`); Ajustes › Perfil › "Cambiar a un número nuevo". Todo pasa por `linkWhatsApp()` (`session_linking.dart`) y el asistente `change_number_flow.dart`, que explica todo **antes** del QR porque el cambio ocurre solo al conectar.
- **La línea "Cambio de número"** (`number_change_divider.dart`, tests en `test/number_change_divider_test.dart`) va **por tiempo**, no por etiqueta: así no hubo que tocar un solo mensaje. Viaja en el mismo `Column` que el separador de día, sin agregar elementos a la lista (los índices de `_resolveJump` no se mueven). Si lo último del chat es del número anterior, abajo aparece "Lo que envíes ahora sale de +…": el cliente todavía no conoce el número nuevo.
- **Ajustes ve la pausa en vivo.** El panel escucha el doc y guarda campo por campo (ver *⚙️ Ajustes de sesión*). Antes leía el doc una sola vez, y su "Guardar todo" volvía a encender los automáticos que el cambio había pausado.

**Fase 2 (no está hecho):** juntar dos historiales (`has_history`), volver a vincular el número viejo como línea aparte (`number_replaced`, necesita ids de sesión opacos) y promover la línea anterior a principal sin QR.

---

## 🗑️ Eliminar una sesión (sólo el owner)

Ajustes › Perfil › *Zona de peligro*. Borra la sesión con **todo** lo suyo y no deja nada en WhatHero: chats, mensajes, media, internos, etiquetas, respuestas rápidas, el asistente de IA con sus API keys, reglas, recordatorios, seguimientos, permisos del equipo y credenciales. También cierra WhatHero en el WhatsApp del teléfono. El owner confirma tecleando los últimos 4 dígitos del número: con varias sucursales, el error caro es borrar la equivocada.

### Borrar es fácil; que no resucite, no

Todo vive bajo un doc (`whatsapp_sessions/{sid}` y subcolecciones) y un prefijo de Storage. El problema es cuántas cosas escriben ahí con `set(merge)`: el status y su heartbeat, reintentos a mitad de `startSession`, carpetas de `auth_info` que el arranque restaura, media que termina de subir, ciclos de IA que al quedarse sin socket escalan a humano, lotes de seguimiento con llamadas LLM de segundos, backfills, `PATCH access` y vistas abiertas en otros dispositivos. Cualquiera recreaba el doc o dejaba huérfanos que **reaparecían enteros al revincular el número** (el id del doc es el número).

### El doc es la lápida (`backend/src/services/sessionDeletion.ts`)

1. **`POST /sessions/delete`** marca el doc: `deleting_at`, `deleting_by`, `status: 'deleting'` (para las apps viejas, cuyo dispatcher sólo abre `connected`). La marca que manda es `deleting_at`.
2. **Corta todo lo que escribe:** cancela los ciclos de IA **antes** del socket, hace `logoutAndForget` de cada llave (principal, línea anterior y QR pendiente para re-vincularla, que recibe `link_rejected {reason:'deleting'}`) y borra las carpetas de disco que no estén en memoria. Responde `202 {loggedOut}`.
3. **Job en segundo plano**, tras 2 min de gracia para que termine lo que estaba en vuelo: Storage, luego cada subcolección, luego **verifica que no quede nada** (hasta 3 pasadas), revoca `members/*.access.sessions.{sid}` y **recién ahí** borra el doc.
4. **Si el proceso muere a mitad, se retoma solo.** Al bootear, las lápidas se cargan **antes** de `startExistingSessions` (que salta sus carpetas) y el barrido de fantasmas las retoma cada 15 min.

Reglas que no se pueden romper:
- **Nunca `recursiveDelete(doc)`.** Borra el padre aunque fallen los descendientes y se llevaría la lápida, que es lo único que permite reanudar. Se borra cada subcolección (`listCollections()`, que también ve las que sólo tienen huérfanos) y el doc al final.
- **El prefijo de Storage termina en `/`.** Sin la barra, `…/52155` también abarca `…/521551234…` y borraría los archivos de otra sesión.
- **Nunca purgar un doc sin `deleting_at`.** El job lo comprueba antes de cada pasada.
- **Una llave retirada no vuelve a arrancar** (`forgetKey`/`wasForgotten`). `useMultiFileAuthState` recrea la carpeta borrada: un reintento que estaba a mitad de `startSession` arrancaba con las credenciales en memoria y, si conectaba, creaba un doc nuevo; si no, su `saveCreds` fallaba sin `catch` y tumbaba el proceso.
- **`initializeSession` es el único que crea docs de sesión** y es transaccional: sobre una lápida no escribe nada. `decideSessionTarget` rechaza con `deleting` si cualquier doc en juego es una lápida (re-vincular, cambiar de número o "Agregar número" con ese mismo número).
- **`isSessionGone(aid, sid)`** es la guarda en memoria para los escritores que no leen el doc: status, media, internos (410), backfills, seguimientos. Se limpia cuando el número se revincula y `initializeSession` escribe un doc vivo.
- **`loggedOut` es honesto:** sólo es `true` si había socket abierto y salió el logout. Con la sesión caída no hay por dónde avisarle a WhatsApp, y la app le pide al owner cerrar "WhatHero" en *Dispositivos vinculados*.

### Reglas de Firestore
- **El subárbol va con `match /{collection}/{document=**}`, no con `/{document=**}`.** En rules v2 el comodín recursivo acepta también cero segmentos, o sea, matcheaba el doc de la sesión misma; como las reglas se suman con OR, anulaba toda restricción sobre él (cualquier miembro con acceso podía borrar la sesión entera desde el cliente).
- El doc de sesión: `create`/`delete` sólo el backend; `update` nunca sobre una lápida ni para plantarla (el backend purga cualquier doc con `deleting_at`).
- El subárbol sólo se **escribe** en una sesión viva (`sessionAlive`, +1 lectura por escritura del cliente). Las lecturas no lo exigen: los listeners tienen que poder ver el borrado.

### En la app
- La tarjeta muestra "Eliminando…" sin acciones. El dispatcher salta las lápidas: si la sesión que se ve se elimina, cambia a otra y lo avisa (ver *🔀 Cambiar de cuenta*).
- Si la línea comparte sus respuestas rápidas, el diálogo pregunta si dejarlas en las otras líneas (default) o borrarlas también. Ver *🔗 Respuestas rápidas compartidas*.
- `PATCH access` ahora **reemplaza** `access` con `update`. Con `set(merge)` los mapas se mezclaban en profundidad y quitarle una sesión a un miembro **no se la quitaba** (seguía en las reglas y en los pushes; sólo salía de su lista). Además filtra los grants a sesiones vivas: la pantalla de permisos reenvía lo que leyó.

**Lo que queda fuera de nuestro alcance:** pushes ya entregados, logs de Railway, backups/PITR de Firestore, la caché offline de otros dispositivos hasta que sus listeners vean el borrado, y una subida de Storage desde una vista vieja que llegue **después** del job (las reglas de Storage no miran Firestore; cerrarlo exige reglas cruzadas con permiso IAM).

**Fase 2 (no está hecho):** exportar el historial antes de borrar.

---

## ☁️ WhatsApp Cloud API (Meta oficial)

**Ver guía:** `CLOUD_API_GUIDE.md` (probar en dev con túnel, dar de alta un número real, diagnóstico paso a paso).

Una sesión puede ir por QR (Baileys) o por la API oficial de Meta: `provider: 'cloud_api'` en el doc de sesión. Para el resto del backend es una sesión más: `createCloudApiSocket` (`cloudApiService.ts`) imita la forma del socket de Baileys y los mensajes entrantes entran por `POST /webhook/meta` hasta el mismo `handleSessionUpsertedMessage`. El `sessionKey` es `{accountId}_{sessionId}`, no un UUID.

- **Cada cliente trae su propia app de Meta.** Al conectar da Phone Number ID, WABA ID, Access Token y **App Secret**. Una sola app de WhatHero (Tech Provider + Embedded Signup) sería mejor experiencia, pero exige la verificación del negocio y la revisión de Meta. Queda para después.
- **El access token y el App Secret nunca están en `whatsapp_sessions`.** Viven en `{accounts}/{aid}/cloud_api_secrets/{sid}`, que no tiene regla en `firestore.rules`: ningún cliente los lee, ni el owner (lo fija `rules-tests/`). La app sólo ve `cloud_api_token_hint`. El job de eliminación también los borra.

### El webhook está firmado, y se verifica por sesión
Antes cualquiera podía mandarle un POST al webhook con el número público de un cliente y meterle mensajes falsos en el CRM, con push y respuesta de la IA incluidos.
- **`X-Hub-Signature-256`** es el HMAC-SHA256 del cuerpo **crudo** con la clave secreta de la app que manda el webhook. La ruta guarda los bytes con el `verify` de `express.json`: re-serializar el JSON parseado no da los mismos.
- **La firma se verifica por cambio, con el App Secret de la sesión a la que va** (`isSignedBySessionApp`), no una vez por request con un secreto global. Cada cliente firma con la clave de su app, y conocer la propia no le sirve para meter cambios en el número de otro (lo fija un test).
- **La ruta responde 200 siempre** y lo no firmado se descarta al procesar, con un warn por sesión cada 10 min (`¿El App Secret guardado es el de la app que manda el webhook?`).
- **El alta valida el App Secret con `appsecret_proof`**: Graph rechaza la consulta si la clave no es la de la app que emitió el token. Un App Secret mal copiado falla en la hoja, y no después con los webhooks de esa sesión descartados en silencio. "Actualizar credenciales" puede dejarlo vacío para conservar el guardado.
- **`META_APP_SECRET` es opcional:** sirve de respaldo para sesiones sin clave propia (la futura app de WhatHero). **Sin ninguna clave, producción descarta los webhooks de esa sesión** y lo avisa al hidratarla. En desarrollo los acepta con un aviso, para probar con un túnel.
- **El webhook se asigna sólo por `phone_number_id`.** Nunca por `display_phone_number`: es público y puede coincidir con una sesión de otra cuenta.
- **Para probar en dev hace falta un túnel.** Meta no llega a `localhost`, y la URL de Railway es producción: no conoce las sesiones de `accounts_dev`. Se abre con `cloudflared tunnel --url http://localhost:3000` y se pega `https://<túnel>/webhook/meta` en Meta. La hoja de conexión muestra la URL si la app corre con `--dart-define=WEBHOOK_PUBLIC_URL=https://<túnel>`. Con la app de Meta sin publicar, sólo llegan los webhooks de prueba del panel.

### El alta no escribe a ciegas (`decideCloudApiTarget`, tests en `cloudApiService.test.ts`)
`connectCloudApiSession` escribía `set(merge)` sobre `{dígitos}` sin mirar qué había ahí: pisaba lápidas, convertía en Cloud API una sesión QR viva del mismo número y dejaba conectar el mismo `phone_number_id` en dos cuentas (el webhook entregaba los mensajes de una empresa en el CRM de la otra). Ahora: verificar con Meta → decidir → suscribir la app al WABA → secreto → doc.
- Rechaza (409, con `reason` y un mensaje para la hoja) `wrong_number`, `deleting`, `phone_number_id_in_use`, `in_use`, `number_replaced` y `qr_session_exists`. Son las mismas reglas que el QR (ver *📲 Cambiar de número*).
- **"Actualizar credenciales" manda `intoSessionId`.** Las credenciales de otro número se rechazan (`wrong_number`) en vez de abrir una segunda sesión.
- **Las plantillas mandan `tempId`** (uno por plantilla elegida, el mismo en cada reintento): si el envío vence por timeout pero salió, `sendDedupe` devuelve ese mensaje en vez de mandarle (y cobrarle) la plantilla dos veces al cliente. `/send-template` exige `languageCode` (no adivina `en_US`) y acceso a la sesión.
- **El alta suscribe la app del cliente a su WABA** (`subscribeAppToWaba`: `POST /{waba}/subscribed_apps`, idempotente). Meta sólo entrega los eventos de un WABA a las apps suscritas a él. En la primera prueba (21-oct-2026) todo estaba en verde, enviar funcionaba y no llegaba ni un mensaje del cliente. Antes de suscribir comprueba que el Phone Number ID sea de ese WABA: con un WABA equivocado la sesión quedaría igual de muda. Si Meta no deja (token sin `whatsapp_business_management`), el alta falla con la explicación en vez de quedar "conectada" sin recibir. **El campo `messages` del webhook lo sigue activando el cliente** en su app: es configuración de la app, no del WABA.
- **El doc lo escribe `initializeSession`** (con `extra` para los campos `cloud_api_*`): no escribe sobre una lápida, pone `connected_at` (por ahí ordena "Mis Cuentas") y levanta `isSessionGone`. El secreto va **antes** que el doc, para que el doc nunca diga "connected" sin un token con el que hidratarlo.

### Hidratación (`loadCloudApiSessionsOnBoot`)
Al arrancar se cargan en memoria todas las sesiones Cloud API (`listDocuments`, para incluir cuentas sin doc propio).
- **Salta lápidas** (`deleting_at` / `isSessionGone`). Miraba un campo `deleting` que no existe: una sesión eliminada volvía a la vida y sus mensajes recreaban el subárbol que el job estaba borrando.
- **No recrea las que ya están en memoria** (perderían `contactNames`, `pendingSenders`, `aiConfig`). El `status` lo escribe `writeSessionStatus`, como a todas.
- **Un `phone_number_id` desconocido recarga a lo sumo una vez cada 5 min.** Antes cada webhook desconocido releía todas las cuentas. Pasa todo el tiempo: el número de prueba conectado en dev con el webhook de Meta apuntando a Railway.

### Ediciones y borrados: lo que Meta deja y lo que no
En QR se edita y se borra para todos lo enviado, y se ve lo que el cliente edita o borra. En Cloud API no se puede igualar del todo, y no es nuestro: es lo que Meta expone (revisado el 12-dic-2026).

| | Número normal (todos los de hoy) | Coexistencia (app Business + Cloud API) |
|---|---|---|
| Editar o borrar para todos lo enviado | No existe en la API | Tampoco |
| El cliente edita | `unsupported` con `unsupported.type: 'edit'` (#131051), **sin id del original y sin el texto nuevo** | `type: 'edit'` con `edit.original_message_id` y el contenido |
| El cliente borra | No llega nada | `type: 'revoke'` con `revoke.original_message_id` |

Hasta el 12-dic-2026 el webhook no tenía rama para ninguno de los tres y los descartaba **sin un log**: si el cliente cambiaba "martes" por "jueves" en su cita, el operador seguía viendo "martes".

- **Lo enviado:** el menú del mensaje dice "La API oficial de WhatsApp no lo permite" en vez de esconder Editar y Eliminar para todos (`message_bubble.dart`, test en `test/message_options_cloud_api_test.dart`). El backend responde 409 a una app vieja que lo intente.
- **Número normal: la edición se anota en el chat, no en `messages/`** (`customerEditService.ts`; reglas en `customerEdits.ts`, tests en `customerEdits.test.ts`). Va en `customer_edits: [{id, at, messageId?, preview?, from?, to?}]` (las 20 más nuevas). Un doc en `messages/` lo leerían la IA, los pendientes, la lista, el buscador y la ventana de 24 h como palabras del cliente. La app lo pinta como una línea por tiempo, igual que el cambio de número (`customer_edits.dart`, tests en `test/customer_edits_test.dart`).
- **Cuál editó se deduce; Meta no lo dice.** Sólo se edita en los 15 min siguientes, y sólo texto o el pie de una foto, video o documento. Con un solo candidato en esa ventana, la línea lo cita y aclara que se ve el texto original. Con varios, da el rango de horas; sin ninguno, "editó un mensaje". El minuto de margen sólo puede volver "rango" la respuesta, nunca nombrar el mensaje equivocado.
- **El chat vuelve a Pendientes** (`marked_pending`), sin push. Lo limpian responder y "Listo". **La IA cede si la edición es fresca:** no ve el cambio, y su respuesta limpiaría la marca (`resetUnrespondedCount`) y la edición pasaría desapercibida.
- **No toca `lastIncomingTimestamp`.** No sabemos si una edición abre la ventana de 24 h; darla por abierta haría fallar el envío con #131047.
- **Nunca crea el chat** (transacción con `update`). Una edición repetida (Meta reintenta, y tras un reinicio el dedupe en memoria ya no la recuerda) no se anota dos veces: el `id` es el wamid del aviso.
- **Coexistencia:** `edit` y `revoke` se convierten en el `protocolMessage` 14 / 0 de Baileys y entran por el mismo merge que QR: "(editado)", buscador y preview, y el borrado como evidencia. No hay número así para probarlo: lo fijan tests con los ejemplos de Meta (`cloudApiService.test.ts`). Probarlo de punta a punta con el primero que entre por Embedded Signup.
- **Una edición o un borrado del cliente nunca crean el mensaje** (QR y Cloud, `firestoreService.ts`). Es `update`, y si el original no está guardado sólo queda el log `[Edit]` / `[Revoke] … no está guardado`. Con `set(merge)` quedaban docs parciales sin timestamp y entradas huérfanas en el buscador. Misma regla que los acuses.
- **Nada se descarta sin rastro:** un `unsupported` que no es edición y un tipo sin manejar (`system`, `order`…) dejan un `console.warn` con el tipo. Con esos logs se decide qué más mostrar.

### Pendiente: un miembro restringido crea sesiones que no puede ver
21-oct-2026: un miembro con sesiones específicas agregó un número por Cloud API, el backend respondió OK y el número no apareció en su "Mis Cuentas". Una sesión nueva nace sin `allowedUids` y sin grant en `members/{uid}.access.sessions`, así que `visibleSessionsQuery` no se la devuelve. **Con QR pasa lo mismo desde antes.** Falta decidir quién puede agregar números: sólo owner y acceso total, o que quien lo agrega reciba acceso. Mientras tanto, si alguien dice "lo conecté y no aparece", lo primero es preguntar con qué usuario entró.

**Fase 2 (no está hecho):** una app de WhatHero con Embedded Signup (Tech Provider), pasar una sesión QR a Cloud API conservando el historial (`qr_session_exists`), mandar `appsecret_proof` en todas las llamadas a Graph (hoy sólo en el alta: un cliente con "Exigir clave secreta de la app" activado no podría enviar), chequeo de acceso por sesión en `/send-message` (`/send-template` ya lo tiene) un `logout` en el adaptador (hoy, al eliminar una sesión Cloud API, la app pide cerrar WhatHero en *Dispositivos vinculados*, que no aplica), mostrar otros `unsupported` del cliente (encuestas, invitaciones…) cuando el log diga cuáles llegan de verdad, y las ediciones que el negocio hace desde la app Business en Coexistencia (`smb_message_echoes`).

---

## 📝 Plantillas propias (crear, revisar, enviar)

El owner crea plantillas desde Ajustes de la sesión › Perfil › *Plantillas de WhatsApp* (`lib/features/templates/`) y las manda a revisión de Meta. Las envía cualquiera con acceso a la sesión, desde el selector del chat. Guía operativa: `CLOUD_API_GUIDE.md`, *Plantillas propias*.

- **La fuente de verdad es Meta, no Firestore.** `listMetaTemplates` lee el WABA en cada apertura (paginado, hasta 1 000). El estado cambia allá (aprobada, pausada, recategorizada) y una copia nuestra se desincronizaría. Pide `quality_score` y `rejected_reason` y, si Graph rechaza un campo (#100), repite con los básicos: perder el motivo de rechazo no puede dejar a nadie sin enviar.
- **Las reglas de formato viven en un solo lugar: `metaTemplates.ts`** (tests en `metaTemplates.test.ts`). Copian lo que Meta rechaza por formato (variable al inicio o al final, #2388299; variables sin ejemplo; llaves sueltas; largos; límites de botones) y devuelven **todos** los errores juntos. La app no valida reglas: sólo limita largos y detecta las variables para pedir sus ejemplos.
- **Se crean siempre con variables con nombre** (`parameter_format: 'named'`, `{{nombre}}`). Así un disparador podrá llenar `{{nombre}}` con el contacto sin depender del orden de `{{1}}`.
- **Sólo el owner crea y elimina** (`isAccountOwner`). Viven en la cuenta de Meta del cliente, las de marketing se cobran y **borrar una aprobada bloquea ese nombre 30 días**. Eliminar va por `hsm_id` + `name`: con `name` a secas Meta borra ese nombre en **todos** los idiomas.
- **Las respuestas rápidas se ordenan solas** antes que los botones de enlace y llamada: Meta rechaza mezclarlas.
- **Borrar exige que el usuario del sistema esté asignado a la *cuenta de mensajes*.** Meta separa *Cuentas de WhatsApp* (una por número) de *Cuentas de mensajes* (el WABA, donde viven las plantillas) y no hereda la asignación de una a la otra. Con el usuario sólo en la primera se envía, se lista y se crea, pero borrar responde `#100 Need permission on either WhatsApp Business Account or owner/shared business`, sin subcódigo (primer número de producción, 23-oct-2026). Antes de dar con esto se descartaron, con pruebas contra Graph, el token, sus permisos, el modo desarrollo de la app y la forma de la petición: falla igual en v21 y v23, por `hsm_id`, por `name` o por `hsm_ids`. Para verlo: `GET {WABA}/assigned_users?business={id}`.

### El selector de envío no deja pasar lo que no sabe enviar
`MetaTemplateModel` (`lib/features/templates/meta_template.dart`, tests en `test/meta_template_test.dart`) sabe qué hay que llenar: variables numeradas o con nombre (con `parameter_name`), y el final de un botón de enlace variable. **Antes sólo contaba `{{1}}`:** una plantilla con `{{nombre}}`, con imagen en el encabezado o con botón variable aparecía como enviable y Meta rechazaba el envío con el operador frente al cliente. Lo que todavía no soporta (encabezado multimedia, botón de código, carrusel, autenticación) sale con 🚫 y su motivo.
- **El backend colapsa los espacios de cada variable** (`sanitizeTemplateSendComponents`): Meta rechaza saltos de línea, tabuladores y 4+ espacios seguidos, y un nombre de contacto raro no puede tumbar un envío.
- El selector dice cuántas plantillas siguen **en revisión**: quien acaba de crear una no la ve ahí y creería que se perdió.

### Antes de los envíos automáticos por disparador (Fase 2: leer todo antes de diseñarla)
1. **Meta deja de aceptar plantillas de marketing por Cloud API el 13-oct-2027** (las cuentas creadas desde el 13-abr-2027 ya no pueden). Pasan a la Marketing Messages API. El envío tiene que elegir el endpoint según la categoría **actual**, en una sola función. Utilidad y autenticación siguen en Cloud API.
2. **La categoría la decide Meta y puede cambiar** después de aprobada (webhook `template_category_update`). Un disparador lee la categoría al enviar, nunca la que tenía al configurarse: cambia precio y endpoint.
3. **Opt-in obligatorio.** La política de Meta exige permiso para mensajes que inicia la empresa. Escribir en frío a números que nunca dieron su número trae bloqueos y reportes; Meta baja la calidad y el límite diario, y puede restringir el número del cliente. Cada contacto automatizado necesita su registro de opt-in.
4. **Idempotencia persistente por evento.** `sendDedupe` vive en memoria 10 min; un disparador necesita un doc por evento creado con `create()` **antes** de enviar, o un redeploy a mitad de un lote cobra y manda dos veces.
5. **Errores que cortan, no reintentan:** #131050 (el cliente dejó de aceptar marketing: no volver a escribirle), #131049 (Meta limitó el marketing a ese usuario), #132015/#132016 (plantilla pausada o desactivada: apagar el disparador y avisar al owner). #130429 y #131056 son de ritmo: backoff.
6. **Llenar las variables en el backend.** Hoy las arma la app; con dos llenadores (app y disparador), la app debería mandar valores y el backend armar los `components` desde la definición de la plantilla.
7. **Webhook `message_template_status_update`**, para avisar "aprobada/rechazada" por push y apagar disparadores al pausarse. Hoy se descarta en silencio: su `value` no trae `messaging_product` ni `phone_number_id`. Se rutea por `entry.id` (el WABA) y hay que suscribir ese campo en la app de Meta de cada cliente.

El API pública (abajo) ya resolvió 2, 4, 5 y 6 para los envíos desde fuera. Un disparador interno tiene que reusar sus piezas (`buildTemplateSend`, el registro de `api_sends`, `mapMetaSendError`, `marketing_opt_out_at`), no hacer las suyas.

**Fase 2 (no está hecho):** editar plantillas (Meta deja editar aprobadas 1 vez por día y 10 por mes), encabezado con imagen o video (necesita la Resumable Upload API con el App ID), botón de enlace variable en el editor y apelar desde WhatHero.

**Pendiente aparte:** `GRAPH_API_VERSION` es `v21.0`, que Meta retira el 21-ene-2027. Las llamadas no fallan, pero pasan solas a la versión más vieja disponible y el comportamiento puede cambiar sin aviso. Subirla y probar envío, plantillas y alta antes de esa fecha.

---

## 🔑 API pública (enviar plantillas desde otro sistema)

Un sistema externo manda plantillas aprobadas desde una sesión **Cloud API** con una llave que el owner crea en *Mis Cuentas › 🔑 Llaves de API*. El primero es AgendaCool (otro proyecto de Firebase): cada mañana manda un seguimiento a quien hizo el onboarding y no compró. Es el primer envío automático de WhatHero y la base del SaaS: cada cliente saca sus llaves.

### El contrato
`POST /api/v1/messages/template`, `Authorization: Bearer whk_…`, cuerpo `{from, to, template, language, variables, contactName?, idempotencyKey}`. Responde `{id, status: 'accepted', to, replayed}`. Cada error trae un `code` estable y una `action`: **stop** (detén el lote: llave, sesión o plantilla), **skip** (sigue con el siguiente contacto) o **retry** (reintenta éste más tarde con la misma `idempotencyKey`). El catálogo vive en `publicApiErrors.ts`. **Un código publicado no cambia de significado ni de acción**: hay sistemas decidiendo con él. Agregar uno nuevo sí se puede.

- **Sólo Cloud API, nunca QR** (`session_not_cloud_api`). Mandar en lote por QR a gente que no te escribió es justo lo que WhatsApp banea.
- **Quien llama manda valores, no `components`.** `buildTemplateSend` (`metaTemplates.ts`, port de `MetaTemplateModel`) los arma desde la definición de Meta, que se cachea 5 min por sesión. Si la definición en cache bloquearía el envío (no existe, no aprobada), se reconfirma con Meta: pudo aprobarse hace un minuto. Una variable con nombre llena el encabezado y el cuerpo por igual. Todavía no soporta encabezado con media, botón de enlace con final variable ni variable numerada en el encabezado (`template_unsupported`). La app sigue armando sus propios `components`; cuando migre, tiene que pasar por aquí.
- **"Número sin WhatsApp" no se sabe al enviar.** Cloud API acepta el mensaje y avisa minutos después por webhook (#131026). Queda como fallido en el chat, y repetir la petición con la misma `idempotencyKey` devuelve `deliveryStatus: "failed"` con el motivo.

### Llaves (`apiKeys.ts`)
- Formato `whk_<keyId 16 hex>_<secreto>`. Del secreto sólo se guarda el sha256; con 256 bits aleatorios no hace falta un hash lento. Nunca se loguea la llave, sólo el `keyId`.
- Viven en la raíz `api_keys` / `api_keys_dev` (`API_KEYS_COLLECTION` en `env.ts`): la llave tiene que encontrar su cuenta con una sola lectura por id. **No tienen regla en `firestore.rules`**: ningún cliente las lee, ni el owner (lo fija `rules-tests/`). La app usa `GET /api-keys`, `POST /api-keys` y `POST /api-keys/revoke`, y sólo el owner.
- Revocar invalida la caché en el acto (proceso único). `last_used_at` se escribe como mucho una vez por minuto.
- Los límites viven en memoria: 20 de ráfaga + 1/s por llave, y 20 intentos fallidos por minuto por IP **antes** de leer Firestore. La IP es la última de `X-Forwarded-For`, la que agrega Railway: lo de antes lo escribe el cliente. Un redeploy reinicia los contadores.
- Sin sesiones elegidas, la llave envía desde todas las sesiones Cloud API, también las que se conecten después. Eliminar una sesión la quita de `session_ids` y borra sus `api_sends`.

### Nunca dos veces (`apiSends.ts`)
Cada envío tiene un registro `{accounts}/{aid}/api_sends/{sha256(idempotencyKey)}`. Está a nivel cuenta y sin regla: si un cliente pudiera borrarlo, podría hacer reenviar algo que ya salió.

1. **Se lee antes de validar.** Lo que ya salió devuelve lo mismo (`replayed: true`), aunque la plantilla se haya pausado después. Si la misma llave llega con otro contenido es `idempotency_conflict`; el fingerprint toma `to` en dígitos tal como vino y no cuenta `contactName`.
2. **Se valida sin escribir.** Un rechazo (plantilla, variables, opt-out) no consume la llave: corregido el problema, se reenvía.
3. **Se reclama en una transacción** (`sending`) justo antes de llamar a Meta.
4. Si Meta respondió OK, el registro pasa a `sent` **antes de pintar la burbuja**; no invertir ese orden. Si Meta respondió un error, pasa a `failed`: no salió, y un reintento sí reenvía. Si Meta **no respondió** (timeout de 30 s, red caída, proceso muerto, `sending` de más de 2 min), queda `in_doubt` → `send_in_doubt`, y **no se reenvía nunca**: pudo haber salido. Es el precio de no duplicar.
5. **`biz_opaque_callback_data: "whathero_api:<id>"`** viaja en cada envío y vuelve en cada acuse del webhook. `applyApiSendStatus` pasa un `sending`/`in_doubt` a `sent` y, si el proceso murió antes, pinta la burbuja con lo guardado en el registro. `inFlight` evita que la pinte el webhook mientras el request sigue vivo.

Los registros no tienen TTL: se acumulan, pero son pocos por día.

### En el chat
- **Remitente** `{type: 'bot', name: '<llave> (API)', via: 'api'}` y doc con `sentVia: 'api'`, `apiKeyId`. La burbuja dice "AgendaCool (API) · Plantilla (nombre)" sin tocar Flutter. `bot` lo deja fuera de la guarda de choque, como reglas y recordatorios.
- **No cuenta como atención** (`isApiSend` en la rama `fromMe` de `handleSessionUpsertedMessage`): no cede la IA, no resetea pendientes, no marca leído en el teléfono ni dispara reglas *outgoing*. Si el lead había escrito, sigue pendiente para un humano, y pendientes y recibos de lectura siguen de acuerdo. Su respuesta entra como cualquier mensaje: IA y discriminador según la configuración de la sesión.
- **Nombre:** el `contactName` del API se escribe en el chat. En Cloud API, el nombre de perfil de WhatsApp sólo llena un chat **sin nombre**: antes lo pisaba en cada mensaje, y "Ana López" se volvía "Anita 🌸" en cuanto respondía. Se mira primero el cache; si no está, se lee el chat una vez por contacto y por arranque.

### Quien dejó el marketing
`marketing_opt_out_at` vive en el doc del chat. Lo marca el #131050 o #498 de un acuse fallido (de cualquier plantilla, también las de la app), y también `user_preferences` con `stop`; `resume` lo borra. `marketing_pref_at` ordena los avisos, porque Meta los reintenta durante días y uno viejo no puede pisar uno nuevo. El API rechaza sólo las plantillas **MARKETING** (`recipient_opted_out`): las de utilidad siguen saliendo.
- Sin chat no se marca nada, para no crear chats fantasma: si algún día se le escribe, Meta lo vuelve a avisar sin costo.
- `user_preferences` sólo llega si el cliente suscribió ese campo en su app de Meta, y Meta lo está liberando poco a poco. Sin él, el #131050 cubre el "detener" pero nunca el "reanudar".
- **El opt-in es de quien llama:** WhatHero no guarda consentimiento. AgendaCool sólo le escribe a quien aceptó recibir WhatsApp en el onboarding.

Las reglas viven en `apiKeys.test.ts`, `apiSends.test.ts`, `metaTemplates.test.ts`, `cloudApiService.test.ts` y `rules-tests/`.

**Fase 2 (no está hecho):** avisos de vuelta al sistema externo (webhooks salientes) o un `GET` de estado, documentación pública, "BAJA" automática, cuotas y cobro por plan, la app usando `buildTemplateSend`, ver y limpiar el opt-out desde la app, encabezado con media y botón de enlace variable, TTL para `api_sends` y límites que sobrevivan a un redeploy. **Antes del 13-oct-2027**: mandar MARKETING por la Marketing Messages API según la categoría actual (ver punto 1 arriba).

---


## 📣 Campañas de seguimiento (darle instrucciones al asistente)

El barrido diario sólo miraba los chats cuyo último mensaje fue **ayer**. Ahora el owner escribe una instrucción ("de los últimos 7 días, a los que preguntaron por microblading y no compraron, mándales: *Faltan x días para el fin de la promo…*") desde el megáfono 📣 de la lista de chats. La IA la convierte en un plan, el owner lo confirma en la tarjeta **"Esto entendí"**, el backend revisa las conversaciones del periodo y cada cliente que coincide queda **por revisar** con su mensaje. Nada sale sin que alguien lo apruebe. Lo aprobado sale solo, espaciado.

Piezas: `followupCampaigns.ts` (puro, con tests), `followupOutbox.ts` (el ritmo, con tests), `followupCampaignService.ts` (Firestore, IA y WhatsApp). En la app: `lib/features/followups/`.

### La IA interpreta, el backend calcula, el humano confirma
- **La IA no hace aritmética de fechas.** Devuelve `{kind:'last_days', days:7}` o `last_month`, y `resolvePeriod` calcula los límites en la zona de la sesión. "Últimos 7 días" va de las 00:00 de hace 7 días hasta ahora. Tope de 90 días.
- **El plan no escribe nada** (`POST /followup-campaigns/plan`). La tarjeta muestra las fechas exactas, cuántas conversaciones se revisan, el mensaje como lo verá "Ana" hoy y lo que falta (`missing`). Lo que no dijo (periodo, mensaje, fecha límite) se pide, no se inventa.
- **El mensaje es el del owner, palabra por palabra.** El plan sólo corrige faltas evidentes y cambia "faltan x días" por `{faltan_dias}`. Variables: `{nombre}` (primer nombre usable o se quita sin dejar huecos), `{faltan_dias}` ("Faltan 3 días" / "Falta 1 día" / "Hoy es el último día") y `{fecha_limite}`. Cualquier otra `{…}` se rechaza: saldría literal al cliente.
- **Las variables de fecha se llenan al ENVIAR**, no al analizar: lo aprobado hoy que sale mañana dice los días de mañana. La app tiene una copia de esa regla para la vista previa (`followup_message.dart`); los tests de los dos lados fijan las mismas frases.
- **"Adaptar el saludo"** (opcional): la IA agrega una frase sobre lo que preguntó el cliente. Si su versión pierde una variable o una cifra (`$200`), se usa el texto exacto (`adaptedKeepsOffer`).

### Quién entra
1. **Sin gastar IA** (`structuralSkip`): grupos, `followup_opt_out`, `marketing_opt_out_at`, **chats pendientes** (esperan una respuesta, no la promo), actividad en las últimas 12 h, seguimiento recibido en los últimos 7 días, propuesta ya aprobada o de otra campaña abierta.
2. **La IA lee hasta 80 mensajes** y responde `{match, reason, quote}`. Recibe el periodo, a quién sí, a quién no y las reglas "A quién NO" de Ajustes. Ante la duda, no entra; una respuesta ilegible tampoco (`parseCandidateJson`).
3. **La cita se verifica** (`verifyEvidence`): tiene que existir en un mensaje del CLIENTE. Si la IA la inventó, se descarta la cita, no el candidato.
- Tope de 600 chats por campaña (los más recientes), concurrencia 3, progreso al doc cada página. 8 errores de IA seguidos fallan la campaña con "revisa la llave". Si el proceso muere, se retoma desde `cursor` al reconectar la sesión.

### Una propuesta por chat (`followup_queue/{chatId}`)
- **El doc se llama como el chat a propósito:** dos campañas no le escriben dos veces al mismo cliente. `writeProposal` (transacción) no pisa una propuesta aprobada, en envío o `in_doubt`, ni una pendiente de otra campaña, ni lo que el owner ya decidió en la misma campaña retomada. El barrido diario escribe por la misma función (`source: 'daily'`) y salta los chats con propuesta abierta.
- **Se guarda el `lastMessageId` del chat al analizar.** Si cambió antes de escribir, la IA decidió sobre una conversación vieja y no se encola.
- **Se cierra sola cuando el chat se mueve** (`closeOnActivity`, llamado desde `handleSessionUpsertedMessage`): si escribe el cliente → `stale`; si contesta alguien del equipo (CRM o celular) → `handled`, que cuenta como el seguimiento de la semana. Por eso mandar el borrador precargado en el composer ya no escribe nada desde la app. El conjunto de chats con propuesta abierta vive en memoria: un `has` por mensaje, no una lectura.
- **`/delete-chat` la borra y la consolidación LID la mueve**, como a los internos.
- Estados: `pending → approved → sending → sent`, o `rejected`, `stale`, `handled`, `expired`, `cancelled`, `failed` (se puede reintentar) e `in_doubt`. El chat doc refleja cada uno en `followup_status` (`chatFollowupStatus`): `queued` sigue alimentando el chip "Seguimiento".
- Vence al terminar el día de la fecha límite, o a los 7 días sin ella.

### El goteo (`followupOutbox.ts`)
Mandar decenas de mensajes en minutos a gente que no te tiene guardado es lo que WhatsApp castiga con un bloqueo, y en QR el número es del cliente.
- **Uno cada 60–150 s al azar, de 9:00 a 20:00 en la zona de la sesión, tope de 80 al día.** Fuera de horario o con la sesión caída espera, no falla. `FOLLOWUP_GAP_MS` acorta el ritmo **sólo fuera de producción**.
- **3 fallos seguidos pausan el goteo** (puede ser un bloqueo; insistir lo empeora). Lo reanuda una persona. El cambio de número también lo pausa.
- **Cada envío se reclama en una transacción** con el chat recién leído (`checkSendable`): si la conversación se movió desde el análisis, el cliente quedó pendiente o pidió no recibir mensajes, no sale. Mismo patrón que `apiSends.ts`: un envío sin respuesta en 30 s queda `in_doubt` y **no se reintenta nunca**. Al reiniciar, un `sending` cuyo `messageId` está en el chat pasa a `sent`; si no, a `in_doubt`.
- El eco lleva `{type:'bot', name:'Seguimiento', via:'followup'}` (puesto ANTES de enviar, como en `sendAsHuman`), así no cierra su propia propuesta. Como todo saliente, resetea pendientes y marca leído.
- El estado del goteo para la franja de la app vive en `followup_outbox/state`. Sólo se escribe cuando cambia: una sesión caída re-mira cada minuto y serían 1 440 escrituras al día.

### Permisos y reglas
- **Lanzar y cancelar: sólo el owner** (`isAccountOwner`): gasta la llave de IA del cliente y termina en mensajes a muchos clientes. **Revisar, aprobar, rechazar, editar y pausar: cualquiera con acceso a la sesión** (`canAccessSession`). Pausar nunca es lo peligroso.
- **`followup_queue`, `followup_campaigns` y `followup_outbox` sólo los escribe el backend** (`backendOnlySessionCollection` en `firestore.rules`). Si la app pudiera, un `status: 'approved'` puesto a mano saltaría la revisión, y un `sent` borrado haría reenviar. Las apps viejas que todavía escriben la cola al descartar fallan en silencio (ya iba en `try/catch`).
- **Ninguna consulta nueva necesita índice compuesto:** la cola se lee por una sola igualdad (`campaignId`, `source` o `status`) y se ordena en memoria.
- **Despliegue: backend → reglas → app.** La app nueva llama endpoints que el backend viejo no tiene.

### La revisión vive debajo del chat (capa, no ruta)
Campañas y Revisar eran rutas apiladas sobre la lista, y el chat es un widget de `ChatsScreen`. Para mostrarlo, "Ver conversación" las cerraba todas: al volver, el operador caía en la lista y tenía que entrar otra vez a la campaña, propuesta por propuesta, y perdía la pestaña y el scroll. Ahora son una **capa** de `ChatsScreen` (`_followupsOpen`), como la galería de medios. El chat se abre encima y volver la muestra tal como estaba, al instante y sin volver a leer Firestore. Campañas → Revisar navega dentro de un `Navigator` anidado de la capa.
- **La revisión está al frente ⟺ está abierta y no hay chat abierto** (`_followupsInFront`, derivado de `selectedChatPhone`). No hay un flag de "tapada", a propósito: cualquier forma de abrir un chat (Ver conversación, push, bandeja, lista, buscador, galería) la tapa sola, así que un chat no puede quedar abierto invisible debajo de ella. **No agregar un flag de "tapada".**
- **Abrir 📣 cierra el chat abierto** (en escritorio; en móvil el megáfono sólo se ve sin chat). Si la revisión estaba detrás, 📣 la muestra donde se quedó.
- **En escritorio el chat lleva flecha sólo con la revisión detrás** ("Volver a la revisión"). Sigue ahí aunque se toque otro chat de la lista: la revisión sigue abierta hasta que alguien la cierra.
- **Campañas es la primera ruta del `Navigator` anidado**: el AppBar no pone flecha solo, la pone `onClose`. `Navigator.of(context)` adentro resuelve al anidado. Los diálogos (`showDialog`) siguen yendo al raíz.
- La capa muere al cerrarla o al cambiar de sesión: el dispatcher remonta `ChatsScreen` y se la lleva.
- **Costo aceptado:** en iOS, deslizar desde el borde ya no cierra Campañas (sí vuelve de Revisar a Campañas).
- Tests en `test/followups_layer_test.dart`: pestaña, scroll, el atrás encadenado y el foco.

### De paso se cerraron
- `/send-reminders` y `/run-followups` no tenían auth: con un `accountId` y un `sessionKey` cualquiera podía mandarle recordatorios a todos los clientes de una cuenta ajena o gastarle la IA. Ahora exigen token y owner. El cron interno llama a los servicios directo.
- **El comando "enviar recordatorios" por WhatsApp ya no existe.** Se leía en los mensajes ENTRANTES: cualquier cliente que lo escribiera disparaba el lote de recordatorios a todos los demás, y su mensaje desaparecía sin quedar pendiente. Lo reemplaza el botón **"Enviar ahora"** del owner en Ajustes › Conexión (`POST /send-reminders`, en segundo plano). **No volver a leer comandos del operador en mensajes entrantes:** desde un dispositivo vinculado no se distingue al operador de un cliente.
- **Los recordatorios salen una vez por día** (`remindersRanToday`, tests en `reminderService.test.ts`). No tienen dedupe por cita, así que un segundo lote el mismo día le mandaba a cada cliente su recordatorio dos veces. Cada corrida deja `reminder_last_run` en el doc de la sesión, marcado `running` **antes** del primer envío: el cron se salta el día si ya salió algo o si una corrida quedó a medias (el proceso murió), y "Enviar ahora" pide confirmación (`force`). Una corrida de hoy que no mandó nada (todo falló) sí deja reintentar. Tampoco corren dos lotes a la vez en el proceso.
- El barrido diario escribía el chat con `set(merge)`: un chat borrado mientras la IA pensaba renacía como fantasma. Ahora `update`.

**Fase 2 (no está hecho):** aprobar, rechazar o editar la propuesta desde el chat abierto (una franja cuando `followup_status == 'queued'`), que quita la vuelta a la revisión; que ↑/↓ del chat recorran *Por revisar*; campañas con plantilla aprobada en Cloud API (hoy un chat con la ventana de 24 h cerrada no se deja aprobar), lista chat por chat de por qué no entró, push al terminar el análisis, adjuntar una imagen al mensaje, campañas recurrentes y métricas de respuesta por campaña.

---

## ⚙️ Ajustes de sesión: cada cambio se guarda donde se hace

`SessionSettingsPanel` tenía un botón fijo "Guardar Todos los Cambios" que hacía **un solo `update` con unos 25 campos copiados de la memoria del panel**. Etiquetas y Respuestas ya se guardaban solas, así que el botón confundía. Además, cada guardado reescribía lo que no habías tocado: lo que otro operador cambió con el panel abierto, o la pausa de los automáticos que hace el backend al cambiar de número.

- **Controles (switches, selectores, horas, slider): al instante, y sólo su campo.** Todo pasa por `_saveFields`, el único que escribe el doc desde el panel. El proveedor guarda `ai_provider` y `ai_model` juntos, el slider guarda al soltar (`onChangeEnd`) y `ai_active_hours` se escribe como mapa completo. Debajo del título, *Guardando… / ✓ Guardado* confirma cada cambio. Un error sale en un SnackBar.
- **Texto: botón propio.** `DraftTextController` y `DraftSaveBar` (`session_settings_fields.dart`) muestran *Sin guardar · Descartar · Guardar* sólo cuando el campo cambió. **No es autoguardado, y es a propósito:** el backend cachea `getAIConfig` 60 s, y unas instrucciones a medio escribir le estarían contestando a clientes reales. Todo se guarda recortado, también las API keys (una llave pegada con un salto de línea no autentica).
- **Es una pantalla completa, y se abre sólo con `openSessionSettings()`** (lista de chats, chat abierto y *Mis Cuentas*). Antes era una hoja al 85 %, y con cinco pestañas, prompts largos y hojas encima se quedaba corta. Además, un arrastre sin querer la cerraba. En escritorio el contenido se limita a 760 px. El AppBar dice de qué sesión son los ajustes: si llega un push de otra cuenta, el dispatcher cambia la lista de abajo y esta pantalla sigue arriba. Como es una ruta opaca, mientras estás en Ajustes no cuentas como "en el chat" para la presencia del equipo (igual que en *Mis Cuentas*).
- **Salir guarda lo escrito** (`PopScope.onPopInvokedWithResult` → `_flushDrafts`) y lo avisa. No se pregunta "¿descartar cambios?": hacerlo exige `canPop: false`, que en iOS apaga el gesto de volver mientras haya cambios. Para tirar un borrador está *Descartar*.
- **El panel escucha el doc en vivo** (`snapshots()` en `initState`). Lo que cambie el backend u otro operador aparece solo, y si el servidor rechaza una escritura, el snapshot del rollback devuelve el control a su valor sin código para revertir. **`applyServer` no pisa un borrador:** sólo toca el texto si el valor guardado cambió de verdad y el campo no tiene cambios ni se está guardando. Si un guardado falla, el texto se queda y vuelve a *Sin guardar*, llegue el rollback antes o después del error. Las reglas viven en `test/session_settings_fields_test.dart`.
- **Lo que se ve es lo que se guarda** (`sessionSettingsDisplayGaps`). Sin `ai_response_delay_ms`, el backend espera 1 500 ms, mientras el slider dice 15 s. El botón global lo tapaba porque escribía la pantalla entera. Guardando campo por campo, activar la IA en una sesión nueva la dejaba respondiendo a los 1,5 s. Ahora, lo que el panel muestra y el doc no tiene (la espera, también un valor fuera de 8 a 30 s; proveedor, modelo, instrucciones y mensaje de recordatorio por defecto) viaja en la primera escritura. **Un default nuevo que el panel muestre y el backend no comparta va ahí.**
- **Si la lectura falla, se muestra el error con Reintentar, nunca un formulario.** El panel viejo caía a los defaults, y su "Guardar" los escribía encima de la configuración real. Con la sesión en lápida, el panel lo dice y no deja editar. No se cierra solo: al eliminar desde el propio panel, la lápida llega con el diálogo de confirmación todavía abierto.
- **"Enviar ahora" guarda primero** la URL y el mensaje del recordatorio. El backend lee lo guardado, y antes salía el mensaje viejo.
- `ai_media_allowlist` no se escribe: es de sólo lectura hasta que la IA lea media.

---

## 📦 Dependencias iOS: sólo Swift Package Manager

**iOS no tiene CocoaPods.** No hay `ios/Podfile`, ni `Podfile.lock`, ni `Pods/`. Los 14 plugins con código nativo iOS —Firebase completo, `just_audio`, `file_picker`, `image_picker_ios`, `video_player_avfoundation`…— se resuelven por SPM a través de `ios/Flutter/ephemeral/Packages/FlutterGeneratedPluginSwiftPackage`, y hasta el propio engine llega por ahí (`FLUTTER_FRAMEWORK_SWIFT_PACKAGE_PATH`).

- **Nunca correr `pod install` en `ios/`.** Recrea el estado híbrido: vuelve el `Pods/`, vuelven las dos fases `[CP] Check Pods Manifest.lock` —que corren en **cada** compilación sólo para diffear dos archivos— y Flutter re-inyecta el `#include? "Pods/…"` en los xcconfig. Antes de la limpieza el único pod que quedaba era el stub `Flutter (1.0.0)`: puro peaje sin carga.
- **El centinela son los xcconfig.** `ios/Flutter/Debug.xcconfig` y `Release.xcconfig` deben tener **una sola línea**: `#include "Generated.xcconfig"`. Si reaparece el `#include?` de Pods, alguien dejó un `Podfile` **y** un `Podfile.lock` en `ios/`: con ambos presentes Flutter llama a `addPodsDependencyToFlutterXcconfig` y reescribe esa línea en el siguiente `pub get`. Borrar los dos, no uno.
- **Al agregar un plugin nuevo, verificar que traiga `ios/<nombre>/Package.swift`.** Si sólo trae `.podspec`, Flutter avisa `do not support Swift Package Manager` y regenera el Podfile para ese plugin — se vuelve al híbrido. Buscar alternativa con SPM o asumir el retorno de CocoaPods a conciencia, no por accidente.
- **`flutter clean` en iOS cuesta caro.** Los paquetes de Firebase no apuntan al pub cache sino a `build/ios/SourcePackages/`; borrar `build/` obliga a Xcode a re-resolver `firebase-ios-sdk` y ~19 paquetes remotos desde GitHub. Necesita red y el primer build siguiente se va largo. Es esperado, no es síntoma de que algo se rompió.
- **`Runner.xcworkspace` se conserva** aunque no haya pods: la plantilla oficial de Flutter lo incluye y `flutter build` lo usa si existe. Debe referenciar **sólo** `Runner.xcodeproj`.
- **macOS todavía usa CocoaPods**, aunque también tiene SPM activo y su `Podfile.lock` sólo trae `FlutterMacOS`. Se puede desintegrar igual el día que se retome esa plataforma.

### `file_picker` 12 y la cadena DKImagePickerController (ITMS-90683)

`file_picker` ≤11 arrastra por SPM la cadena `DKImagePickerController → DKCamera`, y `DKCameraLocationManager.swift` llama a `CLLocationManager.requestWhenInUseAuthorization()`. Como se linkea estático dentro de `Runner`, el analizador de Apple ve la API y devuelve **ITMS-90683: Missing purpose string** exigiendo `NSLocationWhenInUseUsageDescription` — aunque ese código nunca corra. Pasó con el build 11 de la 1.1.1.

- **Nunca se ejecutaba.** Los tres `_pickDocument()` usan `FileType.any` / `FileType.custom`, que en iOS abren `UIDocumentPickerViewController`. `DKImagePickerController` sólo entra con `FileType.media/image/video`, y las fotos las maneja `image_picker`. Eran 6 SDKs de terceros (DKImagePickerController, DKCamera, DKPhotoGallery, SDWebImage, SwiftyGif, TOCropViewController) linkeados sin dar servicio.
- **Se resolvió subiendo a `file_picker: ^12.0.0`**, que borró toda la cadena (`dependencies: []` en su `Package.swift`). **No agregar el purpose string** para callar la advertencia: declara un permiso de ubicación que la app no usa y deja los 6 SDKs dentro del binario.
- **Arrastra a `package_info_plus`, y no hay atajo.** `file_picker` 12 exige `win32 ^6.3.0`; `package_info_plus` 8 lo pinea `<6.0.0`. Por eso también subió a `^10`.
- **El changelog de `package_info_plus` 9 asusta de más.** Dice exigir AGP ≥8.12.1, Gradle ≥8.13 y Kotlin 2.2.0, pero eso es el `buildscript` de su propio módulo, no un requisito para la app que lo consume: el `assembleRelease` pasa tal cual con Gradle 8.12 / AGP 8.9.1 / Kotlin 2.1.0. Verificado el 19-ago-2026. (Flutter sí avisa por su cuenta que va a dejar de soportar esas versiones — es un aviso preexistente y ajeno a este cambio.)
- **No intentes cortar por lo sano con `dependency_overrides: win32: ^6.4.0`.** `flutter pub get` lo acepta y parece que funciona — pero `package_info_plus` 8 no compila contra win32 6.x (`GetFileVersionInfo` cambió de firma y devuelve `Win32Result<bool>`). Y aunque `file_version_info.dart` sea Windows-only en runtime, **`kernel_snapshot_program` type-checkea todo el grafo Dart sin importar la plataforma destino**, así que revienta también el build de iOS. Resolver dependencias no es compilar: verificar con un build real, no con `pub get`.
- **`PlatformFile` cambió de forma en 12:** ya no expone `bytes` ni `extension`, sólo `name`, `uri`, `path`, `length()`, `readAsBytes()` y `readAsByteStream()`. Y `pickFiles()` pasó a `allowMultiple: true` por default — para selección única va `FilePicker.pickFile()`, que devuelve `PlatformFile?` directo. Ojo también con `FilePicker.platform`: desapareció, los métodos ahora son estáticos.

---

## 🧪 Tipos del backend: tsx no los revisa

Del 27-abr al 01-dic-2026 el backend no tuvo chequeo de tipos. `tsx` (con lo que corren Railway y `npm test`) quita los tipos sin revisarlos, y el único chequeo era `npm run build` (`tsc`), que fallaba de entrada: se agregó `ignoreDeprecations: "6.0"` al tsconfig para callar a VS Code (trae TypeScript 6, que marca obsoleto `moduleResolution: "node"`), y el TypeScript del proyecto (5.9) rechaza ese valor. Un error de tipos llegaba a producción sin que nada lo frenara. No había ninguno: al arreglarlo, `tsc` dio 0 errores.

- **`npm run typecheck`** revisa `index.ts`, `src/` y `scripts/` sin generar nada (`noEmit`). **`npm test` lo corre primero**, y **el build de Docker también: un error de tipos frena el deploy** y Railway sigue sirviendo la versión anterior. No hay CI: ese paso es lo único que ve cada deploy.
- **Una opción obsoleta se cambia, nunca se calla con `ignoreDeprecations`.** TypeScript 7 (ya es `latest` en npm) borra `moduleResolution: "node"`, y ahí el silenciador ya no sirve. El tsconfig usa `module: "preserve"` + `moduleResolution: "bundler"`, que describe cómo resuelve tsx y vale en 5.9, 6 y 7.
- **Qué opciones del tsconfig cambian lo que corre en Railway:** tsx sólo le pasa a esbuild `target`, `strict`, `paths`, `jsx`, `verbatimModuleSyntax`, `experimentalDecorators`, `useDefineForClassFields` y parecidas. `module`, `moduleResolution`, `types` y las de emisión sólo las usa `tsc`. Al cambiar el tsconfig se verificó que esbuild da la misma salida, byte a byte, para todo `index.ts` + `src/`.
- **El TypeScript del proyecto es el mismo que trae VS Code** (6.0.3 al 01-dic-2026). Si el editor marca algo que `npm run typecheck` no, son versiones distintas: se sube la del proyecto, no se calla al editor. **Pasar a TS 7 es otro paso:** es un binario nativo por plataforma, y hay que probar que `npm ci` lo instale en la imagen Alpine de Railway con un lockfile generado en Mac.

---

## 🤖 Reglas de Oro para el Desarrollo
- **Objetivo real:** Optimiza para que el código sea *fácil de entender y mantener* por una persona nueva en el proyecto. Menos líneas y menos dependencias son medios para eso, no el objetivo: si una abstracción, estructura o cache hace el proyecto más entendible o más rápido donde importa, la inversión es válida aunque agregue código.
- **Desafío técnico (con umbral):** Si mi propuesta tiene una alternativa significativamente más simple, robusta o rápida, dímelo ANTES de codear ("Existe una forma más sencilla...") y espera mi decisión. Si la diferencia es menor (estilo, micro-detalles, ±pocas líneas), decide tú por la opción simple y menciónalo brevemente al final — no me interrumpas por eso.
- **Dependencias:** Prefiere lo que ya trae Flutter/Dart o lo que ya está en pubspec. Un paquete nuevo se justifica solo si resuelve un problema no-central que sería costoso mantener a mano (no para ahorrar unas líneas).
- **Empates:** Cuando simplicidad y rendimiento compitan, gana el rendimiento en flujos de usuarios registrados (prioridad del producto) y la simplicidad en todo lo demás.
- **Seguridad:** Los datos de la sesión (`auth_info`) nunca se suben al repo; se gestionan vía Volúmenes o Variables de Entorno.

---

## 🛠️ Stack Tecnológico
- **Frontend:** Flutter (Web/Mobile).
- **Backend:** Node.js + Express + Socket.io + Baileys 7.0.
- **Infraestructura:** Railway (Docker + Volumes) & Firebase (Auth + Firestore + Hosting).