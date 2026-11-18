import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'package:file_picker/file_picker.dart';
import 'package:image_picker/image_picker.dart';
import 'package:http/http.dart' as http;
import 'package:crm_whatsapp/core.dart';
import 'package:crm_whatsapp/core/utils/media_mime.dart';
import 'package:crm_whatsapp/core/utils/phone_input.dart';
import 'package:crm_whatsapp/core/utils/quick_response_attachment.dart';
import 'package:crm_whatsapp/core/services/api_client.dart';
import 'package:crm_whatsapp/core/services/internal_messages_service.dart';
import 'package:crm_whatsapp/core/services/pending_messages_service.dart';
import 'package:crm_whatsapp/core/services/presence_reporter.dart';
import 'package:crm_whatsapp/core/services/quick_responses_catalog.dart';
import 'package:crm_whatsapp/core/services/socket_service.dart';
import 'package:crm_whatsapp/core/services/team_presence_service.dart';
import 'package:crm_whatsapp/features/settings.dart';
import 'package:crm_whatsapp/features/followups/followup_api.dart';
import 'package:crm_whatsapp/features/followups/followup_models.dart';
import 'package:crm_whatsapp/features/followups/followup_message.dart';
import 'internal_timeline.dart';
import 'jump_to_message.dart';
import 'number_change_divider.dart';
import 'quick_response_picker.dart';
import 'reply_collision.dart';
import 'sticky_day_header.dart';
import 'widgets/cloud_api_template_sheet.dart';
import 'widgets/internal_message_card.dart';
import 'widgets/message_bubble.dart';
import 'widgets/team_presence_banner.dart';

// Draft de "responder a este mensaje". Vive en MessagesView mientras el
// usuario está componiendo la respuesta — al enviar (o cancelar) se limpia.
// El bubble dispara su set vía callback; el composer renderiza la franja
// de preview y manda los campos al backend al enviar.
class ReplyDraft {
  final String messageId;
  final String text;
  final bool fromMe;
  const ReplyDraft({required this.messageId, required this.text, required this.fromMe});
}

class MessagesView extends StatefulWidget {
  final String phoneNumber;
  final String sessionId;
  final String? sessionKey;
  final String accountId;
  // Respuestas rápidas de la sesión, ya en memoria y en vivo. Las mantiene
  // ChatsScreen: esta vista se recrea por chat y perdería el catálogo.
  final QuickResponsesCatalog quickResponses;
  // Master switch del auto-responder a nivel sesión (`ai_enabled` en Firestore).
  // Distinto de `sessionAiHasCredentials`: el asistente puede estar configurado
  // (con API key válida) pero apagado a propósito para no responder solo.
  final bool sessionAiEnabled;
  // Hay API key cargada para el provider activo. Habilita el "modo copiloto":
  // el operador puede Sugerir respuesta con IAs manuales aunque el auto-responder
  // esté apagado. Si es false, el botón queda en estado "sin config" y guía
  // al usuario a SessionSettingsPanel.
  final bool sessionAiHasCredentials;
  // Sesión conectada mediante Meta WhatsApp Cloud API (habilita plantillas
  // oficiales de Meta y el indicador de ventana de atención de 24h).
  final bool isCloudApi;

  // Salto a un mensaje concreto (deep-link desde el buscador). Con el timestamp
  // se calcula cuánto historial cargar para incluirlo; null = abrir normal.
  final String? jumpToMessageId;
  final DateTime? jumpToTimestamp;
  // Aviso al padre de que el salto ya se resolvió (encontrado o no) para que
  // limpie su estado y un re-toque del mismo resultado vuelva a disparar.
  final VoidCallback? onJumpConsumed;

  // Número que hoy usa la sesión y sus cambios de número (`number_history`).
  // Con ellos se dibuja la línea "Cambio de número" y se sabe qué mensajes son
  // del número anterior (ver number_change_divider.dart).
  final String? sessionPhone;
  final List<NumberChange> numberHistory;

  const MessagesView({
    required this.phoneNumber,
    required this.sessionId,
    this.sessionKey,
    required this.accountId,
    required this.quickResponses,
    required this.sessionAiEnabled,
    required this.sessionAiHasCredentials,
    this.isCloudApi = false,
    this.jumpToMessageId,
    this.jumpToTimestamp,
    this.onJumpConsumed,
    this.sessionPhone,
    this.numberHistory = const [],
    super.key,
  });

  @override
  State<MessagesView> createState() => _MessagesViewState();
}

class _MessagesViewState extends State<MessagesView> {
  final TextEditingController _messageController = TextEditingController();
  final ScrollController _scrollController = ScrollController();
  // En sesiones Cloud API, indica si el cliente escribió en las últimas 24 horas
  // (ventana de servicio al cliente de Meta abierta para texto libre).
  final ValueNotifier<bool> _hasRecentCustomerMessage = ValueNotifier<bool>(false);
  
  // 📌 Paginación / Infinite Scroll
  int _messageLimit = 30;
  bool _isLoadingMore = false;
  bool _hasMore = true;
  // Flecha flotante para volver al mensaje más reciente; visible solo cuando el
  // usuario se aleja del fondo revisando el historial.
  bool _showScrollToBottom = false;

  // 🎯 Ir a un mensaje: una cita tocada o un resultado del buscador. Todo
  // entra por _goToMessage (ver "Ir al mensaje citado" en CLAUDE.md).
  // _jumpSeq: cada salto lo incrementa y lo async de un salto que ya no es el
  //   vigente se descarta. Antes un "no encontrado" del salto anterior
  //   cancelaba el nuevo.
  // _pendingJumpId: objetivo que todavía no está en la lista cargada.
  // _jumpTargetId: objetivo ya cargado; lleva el ancla (_jumpKey) mientras
  //   revealListItem lo alcanza.
  // _highlightId: burbuja resaltándose; empieza cuando ya está en pantalla.
  // _jumpPreparing: el count() del salto vigente sigue en vuelo; mientras
  //   tanto _resolveJump no pagina por su cuenta.
  int _jumpSeq = 0;
  String? _pendingJumpId;
  String? _jumpTargetId;
  String? _highlightId;
  final GlobalKey _jumpKey = GlobalKey();
  final BuiltIndexTracker _builtItems = BuiltIndexTracker();
  // Qué día pasa debajo de la fecha flotante (ver sticky_day_header.dart).
  final StickyDayTracker _dayItems = StickyDayTracker();
  bool _jumpPreparing = false;
  // Salto cuyo recorrido está en curso. Mientras tanto _scrollListener no
  // pagina: el recorrido pasa cerca del tope y lo confundiría con "el usuario
  // llegó arriba".
  int? _revealingSeq;
  bool get _jumpScrolling => _revealingSeq != null;
  Timer? _highlightTimer;
  // Desde qué mensaje se tocó cada cita: la flecha de bajar regresa ahí paso a
  // paso antes de ir al fondo, como WhatsApp.
  final List<String> _returnStack = [];
  // Lo pintado en el último build. De ahí sale la posición de un mensaje
  // para el atajo sin lecturas y para el recorrido.
  List<Object> _timeline = const [];
  int _pendingCount = 0;

  bool _isSending = false;
  bool _isGenerating = false;

  // 📋 Selector de respuestas rápidas ("/filtro" en el composer).
  // El panel es inline (se apila arriba del input, dentro del mismo Column) en
  // vez de flotar en un Overlay: así queda anclado al composer aunque crezca.
  // Con el cintillo de "respondiendo a…" o 6 líneas escritas, un panel con
  // offset fijo terminaba tapando el propio input.
  static const double _qrRowHeight = 44;
  static const double _qrMaxHeight = _qrRowHeight * 4;

  String _quickResponseFilter = '';
  // El catálogo completo es `widget.quickResponses` (en memoria y en vivo,
  // ver QuickResponsesCatalog): cada tecla sólo filtra, sin lecturas ni
  // esperas de red.
  // Lo que se ve ahora y cuál fila está resaltada (navegable con ↑/↓).
  List<Map<String, dynamic>> _qrFiltered = [];
  int _qrIndex = 0;
  // Esc cierra el panel sin borrar el "/filtro" ya escrito; sin esta bandera
  // la siguiente tecla lo reabriría y el Esc no serviría de nada.
  bool _qrDismissed = false;
  final ScrollController _qrScroll = ScrollController();
  // Rango del token "/filtro" activo en el composer (para reemplazarlo en su
  // sitio al insertar, sin pisar el resto del texto). Se guarda al escribir
  // porque al tocar el panel el TextField puede perder el foco/selección.
  TextRange? _activeTokenRange;

  // Panel abierto ⇢ el teclado le pertenece (flechas, Enter, Tab, Esc).
  bool get _qrOpen => _qrFiltered.isNotEmpty;

  // Seguimiento de ventas: si este chat fue encolado por el agente, al abrirlo
  // pre-llenamos el composer con el borrador y mostramos un cintillo. true
  // mientras el borrador sigue "vivo" (no enviado ni descartado). ValueNotifier
  // para rebuildar solo el cintillo, no todo el composer.
  final ValueNotifier<bool> _isFollowupChat = ValueNotifier(false);
  // La propuesta de este chat ya está aprobada y saldrá sola (goteo). El
  // composer no se precarga: mandarla a mano además la duplicaría.
  final ValueNotifier<bool> _followupScheduled = ValueNotifier(false);
  // Guard para pre-llenar el borrador una sola vez por apertura del chat.
  bool _followupChecked = false;

  // Draft de cita activo. null = no estamos respondiendo a nada → composer
  // normal. ValueNotifier (en lugar de setState) para que solo se rebuilden
  // las partes que escuchan: la franja del composer y el TextField.
  final ValueNotifier<ReplyDraft?> _replyDraft = ValueNotifier(null);
  // ¿Hay texto en el composer? Al escribir ocultamos el botón de adjuntar para
  // devolverle ancho al TextField; al vaciarse reaparece. ValueNotifier para
  // rebuildar solo ese botón, no todo el composer. El listener del controlador
  // también capta rellenados programáticos (IA, respuestas rápidas, drafts).
  final ValueNotifier<bool> _hasText = ValueNotifier(false);
  // FocusNode del input → al activar un draft hacemos focus para que el
  // teclado salte automáticamente, sin requerir tap extra.
  final FocusNode _inputFocusNode = FocusNode();

  // 👥 Guarda de choque: alguien (compañero, IA o WhatsApp) le respondió a
  // este cliente mientras el composer tenía texto. Ver reply_collision.dart.
  final ReplyCollisionDetector _collisionDetector = ReplyCollisionDetector();
  final ValueNotifier<ReplyCollision?> _collision = ValueNotifier(null);
  // "Revisar" en el diálogo = ya lo viste: el siguiente envío no vuelve a
  // preguntar. Se rearma con cada choque nuevo.
  bool _collisionAcked = false;
  final String? _myUid = FirebaseAuth.instance.currentUser?.uid;

  // 🔒 Mensajes internos (el cliente no los ve). El modo es pegajoso a
  // propósito: tras enviar uno NO se vuelve solo a "responder al cliente".
  // Volver solo es la falla cara: el siguiente mensaje para el compañero
  // ("dile que no, es muy insistente") le llegaría al cliente. Quedarse es la
  // barata: lo que era para el cliente sale violeta, a la vista, y no le
  // llega a nadie de afuera.
  bool _internalMode = false;
  // Vacío = estoy solo en la cuenta (o no se pudo leer el equipo): el candado
  // ni aparece.
  List<Teammate> _teammates = const [];
  Set<String> _internalRecipients = {};
  // Una sola suscripción por chat: creada en build se recrearía con cada
  // setState.
  late final Stream<QuerySnapshot> _internalStream = FirebaseFirestore.instance
      .collection(accountsCollection)
      .doc(widget.accountId)
      .collection('whatsapp_sessions')
      .doc(widget.sessionId)
      .collection('internal_messages')
      .where('chatId', isEqualTo: widget.phoneNumber)
      .orderBy('timestamp', descending: true)
      .limit(200)
      .snapshots();

  // Lo que más se piden los compañeros, a un toque. Sólo con el composer
  // vacío: se insertan para editarlas, no se envían solas.
  static const _internalQuickPhrases = [
    '¿Me ayudas con este chat?',
    '¿Puedes contestarle tú?',
    'Yo lo atiendo',
  ];

  void _setReplyDraft(ReplyDraft draft) {
    // Citar es responderle al cliente. No cambiamos de modo por nuestra
    // cuenta: con texto interno en el composer, eso se lo mandaría al cliente.
    if (_internalMode) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
        content: Text('Para citar un mensaje, vuelve a responder al cliente'),
        duration: Duration(seconds: 2),
      ));
      return;
    }
    _replyDraft.value = draft;
    _inputFocusNode.requestFocus();
  }

  void _clearReplyDraft() {
    _replyDraft.value = null;
  }

  bool _isSameDay(DateTime a, DateTime b) {
    return a.year == b.year && a.month == b.month && a.day == b.day;
  }

  // Texto de preview del mensaje cuando lo citamos en el composer. Si el
  // mensaje tiene texto, ese; si es media sin caption, usamos el mismo prefijo
  // con icono que el backend usa en lastMessage / quotedText (para que el
  // operador vea el mismo formato que verá luego en el bubble).
  String _previewForDraft(String text, String? mediaType) {
    if (text.isNotEmpty && mediaType == null) return text;
    String? icon;
    String? label;
    switch (mediaType) {
      case 'image':
        icon = '📷';
        label = 'Imagen';
        break;
      case 'video':
        icon = '🎥';
        label = 'Video';
        break;
      case 'audio':
        icon = '🎤';
        label = 'Audio';
        break;
      case 'sticker':
        icon = '🏷️';
        label = 'Sticker';
        break;
      case 'document':
        icon = '📄';
        label = 'Documento';
        break;
    }
    if (icon == null) return text;
    return text.isEmpty ? '$icon $label' : '$icon $text';
  }

  void _updateHasText() {
    final hasText = _messageController.text.isNotEmpty;
    if (hasText != _hasText.value) _hasText.value = hasText;

    // Presencia: texto en el composer = "estoy respondiendo". Cambia unas dos
    // veces por mensaje, no por tecla. En móvil el teclado en pantalla no
    // genera eventos de tecla, así que escribir también cuenta como actividad.
    // Un mensaje interno no le responde al cliente: si contara, el compañero
    // vería "respondiendo…" y se quedaría esperando, y la IA se pausaría.
    final composing =
        !_internalMode && _messageController.text.trim().isNotEmpty;
    PresenceReporter.instance
        .setComposing(widget.sessionId, widget.phoneNumber, composing);
    PresenceReporter.instance.noteActivity();

    // Composer vacío (enviaste o borraste): el choque ya no aplica.
    if (!composing && _collision.value != null) {
      _collision.value = null;
      _collisionAcked = false;
    }
  }

  @override
  void initState() {
    super.initState();
    // Escuchar el scroll para cargar más mensajes
    _scrollController.addListener(_scrollListener);
    // Rastrea si hay texto para ocultar/mostrar el botón de adjuntar.
    _messageController.addListener(_updateHasText);
    // Si entramos directo a un mensaje (deep-link del buscador), preparamos el
    // salto: cargar suficiente historial para incluirlo.
    if (widget.jumpToMessageId != null) {
      _startJump(widget.jumpToMessageId!, ts: widget.jumpToTimestamp);
    }
    // Si el agente de seguimiento dejó un borrador para este chat, lo cargamos.
    _loadFollowupDraft();
    // Con el equipo ya en cache el candado sale en el primer frame, sin
    // aparecer después y empujar el texto.
    _teammates = InternalMessagesService()
            .cachedTeammates(widget.accountId, widget.sessionId) ??
        const [];
    _loadTeammates();
    widget.quickResponses.addListener(_onQuickResponsesChanged);
  }

  @override
  void didUpdateWidget(MessagesView old) {
    super.didUpdateWidget(old);
    if (widget.quickResponses != old.quickResponses) {
      old.quickResponses.removeListener(_onQuickResponsesChanged);
      widget.quickResponses.addListener(_onQuickResponsesChanged);
    }
    // Nuevo objetivo de salto mientras el chat ya está abierto (p. ej. tocar
    // otro resultado del buscador en el mismo contacto).
    if (widget.jumpToMessageId != null &&
        widget.jumpToMessageId != old.jumpToMessageId) {
      _startJump(widget.jumpToMessageId!, ts: widget.jumpToTimestamp);
    }
  }

  @override
  void dispose() {
    _scrollController.removeListener(_scrollListener);
    _highlightTimer?.cancel();
    _messageController.removeListener(_updateHasText);
    _messageController.dispose();
    _hasText.dispose();
    // El borrador muere con el chat: ya no estoy respondiendo aquí.
    PresenceReporter.instance
        .setComposing(widget.sessionId, widget.phoneNumber, false);
    _collision.dispose();
    _scrollController.dispose();
    widget.quickResponses.removeListener(_onQuickResponsesChanged);
    _qrScroll.dispose();
    _replyDraft.dispose();
    _isFollowupChat.dispose();
    _followupScheduled.dispose();
    _hasRecentCustomerMessage.dispose();
    _inputFocusNode.dispose();
    super.dispose();
  }

  // Punto único de entrada para ir a un mensaje (cita, buscador, volver a la
  // respuesta). Desde initState y didUpdateWidget se llama a _startJump
  // directo: ahí el build viene igual.
  //   returnTo: mensaje desde el que se tocó la cita; la flecha de bajar
  //             regresa ahí.
  //   fromQuote: cambia el aviso de "no encontrado".
  void _goToMessage(String id,
      {DateTime? ts, String? returnTo, bool fromQuote = false}) {
    setState(() =>
        _startJump(id, ts: ts, returnTo: returnTo, fromQuote: fromQuote));
  }

  void _startJump(String id,
      {DateTime? ts, String? returnTo, bool fromQuote = false}) {
    final seq = ++_jumpSeq;
    _pendingJumpId = id;
    _jumpTargetId = null;
    _highlightId = null;
    _highlightTimer?.cancel();
    // Si había un count() en vuelo, era de otro salto.
    _jumpPreparing = false;
    if (returnTo != null) _returnStack.add(returnTo);
    // Ya está cargado (lo normal con una cita): ni .get() ni count(). Lo
    // resuelve _resolveJump con el build que sigue.
    if (_indexOfEntry(id) != null) return;
    _prepareJump(seq, id, ts,
        fromQuote: fromQuote, pushedReturn: returnTo != null);
  }

  // Posición en la lista (con las burbujas optimistas delante) del mensaje de
  // WhatsApp `id` según el último build, o null si no está cargado.
  int? _indexOfEntry(String id) {
    final i = _timeline
        .indexWhere((e) => e is QueryDocumentSnapshot && e.id == id);
    return i < 0 ? null : _pendingCount + i;
  }

  // Prepara el salto en dos pasos, ambos independientes del stream paginado
  // (que reentrega caché vieja al cambiar el límite y daría falsos negativos):
  //   1. `.get()` directo al doc → autoridad sobre si el mensaje existe. Si no,
  //      avisamos aquí y soltamos el salto (única fuente del "no encontrado").
  //   2. `count()` de cuántos mensajes hay MÁS NUEVOS que él → su posición desde
  //      arriba (orden desc); subimos el límite a ese número + buffer para que
  //      entre en la ventana cargada de una sola vez.
  // Una cita no trae la hora del original: sale del mismo doc del paso 1.
  Future<void> _prepareJump(int seq, String messageId, DateTime? ts,
      {required bool fromQuote, required bool pushedReturn}) async {
    _jumpPreparing = true;
    try {
      // 1. ¿Existe? (resuelve el "no encontrado" sin depender del stream).
      final doc = await _messagesRef.doc(messageId).get();
      if (!mounted || seq != _jumpSeq) return;
      if (!doc.exists) {
        // No hubo salto: no hay a dónde volver.
        if (pushedReturn && _returnStack.isNotEmpty) _returnStack.removeLast();
        setState(() => _pendingJumpId = null);
        widget.onJumpConsumed?.call();
        // Una cita apunta a algo que pudo llegar antes de vincular WhatHero o
        // haberse borrado del historial; el buscador, a un hit que ya no está.
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(fromQuote
              ? 'Ese mensaje no está en el historial de WhatHero'
              : 'No se encontró el mensaje en este chat'),
        ));
        return;
      }
      ts ??= (doc.data()?['timestamp'] as Timestamp?)?.toDate();
      // 2. ¿Cuánto historial cargar para incluirlo?
      if (ts != null) {
        final agg = await _messagesRef
            .where('timestamp', isGreaterThan: Timestamp.fromDate(ts))
            .count()
            .get();
        if (!mounted || seq != _jumpSeq) return;
        final needed = (agg.count ?? 0) + 5; // buffer por timestamps empatados
        if (needed > _messageLimit) {
          setState(() {
            _messageLimit = needed;
            _hasMore = true;
          });
        }
      }
    } catch (_) {
      // Si falla el count, no abortamos: _resolveJump aún puede localizar el
      // mensaje en lo cargado y, si falta, crecer por paginación.
    } finally {
      if (seq == _jumpSeq) _jumpPreparing = false;
    }
  }

  // Llamado tras cada snapshot mientras hay un salto pendiente. El mensaje YA se
  // confirmó existente (en _prepareJump o porque estaba cargado), así que aquí
  // solo: si está cargado → recorrido + resalte; si la página está llena
  // (falta cargarlo) → crece; si no, esperamos el siguiente snapshot. Nunca
  // declara "no encontrado" (eso lo resolvió el .get() directo, inmune a la
  // caché vieja del StreamBuilder). Si falta historial lo dice `messages`, que
  // es lo paginado; `timeline` es lo que se pinta (con los internos).
  void _resolveJump(
      List<QueryDocumentSnapshot> messages, List<Object> timeline) {
    final id = _pendingJumpId;
    if (id == null) return;
    final found =
        timeline.any((e) => e is QueryDocumentSnapshot && e.id == id);
    if (found) {
      setState(() {
        _pendingJumpId = null;
        _jumpTargetId = id;
      });
      widget.onJumpConsumed?.call();
      _revealTarget(_jumpSeq, id);
    } else if (messages.length >= _messageLimit && !_jumpPreparing) {
      // Página llena y el objetivo no está aún → hay más historial arriba:
      // crece y reintenta en el próximo snapshot. (Un snapshot viejo nunca está
      // "lleno" respecto al límite recién ampliado, así que no entra basura.)
      setState(() => _messageLimit += 60);
    }
    // else: página incompleta → es el snapshot viejo aún sin reflejar el límite
    // nuevo, o el fin del historial. En ambos casos esperamos: como el mensaje
    // existe, un snapshot mayor terminará por traerlo. No avisamos aquí para no
    // producir falsos "no encontrado".
  }

  // Lleva la lista hasta el destino (ya cargado) y lo resalta al llegar. El
  // cálculo de dónde está vive en jump_to_message.dart.
  Future<void> _revealTarget(int seq, String id) async {
    _revealingSeq = seq;
    try {
      // Un frame para que el ancla quede puesta en el ítem destino.
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted || seq != _jumpSeq) return;
      final arrived = await revealListItem(
        controller: _scrollController,
        anchor: _jumpKey,
        built: _builtItems,
        indexOf: () => _indexOfEntry(id),
        stillWanted: () => mounted && seq == _jumpSeq,
      );
      if (!mounted || seq != _jumpSeq) return;
      if (!arrived) debugPrint('[Salto] No se pudo llegar al mensaje $id');
      setState(() {
        _jumpTargetId = null;
        _highlightId = arrived ? id : null;
      });
      if (arrived) {
        _highlightTimer?.cancel();
        _highlightTimer = Timer(const Duration(milliseconds: 1600), () {
          if (mounted) setState(() => _highlightId = null);
        });
      }
    } finally {
      // Un salto más nuevo ya puso el suyo: no se lo quitamos.
      if (_revealingSeq == seq) _revealingSeq = null;
    }
  }

  void _scrollListener() {
    if (!_scrollController.hasClients) return;
    final pixels = _scrollController.position.pixels;

    // Flecha "bajar a lo más reciente": en reverse:true, el fondo (mensajes
    // nuevos) es pixels≈0; al alejarnos del fondo la mostramos.
    final shouldShow = pixels > 300;
    if (shouldShow != _showScrollToBottom) {
      setState(() => _showScrollToBottom = shouldShow);
    }
    // De vuelta abajo ya no hay respuesta a la que regresar. Durante un salto
    // no: el recorrido arranca justo desde aquí.
    if (!shouldShow && _pendingJumpId == null && !_jumpScrolling) {
      _returnStack.clear();
    }

    // Durante un salto programático no paginamos: el jumpTo puede aterrizar
    // cerca del tope y se confundiría con scroll manual del usuario.
    if (_jumpScrolling) return;
    // En una lista 'reverse: true', el final (maxScrollExtent) es la parte SUPERIOR (mensajes viejos)
    if (pixels >= _scrollController.position.maxScrollExtent - 200) {
      if (!_isLoadingMore && _hasMore) {
        _loadMoreMessages();
      }
    }
  }

  // Baja al mensaje más reciente (fondo de la lista reverse → offset 0).
  void _scrollToBottom() {
    if (!_scrollController.hasClients) return;
    _scrollController.animateTo(
      0,
      duration: const Duration(milliseconds: 300),
      curve: Curves.easeOut,
    );
  }

  // Flecha de bajar: si llegaste aquí tocando una cita, primero te regresa a
  // la respuesta (como WhatsApp); sin nada pendiente, al fondo.
  void _onScrollDownPressed() {
    while (_returnStack.isNotEmpty) {
      final back = _returnStack.removeLast();
      // Borrado mientras tanto: probamos el anterior.
      if (_indexOfEntry(back) != null) {
        _goToMessage(back);
        return;
      }
    }
    _scrollToBottom();
  }

  // Flecha flotante, sutil, abajo-derecha. Aparece/desaparece con un fade+scale
  // y queda inerte (IgnorePointer) cuando está oculta para no robar taps.
  Widget _scrollToBottomButton() {
    return IgnorePointer(
      ignoring: !_showScrollToBottom,
      child: AnimatedOpacity(
        opacity: _showScrollToBottom ? 1 : 0,
        duration: const Duration(milliseconds: 180),
        child: AnimatedScale(
          scale: _showScrollToBottom ? 1 : 0.8,
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOut,
          child: Material(
            color: surfaceDark.withValues(alpha: 0.95),
            elevation: 4,
            shape: CircleBorder(
              side: BorderSide(color: primaryAqua.withValues(alpha: 0.3)),
            ),
            child: Tooltip(
              message: _returnStack.isNotEmpty
                  ? 'Volver a la respuesta'
                  : 'Ir al último mensaje',
              child: InkWell(
                customBorder: const CircleBorder(),
                onTap: _onScrollDownPressed,
                child: const Padding(
                  padding: EdgeInsets.all(7),
                  child: Icon(Icons.keyboard_arrow_down,
                      color: primaryAqua, size: 24),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _loadMoreMessages() {
    print('[MessagesView] Cargando más mensajes... Límite actual: $_messageLimit');
    setState(() {
      _isLoadingMore = true;
      _messageLimit += 30;
    });
    
    // Pequeño delay artificial para UX y dar tiempo a Firestore
    Future.delayed(const Duration(milliseconds: 400), () {
      if (mounted) {
        setState(() {
          _isLoadingMore = false;
        });
      }
    });
  }

  // Referencia al doc del chat (donde viven los campos followup_*).
  DocumentReference<Map<String, dynamic>> get _chatDocRef =>
      FirebaseFirestore.instance
          .collection(accountsCollection)
          .doc(widget.accountId)
          .collection('whatsapp_sessions')
          .doc(widget.sessionId)
          .collection('chats')
          .doc(widget.phoneNumber);

  CollectionReference<Map<String, dynamic>> get _messagesRef =>
      _chatDocRef.collection('messages');

  // Doc de la cola de seguimiento de este chat (id = phoneNumber del contacto).
  DocumentReference<Map<String, dynamic>> get _followupQueueRef =>
      FirebaseFirestore.instance
          .collection(accountsCollection)
          .doc(widget.accountId)
          .collection('whatsapp_sessions')
          .doc(widget.sessionId)
          .collection('followup_queue')
          .doc(widget.phoneNumber);

  // Al abrir el chat: si el agente dejó un borrador encolado, lo pre-cargamos
  // en el composer (editable) y encendemos el cintillo. Una sola vez por
  // apertura. No pisa lo que el usuario ya haya escrito.
  //
  // La cola la escribe sólo el backend (firestore.rules). Mandar el borrador
  // desde aquí la cierra sola: el backend ve la respuesta del equipo y marca
  // la propuesta como atendida. Ver CLAUDE.md, "📣 Campañas de seguimiento".
  Future<void> _loadFollowupDraft() async {
    if (_followupChecked) return;
    _followupChecked = true;
    // Si entramos por un deep-link a un mensaje, no secuestramos el composer.
    if (widget.jumpToMessageId != null) return;
    try {
      final snap = await _followupQueueRef.get();
      if (!mounted || !snap.exists) return;
      final proposal = FollowupProposal.fromDoc(snap);
      final today = todayString();
      if (proposal.isExpired(today)) return;
      if (proposal.status == 'approved') {
        _followupScheduled.value = true;
        return;
      }
      if (proposal.status != 'pending') return;
      // Los días que faltan, contados hoy (el borrador guardado es del día
      // en que se analizó).
      final draft = proposal.previewFor(today)?.trim() ?? '';
      if (draft.isEmpty) return;
      if (_messageController.text.trim().isNotEmpty) return; // respeta lo ya escrito
      _messageController.text = draft;
      _isFollowupChat.value = true;
    } catch (e) {
      // Silencioso: el seguimiento es una ayuda, su fallo no debe romper el chat.
      debugPrint('[Followup] No se pudo cargar el borrador: $e');
    }
  }

  FollowupApi get _followupApi => FollowupApi(accountId: widget.accountId, sessionId: widget.sessionId);

  // El operador envió el seguimiento. No se escribe nada: el eco de su
  // mensaje le dice al backend que el chat ya se atendió.
  void _markFollowupSent() {
    _isFollowupChat.value = false;
  }

  // El operador descarta el borrador sin enviarlo: limpia el composer y saca
  // el chat del filtro (lo dejamos en paz, como un "no dar seguimiento" puntual).
  Future<void> _dismissFollowupDraft() async {
    _isFollowupChat.value = false;
    _messageController.clear();
    try {
      await _followupApi.decide(widget.phoneNumber, 'reject');
    } catch (e) {
      debugPrint('[Followup] No se pudo descartar: $e');
    }
  }

  // "No enviar" sobre una propuesta ya aprobada: vuelve a quedar por revisar.
  Future<void> _unscheduleFollowup() async {
    _followupScheduled.value = false;
    try {
      await _followupApi.decide(widget.phoneNumber, 'unapprove');
    } on FollowupApiException catch (e) {
      _followupScheduled.value = true;
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.message)));
    }
  }

  // Envío optimista (estilo WhatsApp): la burbuja aparece YA con relojito y
  // el composer se limpia YA. El texto nunca se pierde: si el backend falla
  // (o no responde en 25s), la burbuja pasa a "No se envió" con Reintentar /
  // Copiar / Eliminar.
  // Ciclo: 🕓 sending → ack ok → ✓ sent → llega el doc real por el stream →
  // la burbuja local se purga sola (misma posición, cero flicker). El eco trae
  // el tempId (`clientTempId`), así que también se purga si el ack se perdió.
  Future<void> _sendMessage() async {
    final text = _messageController.text.trim();
    if (text.isEmpty) return;
    // El diálogo es modal: el texto no puede cambiar mientras está abierto.
    if (!await _confirmIfCollision()) return;

    // Snapshot del draft al momento del envío. Si el usuario cancela durante
    // el vuelo, queremos enviar lo que estaba activo cuando tocó "enviar".
    final draft = _replyDraft.value;
    // ¿Este envío cierra un seguimiento del agente? Lo capturamos antes de
    // limpiar. Se marca optimista igual que la burbuja (un fallo se resuelve
    // con Reintentar, no revirtiendo el seguimiento).
    final wasFollowup = _isFollowupChat.value;

    final service = PendingMessagesService();
    final tempId = service.newTempId();
    final messageData = {
      'to': widget.phoneNumber,
      'text': text,
      'sessionKey': widget.sessionKey,
      'accountId': widget.accountId,
      'tempId': tempId,
      if (draft != null) ...{
        'quotedMessageId': draft.messageId,
        'quotedText': draft.text,
        'quotedFromMe': draft.fromMe,
      },
    };

    service.add(
      PendingMessagesService.chatKey(widget.sessionKey, widget.phoneNumber),
      PendingMessage(
        tempId: tempId,
        text: text,
        timestamp: DateTime.now(),
        payload: messageData,
      ),
    );
    _messageController.clear();
    // clear() no dispara onChanged, así que el selector no se entera solo.
    _activeTokenRange = null;
    _qrDismissed = false;
    _closeQuickResponses();
    _clearReplyDraft();
    if (wasFollowup) _markFollowupSent();
    _scrollToNewest();

    await _transmitPending(messageData);
  }

  // Transmite el payload de una burbuja optimista (envío inicial o reintento).
  // Socket conectado → emit y los acks message_sent_success/error resuelven
  // el estado (SocketService los enruta al PendingMessagesService). Sin
  // socket → HTTP, cuyo response ES el ack.
  Future<void> _transmitPending(Map<String, dynamic> messageData) async {
    final tempId = messageData['tempId'] as String;
    final service = PendingMessagesService();
    // Su eco trae MI senderUid: la guarda de choque no debe tomarlo por otro.
    _collisionDetector.noteLocalSend();

    if (SocketService().isConnected) {
      SocketService().sendMessage(messageData);
      return;
    }

    try {
      final response = await http.post(
        Uri.parse('$backendUrl/send-message'),
        headers: await authHeaders(),
        body: jsonEncode(messageData),
      ).timeout(const Duration(seconds: 10));

      if (response.statusCode == 200) {
        final body = jsonDecode(response.body) as Map<String, dynamic>;
        service.onSendSuccess(tempId, body['messageId'] as String?);
      } else {
        service.onSendError(tempId, 'HTTP ${response.statusCode}');
      }
    } catch (e) {
      service.onSendError(tempId, e.toString());
    }
  }

  // "Reintentar" de una burbuja que no salió: mismo tempId y payload, así que
  // vuelve al relojito en su lugar y el backend no la manda dos veces si la
  // primera sí había salido (ver backend/src/services/sendDedupe.ts). Es un
  // envío al cliente como cualquier otro: pasa por la guarda de choque.
  Future<void> _retryPending(PendingMessage p) async {
    if (!await _confirmIfCollision()) return;
    PendingMessagesService().markRetrying(p.tempId);
    await _transmitPending(p.payload);
  }

  // Con reverse:true el offset 0 es el fondo (mensaje más nuevo).
  void _scrollToNewest() {
    // Enviaste: la revisión del historial terminó.
    _returnStack.clear();
    if (!_scrollController.hasClients) return;
    _scrollController.animateTo(
      0,
      duration: const Duration(milliseconds: 250),
      curve: Curves.easeOut,
    );
  }

  // ─── Mensajes internos del equipo ──────────────────────────────────────

  Future<void> _loadTeammates() async {
    final team = await InternalMessagesService()
        .teammates(widget.accountId, widget.sessionId);
    if (mounted && team.isNotEmpty) setState(() => _teammates = team);
  }

  void _setInternalMode(bool on) {
    if (on == _internalMode) return;
    setState(() {
      _internalMode = on;
      if (on) _internalRecipients = _defaultRecipients();
    });
    if (on) {
      _clearReplyDraft(); // citar es hablarle al cliente
      _activeTokenRange = null;
      _closeQuickResponses();
    }
    // El mismo texto cambia de significado: en modo interno no le estás
    // respondiendo al cliente (la IA no te espera, el equipo no ve
    // "respondiendo…" y no hay choque que vigilar).
    _updateHasText();
    _inputFocusNode.requestFocus();
  }

  // Quien está en el chat es casi siempre a quien le hablas ("veo que Mayra
  // lo tiene abierto"). Si no hay nadie y el equipo es de dos, no hay duda.
  Set<String> _defaultRecipients() {
    final teamUids = {for (final t in _teammates) t.uid};
    final here = {
      for (final v in TeamPresenceService()
          .othersIn(widget.sessionId, widget.phoneNumber))
        if (teamUids.contains(v.uid)) v.uid,
    };
    if (here.isNotEmpty) return here;
    if (_teammates.length == 1) return {_teammates.first.uid};
    return {};
  }

  void _toggleRecipient(String uid) {
    setState(() {
      if (!_internalRecipients.remove(uid)) _internalRecipients.add(uid);
    });
  }

  void _insertInternalPhrase(String phrase) {
    _messageController.text = phrase;
    _messageController.selection =
        TextSelection.collapsed(offset: phrase.length);
    _inputFocusNode.requestFocus();
  }

  // Al equipo. Optimista igual que al cliente: la tarjeta aparece ya y un
  // fallo la deja roja con Reintentar. No pasa por la guarda de choque, no
  // cierra el seguimiento del agente ni toca los pendientes: el cliente no se
  // enteró de nada.
  void _sendInternal() {
    final text = _messageController.text.trim();
    if (text.isEmpty) return;
    if (text.length > InternalMessagesService.textMax) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(
            'Máximo ${InternalMessagesService.textMax} caracteres en un mensaje interno'),
      ));
      return;
    }
    _messageController.clear();
    _scrollToNewest();
    InternalMessagesService().send(
      accountId: widget.accountId,
      sessionId: widget.sessionId,
      chatId: widget.phoneNumber,
      text: text,
      recipients: [
        for (final t in _teammates)
          if (_internalRecipients.contains(t.uid)) t,
      ],
    );
  }

  // Acciones de una tarjeta interna. Si no salió: reintentar o descartar. Si
  // ya está: copiar, y eliminar sólo si la escribí yo (por ahora ni el
  // destinatario ni el owner pueden borrar lo de otro).
  void _showInternalActions(InternalMessage m) {
    if (m.status == InternalSendStatus.failed) {
      _showFailedSendSheet(
        error: m.error,
        text: m.text,
        onRetry: () => InternalMessagesService().retry(m.id),
        onDiscard: () => InternalMessagesService().discard(m.id),
      );
      return;
    }
    // Mientras se envía no se puede borrar: el backend todavía podría crearlo
    // después del borrado y reaparecería.
    final canDelete =
        m.authorUid == _myUid && m.status != InternalSendStatus.sending;
    // Capturado antes: los toasts llegan con la hoja ya cerrada.
    final messenger = ScaffoldMessenger.of(context);

    showModalBottomSheet(
      context: context,
      backgroundColor: surfaceDark,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (sheetContext) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 40,
                height: 4,
                margin: const EdgeInsets.only(bottom: 12),
                decoration: BoxDecoration(
                  color: teamViolet.withValues(alpha: 0.3),
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              ListTile(
                leading: const Icon(Icons.copy, size: 20, color: teamViolet),
                title: const Text('Copiar', style: TextStyle(color: white)),
                onTap: () {
                  Navigator.pop(sheetContext);
                  Clipboard.setData(ClipboardData(text: m.text));
                  messenger.showSnackBar(const SnackBar(
                    content: Text('Copiado'),
                    duration: Duration(seconds: 1),
                  ));
                },
              ),
              if (canDelete)
                ListTile(
                  leading: const Icon(Icons.delete, size: 20, color: Color(0xFFF87171)),
                  title: const Text('Eliminar', style: TextStyle(color: white)),
                  subtitle: Text(
                    'Se borra para todo el equipo',
                    style: TextStyle(color: lightText.withValues(alpha: 0.7), fontSize: 11),
                  ),
                  onTap: () {
                    Navigator.pop(sheetContext);
                    _confirmDeleteInternal(m, messenger);
                  },
                ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _confirmDeleteInternal(
      InternalMessage m, ScaffoldMessengerState messenger) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: surfaceDark,
        title: const Text('Eliminar mensaje interno', style: TextStyle(color: white)),
        content: const Text(
          'Se borra para todo el equipo. Si ya le llegó la notificación a alguien, '
          'esa no se puede retirar.',
          style: TextStyle(color: lightText),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text('Cancelar', style: TextStyle(color: lightText.withValues(alpha: 0.6))),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFFF87171)),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Eliminar', style: TextStyle(color: white)),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    final error = await InternalMessagesService().delete(
      accountId: widget.accountId,
      sessionId: widget.sessionId,
      id: m.id,
    );
    if (error != null) {
      messenger.showSnackBar(SnackBar(
        content: Text('No se pudo eliminar: $error'),
        backgroundColor: Colors.red.shade600,
      ));
    }
  }

  // Franja del modo interno, sobre el composer: qué estás haciendo (el
  // cliente no lo ve), a quién le llega el aviso y, con el composer vacío,
  // los atajos de frase.
  Widget _internalStrip() {
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.fromLTRB(10, 2, 4, 8),
      decoration: BoxDecoration(
        color: teamViolet.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(8),
        border: const Border(left: BorderSide(color: teamViolet, width: 3)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              const Icon(Icons.lock, size: 14, color: teamViolet),
              const SizedBox(width: 6),
              const Expanded(
                child: Text(
                  'Mensaje interno · el cliente no lo verá',
                  style: TextStyle(
                    color: teamViolet,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              IconButton(
                icon: const Icon(Icons.close, size: 18),
                color: lightText,
                tooltip: 'Volver a responder al cliente',
                onPressed: () => _setInternalMode(false),
                splashRadius: 18,
                padding: EdgeInsets.zero,
                constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
              ),
            ],
          ),
          ListenableBuilder(
            listenable: TeamPresenceService(),
            builder: (context, _) {
              final here = {
                for (final v in TeamPresenceService()
                    .othersIn(widget.sessionId, widget.phoneNumber))
                  v.uid,
              };
              return SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    Text(
                      'Avisar a',
                      style: TextStyle(
                        color: lightText.withValues(alpha: 0.8),
                        fontSize: 11.5,
                      ),
                    ),
                    for (final t in _teammates)
                      Padding(
                        padding: const EdgeInsets.only(left: 6),
                        child: _InternalChip(
                          label: t.name,
                          selected: _internalRecipients.contains(t.uid),
                          inChat: here.contains(t.uid),
                          onTap: () => _toggleRecipient(t.uid),
                        ),
                      ),
                  ],
                ),
              );
            },
          ),
          if (_internalRecipients.isEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                'Nadie recibe aviso · queda escrito en el chat',
                style: TextStyle(
                  color: lightText.withValues(alpha: 0.7),
                  fontSize: 11,
                ),
              ),
            ),
          ValueListenableBuilder<bool>(
            valueListenable: _hasText,
            builder: (context, hasText, _) {
              if (hasText) return const SizedBox.shrink();
              return Padding(
                padding: const EdgeInsets.only(top: 8),
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      for (final phrase in _internalQuickPhrases)
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: _InternalChip(
                            label: phrase,
                            selected: false,
                            subtle: true,
                            onTap: () => _insertInternalPhrase(phrase),
                          ),
                        ),
                    ],
                  ),
                ),
              );
            },
          ),
        ],
      ),
    );
  }

  // El candado del composer: alterna entre responder al cliente y hablarle al
  // equipo. Va dentro del campo para que no desaparezca al escribir (el clip
  // de adjuntar sí se esconde) y para no robarle ancho al teléfono.
  Widget _internalToggle() {
    return IconButton(
      icon: Icon(_internalMode ? Icons.lock : Icons.lock_outline, size: 18),
      color: _internalMode ? teamViolet : lightText.withValues(alpha: 0.6),
      tooltip: _internalMode
          ? 'Volver a responder al cliente'
          : 'Mensaje interno al equipo · el cliente no lo ve',
      onPressed: () => _setInternalMode(!_internalMode),
    );
  }

  OutlineInputBorder _composerBorder({double width = 1}) => OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: _internalMode
            ? BorderSide(color: teamViolet, width: width)
            : BorderSide.none,
      );

  // Una burbuja que no salió (tap o long-press) → Reintentar / Copiar /
  // Eliminar. La comparten los mensajes al cliente (mismo tempId y payload: la
  // burbuja vuelve al relojito en su lugar) y los internos (mismo id: el
  // backend no los duplica). Copiar existe porque a veces conviene mandarlo
  // por otro lado, o retocarlo antes de reenviarlo.
  void _showFailedSendSheet({
    String? error,
    required String text,
    required VoidCallback onRetry,
    required VoidCallback onDiscard,
  }) {
    // Capturado antes: el toast llega con la hoja ya cerrada.
    final messenger = ScaffoldMessenger.of(context);
    showModalBottomSheet(
      context: context,
      backgroundColor: surfaceDark,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 16, 24, 4),
              child: Text(
                'No se pudo enviar · ${describeSendError(error)}',
                style: TextStyle(color: lightText.withValues(alpha: 0.8), fontSize: 13),
              ),
            ),
            ListTile(
              leading: const Icon(Icons.refresh, color: primaryAqua),
              title: const Text('Reintentar', style: TextStyle(color: white)),
              onTap: () {
                Navigator.pop(sheetContext);
                onRetry();
              },
            ),
            if (text.isNotEmpty)
              ListTile(
                leading: const Icon(Icons.copy, color: primaryAqua),
                title: const Text('Copiar texto', style: TextStyle(color: white)),
                onTap: () {
                  Navigator.pop(sheetContext);
                  Clipboard.setData(ClipboardData(text: text));
                  messenger.showSnackBar(const SnackBar(
                    content: Text('Copiado'),
                    duration: Duration(seconds: 1),
                  ));
                },
              ),
            ListTile(
              leading: Icon(Icons.delete_outline, color: Colors.red.shade400),
              title: Text('Eliminar', style: TextStyle(color: Colors.red.shade400)),
              subtitle: Text(
                'No se envió: sólo se borra de aquí',
                style: TextStyle(color: lightText.withValues(alpha: 0.7), fontSize: 11),
              ),
              onTap: () {
                Navigator.pop(sheetContext);
                onDiscard();
              },
            ),
          ],
        ),
      ),
    );
  }

  // ─── Adjuntos: imagen / video / documento ──────────────────────────────
  // Flujo: elegir archivo (local, instantáneo) → preview + caption opcional →
  // subir a Storage en la carpeta temporal `outgoing/` → mandar la URL al
  // backend, que la descarga, la reenvía por WhatsApp y borra el temporal.
  // La burbuja final la pinta el eco de `messages.upsert` por el mismo
  // pipeline que los mensajes entrantes — no construimos render local.

  void _showAttachmentMenu() {
    showModalBottomSheet(
      context: context,
      backgroundColor: surfaceDark,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (sheetCtx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 8),
            if (widget.isCloudApi)
              ListTile(
                leading: const Icon(Icons.article_outlined, color: primaryAqua),
                title: const Text(
                  'Plantilla oficial de WhatsApp (Meta)',
                  style: TextStyle(color: white, fontWeight: FontWeight.w600),
                ),
                subtitle: Text(
                  'Inicia conversación o envía fuera de la ventana de 24h',
                  style: TextStyle(color: lightText.withValues(alpha: 0.75), fontSize: 12),
                ),
                onTap: () {
                  Navigator.pop(sheetCtx);
                  _openTemplateSheet();
                },
              ),
            ListTile(
              leading: const Icon(Icons.photo_library_outlined, color: primaryAqua),
              title: const Text('Galería (foto o video)', style: TextStyle(color: white)),
              onTap: () {
                Navigator.pop(sheetCtx);
                _pickFromGallery();
              },
            ),
            ListTile(
              leading: const Icon(Icons.insert_drive_file_outlined, color: primaryAqua),
              title: const Text('Documento', style: TextStyle(color: white)),
              onTap: () {
                Navigator.pop(sheetCtx);
                _pickDocument();
              },
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  Future<void> _openTemplateSheet() async {
    final sKey = widget.sessionKey;
    if (sKey == null || sKey == 'disconnected') return;
    await showCloudApiTemplateSheet(
      context,
      accountId: widget.accountId,
      sessionId: widget.sessionId,
      chatPhone: widget.phoneNumber,
    );
  }

  // Mismo límite para el peso informado por el selector y los bytes leídos.
  bool _fitsAttachment(int size) {
    if (size <= maxAttachmentBytes) return true;
    _showAttachmentError(
      'El archivo supera el límite de $maxAttachmentMegabytes MB',
    );
    return false;
  }

  Future<void> _pickFromGallery() async {
    try {
      final XFile? file = await ImagePicker().pickMedia();
      if (file == null) return;
      if (!_fitsAttachment(await file.length())) return;
      final bytes = await file.readAsBytes();
      final ext = fileExtension(file.name);
      // pickMedia sólo devuelve imagen o video; si no lo reconocemos por
      // extensión, lo enviamos como documento para no fallar.
      await _confirmAndSendAttachment(
        bytes: bytes,
        fileName: file.name,
        ext: ext,
        kind: _kindForExt(ext),
      );
    } catch (e) {
      _showAttachmentError(e);
    }
  }

  Future<void> _pickDocument() async {
    try {
      final f = await FilePicker.pickFile();
      if (f == null) return;
      if (!_fitsAttachment(await f.length())) return;
      // readAsBytes: necesitamos los bytes en memoria (también en Web, donde no
      // hay path de filesystem accesible). _confirmAndSendAttachment vuelve a
      // comprobar el peso real de los bytes antes de mostrar el preview.
      final bytes = await f.readAsBytes();
      // Desde "Documento" siempre enviamos como archivo descargable, aunque
      // sea una imagen: el usuario quiere el original sin recomprimir.
      await _confirmAndSendAttachment(
        bytes: bytes,
        fileName: f.name,
        ext: fileExtension(f.name),
        kind: 'document',
      );
    } catch (e) {
      _showAttachmentError(e);
    }
  }

  // Valida tamaño, muestra preview + caption y, si el usuario confirma, sube
  // y envía. El diálogo devuelve null al cancelar, o el caption (posiblemente
  // vacío) al enviar.
  Future<void> _confirmAndSendAttachment({
    required Uint8List bytes,
    required String fileName,
    required String ext,
    required String kind,
  }) async {
    if (!_fitsAttachment(bytes.length)) return;

    // Mientras escribe el caption y sube el archivo (5-30 s) el composer está
    // vacío, pero el operador SÍ está respondiendo: lo anunciamos, y la IA en
    // "esperando…" le cede el turno en vez de disparar a mitad del envío.
    PresenceReporter.instance
        .setComposing(widget.sessionId, widget.phoneNumber, true);
    try {
      final caption = await showDialog<String>(
        context: context,
        builder: (_) => _AttachmentPreviewDialog(bytes: bytes, fileName: fileName, kind: kind),
      );
      if (caption == null) return; // cancelado

      await _uploadAndSendAttachment(
        bytes: bytes,
        fileName: fileName,
        ext: ext,
        kind: kind,
        caption: caption,
      );
    } finally {
      // Si salió del chat durante la subida, su composer ya no existe.
      PresenceReporter.instance.setComposing(
        widget.sessionId,
        widget.phoneNumber,
        mounted && _messageController.text.trim().isNotEmpty,
      );
    }
  }

  Future<void> _uploadAndSendAttachment({
    required Uint8List bytes,
    required String fileName,
    required String ext,
    required String kind,
    required String caption,
  }) async {
    if (!await _confirmIfCollision()) return;
    setState(() => _isSending = true);
    try {
      final mime = _mimeFor(ext, kind);
      // Path temporal único en `outgoing/`. El backend lo borra tras enviar
      // (cleanupAfterSend); la copia canónica la re-guarda el eco en `media/`.
      final unique = '${DateTime.now().millisecondsSinceEpoch}_${bytes.length}';
      final path =
          '$accountsCollection/${widget.accountId}/whatsapp_sessions/${widget.sessionId}/outgoing/$unique${ext.isNotEmpty ? '.$ext' : ''}';
      final ref = FirebaseStorage.instance.ref(path);
      await ref.putData(bytes, SettableMetadata(contentType: mime));
      final url = await ref.getDownloadURL();

      final messageData = <String, dynamic>{
        'to': widget.phoneNumber,
        'text': caption,
        'sessionKey': widget.sessionKey,
        'accountId': widget.accountId,
        'mimetype': mime,
        'cleanupAfterSend': true,
      };
      if (kind == 'image') {
        messageData['imageUrl'] = url;
      } else if (kind == 'video') {
        messageData['videoUrl'] = url;
      } else {
        messageData['documentUrl'] = url;
        messageData['documentName'] = fileName;
      }

      _collisionDetector.noteLocalSend();
      await _sendMediaOverHttp(messageData);

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('✓ Archivo enviado'),
            duration: Duration(seconds: 2),
            backgroundColor: Color(0xFF06B6D4),
          ),
        );
      }
    } catch (e) {
      _showAttachmentError(e);
    } finally {
      if (mounted) setState(() => _isSending = false);
    }
  }

  String _kindForExt(String ext) {
    const images = {'jpg', 'jpeg', 'png', 'gif', 'webp', 'heic', 'heif', 'bmp'};
    const videos = {'mp4', 'mov', '3gp', 'webm', 'mkv', 'avi', 'm4v'};
    if (images.contains(ext)) return 'image';
    if (videos.contains(ext)) return 'video';
    return 'document';
  }

  // El fallback depende de lo que estemos mandando: con el genérico, WhatsApp
  // trataría un video de extensión rara como archivo adjunto.
  String _mimeFor(String ext, String kind) => mimeForExtension(
        ext,
        fallback: switch (kind) {
          'image' => 'image/jpeg',
          'video' => 'video/mp4',
          _ => 'application/octet-stream',
        },
      );

  // Los adjuntos van SIEMPRE por HTTP: la respuesta es la confirmación. Por
  // socket el toast "✓ enviado" salía apenas se emitía, y si el backend
  // fallaba el error llegaba sin tempId y se descartaba: el operador creía que
  // el cliente tenía el archivo y nunca le llegó. Sin burbuja optimista para
  // adjuntos, el socket no aportaba nada más.
  //
  // 30 s porque un video de 16 MB se descarga y se mide antes de salir: con
  // 10 s daba error mientras el backend lo mandaba igual.
  Future<void> _sendMediaOverHttp(Map<String, dynamic> messageData) async {
    final response = await http
        .post(
          Uri.parse('$backendUrl/send-message'),
          headers: await authHeaders(),
          body: jsonEncode(messageData),
        )
        .timeout(const Duration(seconds: 30));
    if (response.statusCode != 200) throw Exception(response.body);
  }

  void _showAttachmentError(Object e) {
    if (!mounted) return;
    // Un timeout es el único fallo ambiguo: el backend pudo haberlo mandado
    // igual. Reenviar a ciegas se lo duplicaría al cliente.
    final text = e is TimeoutException
        ? 'No sabemos si salió: revisa el chat antes de reenviarlo'
        : 'Error: $e';
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(text), backgroundColor: Colors.red.shade600),
    );
  }

  // Abre los Ajustes de la sesión. Se usa cuando el asistente IA aún no está
  // habilitado: en lugar de bloquear al usuario, lo llevamos directo al lugar
  // donde puede activarlo.
  void _openSessionSettings() {
    openSessionSettings(context, accountId: widget.accountId, sessionId: widget.sessionId);
  }

  // Genera una sugerencia de IA y la vuelca al composer. Si `operatorInstruction`
  // viene con texto, se manda al backend como instrucción puntual de máxima
  // prioridad para guiar ESTA respuesta (modo copiloto con dirección humana).
  Future<void> _generateAIResponse({String? operatorInstruction}) async {
    setState(() => _isGenerating = true);
    try {
      final instruction = operatorInstruction?.trim() ?? '';
      final response = await http.post(
        Uri.parse('$backendUrl/generate-ai-response'),
        headers: await authHeaders(),
        body: jsonEncode({
          'chatPhone': widget.phoneNumber,
          'sessionKey': widget.sessionKey,
          'accountId': widget.accountId,
          if (instruction.isNotEmpty) 'operatorInstruction': instruction,
        }),
      ).timeout(const Duration(seconds: 45)); // > 25s del timeout backend

      if (!mounted) return;

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body) as Map<String, dynamic>;
        final text = (data['suggestedText'] as String? ?? '').trim();
        if (text.isEmpty) {
          // Caso raro: 200 pero sin texto. Avisamos en vez de quedarnos mudos.
          _showAiError('La IA no devolvió texto. Reintenta.', operatorInstruction: operatorInstruction);
          return;
        }
        setState(() => _messageController.text = text);
        _messageController.selection = TextSelection.fromPosition(
          TextPosition(offset: text.length),
        );
      } else {
        // El backend manda `{ error, code }`. Traducimos el code a un mensaje claro.
        String? code;
        String? backendMsg;
        try {
          final body = jsonDecode(response.body) as Map<String, dynamic>;
          code = body['code'] as String?;
          backendMsg = body['error'] as String?;
        } catch (_) {/* cuerpo no-JSON: usamos el status */}
        _showAiError(
          _friendlyAiError(code, backendMsg, response.statusCode),
          operatorInstruction: operatorInstruction,
        );
      }
    } on TimeoutException {
      if (mounted) {
        _showAiError('La IA tardó demasiado en responder. Reintenta.', operatorInstruction: operatorInstruction);
      }
    } catch (e) {
      debugPrint('Error generating AI response: $e');
      if (mounted) {
        _showAiError('No se pudo conectar para generar la respuesta.', operatorInstruction: operatorInstruction);
      }
    } finally {
      if (mounted) {
        setState(() => _isGenerating = false);
      }
    }
  }

  // Traduce el `code` del backend a un mensaje accionable para el operador.
  // Si no hay code conocido, cae al mensaje del backend o al status HTTP.
  String _friendlyAiError(String? code, String? backendMsg, int status) {
    switch (code) {
      case 'timeout':
        return 'La IA tardó demasiado en responder. Reintenta.';
      case 'rate_limit':
        return 'El proveedor de IA está saturado o llegaste al límite. Espera unos segundos y reintenta.';
      case 'auth':
        return 'Las credenciales del proveedor de IA no son válidas. Revísalas en ajustes.';
      case 'provider_down':
        return 'El proveedor de IA tuvo un error. Reintenta en un momento.';
      case 'safety_block':
        return 'La respuesta fue bloqueada por los filtros del modelo. Reformula con una instrucción.';
      case 'empty_response':
        return 'La IA no devolvió texto. Reintenta.';
      case 'truncated':
        // Preferimos no volcar media frase al composer sin que se note.
        return 'La respuesta quedó cortada por su longitud. Reintenta o pide una más breve.';
      case 'empty_history':
        return 'No hay mensajes suficientes para generar una respuesta.';
      default:
        return (backendMsg != null && backendMsg.isNotEmpty)
            ? backendMsg
            : 'No se pudo generar la respuesta (error $status).';
    }
  }

  // SnackBar de error rojo con acción "Reintentar" que reusa la misma instrucción
  // del operador. Solo aplica al modo manual (botón auto_awesome) — el
  // auto-responder no pasa por aquí.
  // `persist: false`: con acción, Flutter lo deja fijo por default y el aviso
  // rojo se quedaba en pantalla hasta tocarlo.
  void _showAiError(String message, {String? operatorInstruction}) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor: Colors.red.shade600,
        duration: const Duration(seconds: 6),
        persist: false,
        action: SnackBarAction(
          label: 'Reintentar',
          textColor: Colors.white,
          onPressed: () => _generateAIResponse(operatorInstruction: operatorInstruction),
        ),
      ),
    );
  }

  // Abre un cuadro para que el operador escriba una instrucción puntual antes de
  // generar (ej: "dale info de cejas HD", "hazlo más amistoso"). Se dispara con
  // long-press sobre el botón auto_awesome. Vacío = no se envía nada (equivale al
  // tap normal). La instrucción NO se persiste: guía solo esta generación.
  void _promptOperatorInstruction() {
    final controller = TextEditingController();
    showModalBottomSheet(
      context: context,
      backgroundColor: surfaceDark,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (sheetContext) {
        // Padding que sube el sheet por encima del teclado.
        return Padding(
          padding: EdgeInsets.only(
            left: 20,
            right: 20,
            top: 20,
            bottom: MediaQuery.of(sheetContext).viewInsets.bottom + 20,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Icon(Icons.auto_awesome, color: primaryAqua, size: 20),
                  const SizedBox(width: 8),
                  const Text(
                    'Instrucción para la IA',
                    style: TextStyle(color: white, fontSize: 16, fontWeight: FontWeight.w600),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              const Text(
                'Ej: "dale info de cejas HD" · "hazlo más amistoso" · "explícale por qué el precio es tan bajo"',
                style: TextStyle(color: lightText, fontSize: 12.5),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: controller,
                autofocus: true,
                minLines: 2,
                maxLines: 5,
                textInputAction: TextInputAction.newline,
                style: const TextStyle(color: white, fontSize: 15),
                cursorColor: primaryAqua,
                decoration: InputDecoration(
                  hintText: 'Escribe qué debe hacer la IA en esta respuesta…',
                  hintStyle: TextStyle(color: lightText.withValues(alpha: 0.6)),
                  filled: true,
                  fillColor: darkBg,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide(color: primaryAqua.withValues(alpha: 0.25)),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: const BorderSide(color: primaryAqua, width: 1.5),
                  ),
                ),
              ),
              const SizedBox(height: 16),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () => Navigator.pop(sheetContext),
                    child: const Text('Cancelar', style: TextStyle(color: lightText)),
                  ),
                  const SizedBox(width: 8),
                  ElevatedButton.icon(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: primaryAqua,
                      foregroundColor: darkBg,
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
                    ),
                    onPressed: () {
                      final instruction = controller.text.trim();
                      Navigator.pop(sheetContext);
                      if (instruction.isNotEmpty) {
                        _generateAIResponse(operatorInstruction: instruction);
                      }
                    },
                    icon: const Icon(Icons.auto_awesome, size: 18),
                    label: const Text('Generar', style: TextStyle(fontWeight: FontWeight.w600)),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    ).whenComplete(() {
      // Diferimos el dispose al siguiente frame: al cerrar el sheet, el TextField
      // todavía usa el controller durante su teardown (foco/teclado) en este mismo
      // frame. Si lo disponemos ya, revienta con "used after being disposed".
      WidgetsBinding.instance.addPostFrameCallback((_) => controller.dispose());
    });
  }

  // Detecta el token "/filtro" justo antes del cursor. El "/" es válido si
  // está al inicio del texto o precedido por un espacio/salto de línea (así
  // "http://" o "y/o" no disparan el selector). Devuelve [inicio, cursor) o
  // null si no hay token activo.
  TextRange? _activeSlashToken(String text, int cursor) {
    if (cursor < 0 || cursor > text.length) return null;
    var i = cursor - 1;
    while (i >= 0) {
      final ch = text[i];
      if (ch == ' ' || ch == '\n') return null; // espacio antes del "/" → corta
      if (ch == '/') {
        final prevOk = i == 0 || text[i - 1] == ' ' || text[i - 1] == '\n';
        return prevOk ? TextRange(start: i, end: cursor) : null;
      }
      i--;
    }
    return null;
  }

  void _handleQuickResponseInput(String value) {
    // Las plantillas son para el cliente; con adjunto, además, se envían.
    if (_internalMode) return;
    final sel = _messageController.selection;
    final cursor = sel.isValid ? sel.baseOffset : value.length;
    final token = _activeSlashToken(value, cursor);

    if (token == null) {
      _activeTokenRange = null;
      // El "/" desapareció: el próximo vuelve a abrir el panel aunque el
      // anterior se hubiera cerrado con Esc.
      _qrDismissed = false;
      _closeQuickResponses();
      return;
    }

    // Un "/" en otra posición es otra invocación: el Esc anterior no la ata.
    if (_activeTokenRange?.start != token.start) _qrDismissed = false;
    _activeTokenRange = token;
    if (_qrDismissed) return; // cerrado a mano: no reaparece solo
    _quickResponseFilter =
        value.substring(token.start + 1, token.end).toLowerCase();

    // Revive el listener si murió por un error; con uno vivo no hace nada.
    widget.quickResponses.start();
    _applyQuickResponseFilter();
  }

  // El catálogo cambió (llegó del servidor, o alguien editó una respuesta en
  // Ajustes o en otro dispositivo). Sólo importa con el selector pedido: si el
  // "/" se escribió antes de que llegara (web, recién abierta la sesión), el
  // panel se abre solo ahora.
  void _onQuickResponsesChanged() {
    if (!mounted || _internalMode) return;
    if (_activeTokenRange == null || _qrDismissed) return;
    _applyQuickResponseFilter(keepSelection: true);
  }

  // [keepSelection]: la lista cambió sin que el operador tocara el filtro, así
  // que el resaltado sigue a la misma respuesta. Volver arriba haría que un
  // Enter a mitad de ↑/↓ eligiera otra plantilla. Un filtro nuevo, en cambio,
  // es otra lista: el resaltado vuelve arriba.
  void _applyQuickResponseFilter({bool keepSelection = false}) {
    final filtered =
        filterQuickResponses(widget.quickResponses.value, _quickResponseFilter);
    final index = keepSelection
        ? keepHighlight(before: _qrFiltered, index: _qrIndex, after: filtered)
        : 0;

    setState(() {
      _qrFiltered = filtered;
      _qrIndex = index;
    });
    if (!keepSelection) {
      if (_qrScroll.hasClients) _qrScroll.jumpTo(0);
    } else {
      // El panel puede estar recién montado: su scroll existe tras el frame.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _ensureQuickResponseVisible();
      });
    }
  }

  // `dismissed: true` sólo cuando lo cierra el usuario con Esc. El catálogo no
  // se suelta: vive en ChatsScreen y se actualiza solo.
  void _closeQuickResponses({bool dismissed = false}) {
    if (dismissed) _qrDismissed = true;
    if (_qrFiltered.isEmpty) return;
    setState(() {
      _qrFiltered = [];
      _qrIndex = 0;
    });
  }

  // ↑/↓ con vuelta al otro extremo: en una lista corta llegar al último
  // subiendo desde el primero es más rápido que recorrerla entera.
  void _moveQuickResponseSelection(int delta) {
    if (_qrFiltered.isEmpty) return;
    final len = _qrFiltered.length;
    setState(() => _qrIndex = (_qrIndex + delta + len) % len);
    _ensureQuickResponseVisible();
  }

  // Con filas de alto fijo, "traer a la vista" es aritmética pura: no hace
  // falta esperar al layout ni sembrar una GlobalKey por fila.
  void _ensureQuickResponseVisible() {
    if (!_qrScroll.hasClients) return;
    final top = _qrIndex * _qrRowHeight;
    final bottom = top + _qrRowHeight;
    final offset = _qrScroll.offset;
    final viewport = _qrScroll.position.viewportDimension;

    double? target;
    if (top < offset) {
      target = top;
    } else if (bottom > offset + viewport) {
      target = bottom - viewport;
    }
    if (target == null) return;
    // jumpTo, no animateTo: mantener pulsada la flecha dispara repeticiones a
    // ~30/s y las animaciones encoladas se sentirían como un arrastre pastoso.
    _qrScroll.jumpTo(target.clamp(0.0, _qrScroll.position.maxScrollExtent));
  }

  // El panel vive dentro del Column del composer: al abrirse encoge la
  // conversación en vez de flotar sobre ella. La lista de mensajes es
  // `reverse: true`, así que el mensaje más nuevo sigue clavado abajo y no hay
  // salto de scroll.
  Widget _quickResponsesPanel() {
    if (!_qrOpen) return const SizedBox.shrink();

    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      constraints: const BoxConstraints(maxHeight: _qrMaxHeight),
      decoration: BoxDecoration(
        color: darkBg.withValues(alpha: 0.6),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: primaryAqua.withValues(alpha: 0.2)),
      ),
      clipBehavior: Clip.antiAlias,
      child: ListView.builder(
        controller: _qrScroll,
        padding: EdgeInsets.zero,
        shrinkWrap: true,
        itemExtent: _qrRowHeight,
        itemCount: _qrFiltered.length,
        itemBuilder: (_, idx) => _quickResponseRow(_qrFiltered[idx], idx),
      ),
    );
  }

  Widget _quickResponseRow(Map<String, dynamic> qr, int idx) {
    final selected = idx == _qrIndex;
    final isLast = idx == _qrFiltered.length - 1;
    final title = qr['title'] as String? ?? '';
    // Vista previa en una línea: los saltos se aplanan para que el texto no
    // se corte en la primera frase corta de una plantilla larga.
    final preview = (qr['text'] as String? ?? '').replaceAll('\n', ' ').trim();
    final attachKind = attachmentFromDoc(qr).kind;

    return MouseRegion(
      // El hover mueve el MISMO resaltado que las flechas: con dos highlights
      // independientes no se sabría cuál se lleva el Enter.
      onEnter: (_) {
        if (_qrIndex != idx) setState(() => _qrIndex = idx);
      },
      child: InkWell(
        // Sin foco propio: el clic no debe quitárselo al composer.
        canRequestFocus: false,
        onTap: () => _selectQuickResponse(qr),
        child: Container(
          padding: const EdgeInsets.fromLTRB(8, 4, 10, 4),
          decoration: BoxDecoration(
            color: selected ? primaryAqua.withValues(alpha: 0.12) : null,
            border: Border(
              left: BorderSide(
                color: selected ? primaryAqua : Colors.transparent,
                width: 2,
              ),
              bottom: BorderSide(
                color: isLast ? Colors.transparent : primaryAqua.withValues(alpha: 0.1),
              ),
            ),
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: const TextStyle(color: primaryAqua, fontWeight: FontWeight.w600, fontSize: 12),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    if (preview.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: Text(
                          preview,
                          style: TextStyle(color: lightText.withValues(alpha: 0.5), fontSize: 10),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                ),
              ),
              if (attachKind != QrAttachKind.none) ...[
                const SizedBox(width: 4),
                Icon(
                  switch (attachKind) {
                    QrAttachKind.image => Icons.image,
                    QrAttachKind.video => Icons.videocam,
                    QrAttachKind.document || QrAttachKind.none => Icons.description,
                  },
                  size: 14,
                  color: primaryAqua.withValues(alpha: 0.6),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  void _selectQuickResponse(Map<String, dynamic> template) {
    final text = template['text'] as String? ?? '';
    final title = template['title'] as String? ?? '';
    // attachmentFromDoc aplica la misma prioridad que el backend al enviar
    // (documento > video > imagen), así que lo que se confirma en el diálogo
    // es lo que realmente sale.
    final attach = attachmentFromDoc(template);

    _closeQuickResponses();

    // Sólo texto: no se envía, se inserta en el composer para poder editarlo.
    if (attach.isEmpty) {
      _insertAtToken(text);
      return;
    }

    // El "/filtro" se queda escrito, pero esta invocación ya eligió. Sin
    // soltar el token, una edición remota del catálogo reabriría el panel
    // solo (hasta detrás del diálogo) y el Enter del composer se iría a él.
    // La siguiente tecla lo vuelve a detectar en el texto, como siempre.
    _activeTokenRange = null;

    showDialog(
      context: context,
      builder: (_) => _QuickResponseDialog(
        title: title,
        caption: text,
        attachment: attach,
        // Enviar con el texto editado (puede quedar vacío → adjunto solo)
        onSend: (editedCaption) => _sendQuickResponseMedia(attach, editedCaption),
      ),
    );
  }

  // Reemplaza el token "/filtro" por el texto de la respuesta, conservando lo
  // que haya antes y después, y deja el cursor justo al final de lo insertado.
  void _insertAtToken(String insert) {
    final value = _messageController.text;
    // Usar el token guardado al escribir; si no hay, caer al cursor/fin actual
    final sel = _messageController.selection;
    final cursor = sel.isValid ? sel.baseOffset : value.length;
    final token = _activeTokenRange ?? _activeSlashToken(value, cursor);
    final start = token?.start ?? cursor;
    final end = token?.end ?? cursor;

    final newText = value.replaceRange(start, end, insert);
    final newCursor = start + insert.length;

    setState(() => _messageController.text = newText);
    _messageController.selection =
        TextSelection.fromPosition(TextPosition(offset: newCursor));
    _activeTokenRange = null;
    // Devolver el foco al composer para seguir escribiendo sin tocar nada
    _inputFocusNode.requestFocus();
  }

  // Envía una respuesta rápida con adjunto. El caption ya viene editado por el
  // operador y puede ir vacío (adjunto solo).
  //
  // Los tres tipos pasan por acá. Antes había un método por tipo, copiados
  // enteros salvo por dos claves del payload.
  Future<void> _sendQuickResponseMedia(QrAttachment attach, String text) async {
    if (attach.isEmpty) return;
    if (!await _confirmIfCollision()) return;

    setState(() => _isSending = true);

    try {
      final messageData = <String, dynamic>{
        'to': widget.phoneNumber,
        'text': text,
        'sessionKey': widget.sessionKey,
        'accountId': widget.accountId,
        // Sin `cleanupAfterSend`: la plantilla vive en `quick_responses/` y
        // tiene que sobrevivir al envío para poder reusarse.
        if (attach.mimeType.isNotEmpty) 'mimetype': attach.mimeType,
        ...switch (attach.kind) {
          QrAttachKind.image => {'imageUrl': attach.url},
          QrAttachKind.video => {'videoUrl': attach.url},
          QrAttachKind.document => {
              'documentUrl': attach.url,
              'documentName': attach.name,
            },
          QrAttachKind.none => const <String, dynamic>{},
        },
      };

      _collisionDetector.noteLocalSend();
      await _sendMediaOverHttp(messageData);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('✓ Respuesta enviada'), duration: Duration(seconds: 2), backgroundColor: Color(0xFF06B6D4)),
        );
      }
    } catch (e) {
      _showAttachmentError(e);
    } finally {
      if (mounted) setState(() => _isSending = false);
    }
  }

  // ─── Guarda de choque ──────────────────────────────────────────────────

  // Corre en cada build del stream, pero es idempotente: un snapshot ya visto
  // no trae ids nuevos. Sólo deserializa los docs nuevos.
  void _detectCollision(QuerySnapshot snapshot) {
    final docs = snapshot.docs;
    final hit = _collisionDetector.onSnapshot(
      idsNewestFirst: [for (final d in docs) d.id],
      fromCache: snapshot.metadata.isFromCache,
      // Escribiéndole al equipo no hay respuesta al cliente que pueda chocar.
      composing: !_internalMode && _messageController.text.trim().isNotEmpty,
      myUid: _myUid,
      read: (id) {
        final data = docs.firstWhere((d) => d.id == id).data()
            as Map<String, dynamic>;
        return CollisionCandidate(
          id: id,
          fromMe: (data['fromMe'] as bool?) ?? false,
          senderType: data['senderType'] as String?,
          senderName: data['senderName'] as String?,
          senderUid: data['senderUid'] as String?,
          preview: _previewForDraft(
            (data['text'] as String?) ?? '',
            data['mediaType'] as String?,
          ),
        );
      },
    );
    if (hit == null) return;
    // Mutar un notifier durante build está prohibido.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _collision.value = hit;
      _collisionAcked = false;
    });
  }

  // Punto único por el que pasa cada envío de la vista. Sólo frena si hay un
  // choque que todavía no viste: "Revisar" (o tocar fuera) cuenta como visto.
  Future<bool> _confirmIfCollision() async {
    final collision = _collision.value;
    if (collision == null || _collisionAcked) return true;
    final send = await showDialog<bool>(
      context: context,
      builder: (_) => _CollisionDialog(collision: collision),
    );
    if (!mounted) return false;
    if (send == true) return true;
    _collisionAcked = true;
    return false;
  }

  void _dismissCollision() {
    _collision.value = null;
    _collisionAcked = false;
  }

  DateTime _waTime(QueryDocumentSnapshot d) =>
      ((d.data() as Map<String, dynamic>)['timestamp'] as Timestamp).toDate();

  DateTime _entryTime(Object entry) => entry is InternalMessage
      ? entry.timestamp
      : _waTime(entry as QueryDocumentSnapshot);

  // Burbuja de un mensaje de WhatsApp (del cliente o nuestro hacia él).
  Widget _buildWaBubble(QueryDocumentSnapshot msg, DateTime msgDate) {
    final data = msg.data() as Map<String, dynamic>;
    // Snapshot para el draft: el preview en la franja del composer
    // muestra el texto del mensaje (o un fallback si era media sin
    // caption — usamos el mismo prefijo del backend, ej. "📷 Imagen").
    final msgText = (data['text'] as String?) ?? '';
    final msgMediaType = data['mediaType'] as String?;
    final draftPreview = _previewForDraft(msgText, msgMediaType);
    final fromMe = (data['fromMe'] as bool?) ?? false;
    // Llegó por la línea anterior, que quedó recibiendo tras el cambio.
    final previousNumber = data['previousNumber'] as String?;
    final quotedId = data['quotedMessageId'] as String?;

    return MessageBubble(
      key: ValueKey(msg.id),
      text: msgText,
      fromMe: fromMe,
      fromPreviousNumber: isFromPreviousNumber(msgDate, widget.numberHistory, previousNumber: previousNumber),
      viaPreviousLine: previousNumber != null && !fromMe,
      isCloudApi: widget.isCloudApi,
      isTemplate: (data['isTemplate'] as bool?) ?? false,
      templateName: data['templateName'] as String?,
      deliveryStatus: data['deliveryStatus'] as String?,
      deliveryError: data['deliveryError'] as String?,
      timestamp: msgDate,
      messageId: msg.id,
      chatPhone: widget.phoneNumber,
      sessionKey: widget.sessionKey,
      accountId: widget.accountId,
      sessionPhone: widget.sessionId,
      senderType: data['senderType'] as String?,
      senderName: data['senderName'] as String?,
      mediaType: msgMediaType,
      mediaThumbBase64: data['mediaThumbBase64'] as String?,
      mediaWidth: (data['mediaWidth'] as num?)?.toDouble(),
      mediaHeight: (data['mediaHeight'] as num?)?.toDouble(),
      mediaUrl: data['mediaUrl'] as String?,
      mediaStatus: data['mediaStatus'] as String?,
      mediaFileName: data['mediaFileName'] as String?,
      mediaSize: (data['mediaSize'] as num?)?.toInt(),
      mediaIsPtt: data['mediaIsPtt'] as bool?,
      mediaDuration: (data['mediaDuration'] as num?)?.toInt(),
      mediaIsGif: data['mediaIsGif'] as bool?,
      reactions: data['reactions'] as Map<String, dynamic>?,
      edited: data['edited'] as bool?,
      revoked: data['revoked'] as bool?,
      quotedMessageId: quotedId,
      quotedText: data['quotedText'] as String?,
      quotedFromMe: data['quotedFromMe'] as bool?,
      onQuoteTap: quotedId == null
          ? null
          : () => _goToMessage(quotedId, returnTo: msg.id, fromQuote: true),
      onReplyTap: () => _setReplyDraft(ReplyDraft(
        messageId: msg.id,
        text: draftPreview,
        fromMe: (data['fromMe'] as bool?) ?? false,
      )),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        // Messages
        Expanded(
          // Tap en cualquier parte vacía de la conversación → cierra el
          // teclado. El ListView no tiene reconocedor de tap (solo arrastre),
          // así que un tap limpio lo gana este detector; los taps sobre
          // burbujas los gana su GestureDetector interno (el más anidado).
          child: GestureDetector(
            behavior: HitTestBehavior.translucent,
            onTap: () => FocusManager.instance.primaryFocus?.unfocus(),
            child: Stack(
            children: [
              // Fecha flotante arriba mientras se desliza, como WhatsApp.
              StickyDayHeader(
                tracker: _dayItems,
                child: StreamBuilder<QuerySnapshot>(
            stream: FirebaseFirestore.instance
                .collection(accountsCollection)
                .doc(widget.accountId)
                .collection('whatsapp_sessions')
                .doc(widget.sessionId)
                .collection('chats')
                .doc(widget.phoneNumber)
                .collection('messages')
                .orderBy('timestamp', descending: true)
                .limit(_messageLimit) // 📌 Aplicar límite dinámico
                .snapshots(),
            builder: (context, snapshot) {
              if (!snapshot.hasData) return const Center(child: CircularProgressIndicator(valueColor: AlwaysStoppedAnimation<Color>(primaryAqua)));
              
              final messages = snapshot.data!.docs;
              _detectCollision(snapshot.data!);

              // En sesiones Cloud API, verificamos si hay al menos un mensaje
              // entrante del cliente en las últimas 24 horas (ventana de
              // atención gratuita para responder con texto libre).
              if (widget.isCloudApi) {
                final cutoff = DateTime.now().subtract(const Duration(hours: 24));
                var hasRecentIncoming = false;
                for (final d in messages) {
                  final map = d.data() as Map<String, dynamic>;
                  if (map['fromMe'] == false) {
                    final ts = (map['timestamp'] as Timestamp?)?.toDate();
                    if (ts != null && ts.isAfter(cutoff)) {
                      hasRecentIncoming = true;
                    }
                    break; // Vienen ordenados desc por timestamp.
                  }
                }
                if (_hasRecentCustomerMessage.value != hasRecentIncoming) {
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (mounted) _hasRecentCustomerMessage.value = hasRecentIncoming;
                  });
                }
              }
              
              // Si nos devuelven menos de lo que pedimos, es que ya no hay más mensajes en el servidor
              if (messages.length < _messageLimit) {
                _hasMore = false;
              }

              // Capa optimista: burbujas locales en vuelo (relojito/fallidas)
              // por encima del stream de Firestore. ListenableBuilder para que
              // los acks (✓ / fallo) rebuildeen sin tocar el StreamBuilder.
              final pendingChatKey = PendingMessagesService.chatKey(
                  widget.sessionKey, widget.phoneNumber);
              // Los internos del equipo van por su propio stream: no viven en
              // `messages/` (ver backend/src/services/internalMessages.ts). Si
              // todavía no llegó, la conversación se pinta igual sin ellos.
              return StreamBuilder<QuerySnapshot>(
                stream: _internalStream,
                builder: (context, internalSnapshot) {
                  return ListenableBuilder(
                listenable: Listenable.merge(
                    [PendingMessagesService(), InternalMessagesService()]),
                builder: (context, _) {
                  final docIds = <String>{for (final d in messages) d.id};
                  // El eco de un envío del CRM trae el tempId de su burbuja:
                  // la reconcilia aunque el ack se haya perdido. Sólo se junta
                  // con algo en vuelo, y no cuesta deserializar: _waTime ya lo
                  // hace con cada doc para mergeTimeline.
                  final tempIds = <String>{
                    if (PendingMessagesService().hasPendingFor(pendingChatKey))
                      for (final d in messages)
                        if ((d.data() as Map<String, dynamic>)['clientTempId']
                            case final String id)
                          id,
                  };
                  final pendings = PendingMessagesService().visibleForChat(
                      pendingChatKey, docIds,
                      presentTempIds: tempIds);
                  // Un error aquí no se ve en pantalla: el autor sigue viendo su
                  // copia local y nadie más ve nada. Pasó con los índices sin
                  // desplegar; el mensaje de Firestore trae el link para crearlo.
                  if (internalSnapshot.hasError) {
                    debugPrint('[Interno] No se pudieron leer los internos: ${internalSnapshot.error}');
                  }
                  final internalDocs = (internalSnapshot.data?.docs ??
                          const <QueryDocumentSnapshot>[])
                      .where((d) => !InternalMessagesService().isDeleting(d.id))
                      .toList();
                  final internalIds = <String>{for (final d in internalDocs) d.id};
                  final internal = [
                    ...InternalMessagesService().pendingFor(
                        widget.sessionId, widget.phoneNumber, internalIds),
                    ...internalDocs.map(InternalMessage.fromDoc).nonNulls,
                  ]..sort((a, b) => b.timestamp.compareTo(a.timestamp));
                  // Purga post-frame de burbujas cuyo doc real ya llegó
                  // (mutar el service durante build está prohibido).
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    PendingMessagesService().purgeReconciled(
                        pendingChatKey, docIds,
                        presentTempIds: tempIds);
                    InternalMessagesService().purgeReconciled(
                        widget.sessionId, widget.phoneNumber, internalIds);
                  });

                  final timeline = mergeTimeline<QueryDocumentSnapshot>(
                    wa: messages,
                    waTime: _waTime,
                    internal: internal,
                    waComplete: !_hasMore,
                  );
                  _timeline = timeline;
                  _pendingCount = pendings.length;

                  // Salto pendiente: tras pintar este set intentamos localizar el
                  // mensaje objetivo (post-frame para no llamar setState en build).
                  if (_pendingJumpId != null) {
                    WidgetsBinding.instance.addPostFrameCallback((_) {
                      if (mounted) _resolveJump(messages, timeline);
                    });
                  }

                  if (timeline.isEmpty && pendings.isEmpty) {
                    return const Center(child: Text('Sin mensajes', style: TextStyle(color: lightText, fontSize: 16)));
                  }

                  // Aviso al pie tras un cambio de número: lo último del chat
                  // es del número anterior, así que el cliente todavía no
                  // conoce el nuevo. Se decide por el mensaje de WhatsApp más
                  // nuevo (un interno no le contesta al cliente).
                  var showNewNumberFooter = false;
                  if (widget.numberHistory.isNotEmpty && pendings.isEmpty) {
                    final newestWa = timeline.whereType<QueryDocumentSnapshot>().firstOrNull;
                    final newestData = newestWa?.data() as Map<String, dynamic>?;
                    showNewNumberFooter = showNewNumberHint(
                      newestAt: newestWa == null ? null : _entryTime(newestWa),
                      newestPreviousNumber: newestData?['previousNumber'] as String?,
                      changes: widget.numberHistory,
                    );
                  }

                  return ListView.builder(
                controller: _scrollController,
                // Al empezar a deslizar para revisar el historial, baja el
                // teclado solo (gesto estándar WhatsApp/iMessage).
                keyboardDismissBehavior:
                    ScrollViewKeyboardDismissBehavior.onDrag,
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
                itemCount: pendings.length + timeline.length + (_hasMore ? 1 : 0),
                reverse: true, // Importante: el índice 0 es el mensaje más nuevo (abajo)
                itemBuilder: (context, index) {
                  // Burbujas optimistas primero: con reverse:true el índice 0
                  // queda abajo, y lo pendiente es siempre lo más nuevo.
                  if (index < pendings.length) {
                    final p = pendings[pendings.length - 1 - index];
                    final quotedId = p.payload['quotedMessageId'] as String?;
                    return IndexProbe(
                      index: index,
                      tracker: _builtItems,
                      child: DayProbe(
                        day: p.timestamp,
                        tracker: _dayItems,
                        child: MessageBubble(
                        key: ValueKey(p.tempId),
                        text: p.text,
                        fromMe: true,
                        isCloudApi: widget.isCloudApi,
                        timestamp: p.timestamp,
                        messageId: p.tempId,
                        chatPhone: widget.phoneNumber,
                        sessionKey: widget.sessionKey,
                        accountId: widget.accountId,
                        sessionPhone: widget.sessionId,
                        quotedMessageId: quotedId,
                        quotedText: p.payload['quotedText'] as String?,
                        quotedFromMe: p.payload['quotedFromMe'] as bool?,
                        // Sin returnTo: la burbuja en vuelo está al fondo, y la
                        // flecha de bajar ya lleva ahí.
                        onQuoteTap: quotedId == null
                            ? null
                            : () => _goToMessage(quotedId, fromQuote: true),
                        sendStatus: switch (p.status) {
                          PendingStatus.sending => 'pending',
                          PendingStatus.sent => 'sent',
                          PendingStatus.failed => 'failed',
                        },
                        onFailedActions: () => _showFailedSendSheet(
                          error: p.error,
                          text: p.text,
                          onRetry: () => _retryPending(p),
                          onDiscard: () => PendingMessagesService().discard(p.tempId),
                        ),
                      ),
                      ),
                    );
                  }

                  final entryIndex = index - pendings.length;
                  // Si es el último elemento y hay más, mostrar spinner de carga
                  if (entryIndex == timeline.length) {
                    return IndexProbe(
                      index: index,
                      tracker: _builtItems,
                      child: const Center(
                        child: Padding(
                          padding: EdgeInsets.symmetric(vertical: 20),
                          child: SizedBox(
                            width: 20,
                            height: 20,
                            child: CircularProgressIndicator(strokeWidth: 2, valueColor: AlwaysStoppedAnimation<Color>(primaryAqua)),
                          ),
                        ),
                      ),
                    );
                  }

                  final entry = timeline[entryIndex];
                  final entryDate = _entryTime(entry);

                  // Separador de día: en lista reverse:true, index mayor = más
                  // viejo. Mostramos cabecera arriba de este elemento si es el
                  // más viejo de su día en el set cargado (older==null) o si el
                  // inmediatamente más viejo es de otro día. Los internos
                  // cuentan igual que cualquier mensaje.
                  final older = (entryIndex + 1 < timeline.length)
                      ? timeline[entryIndex + 1]
                      : null;
                  final showSeparator =
                      older == null || !_isSameDay(entryDate, _entryTime(older));
                  // Cambio de número entre este elemento y el anterior. En el
                  // borde de lo cargado (older == null) no se sabe: aparece al
                  // cargar la página siguiente, igual que los internos.
                  final numberChange = older == null || widget.numberHistory.isEmpty
                      ? null
                      : numberChangeBetween(_entryTime(older), entryDate, widget.numberHistory);
                  final footer = showNewNumberFooter && entryIndex == 0;

                  final Widget content = entry is InternalMessage
                      ? InternalMessageCard(
                          key: ValueKey('internal_${entry.id}'),
                          message: entry,
                          myUid: _myUid,
                          onPressed: () => _showInternalActions(entry),
                        )
                      // Siempre envuelta, no sólo cuando es destino: así el
                      // resalte no recrea la burbuja (ver JumpTarget).
                      : JumpTarget(
                          highlighted: (entry as QueryDocumentSnapshot).id == _highlightId,
                          anchorKey: entry.id == _jumpTargetId ? _jumpKey : null,
                          child: _buildWaBubble(entry, entryDate),
                        );

                  // El Column NO se reversea internamente — el listview sólo
                  // invierte el orden de items, no su contenido. Por eso el
                  // separador va como PRIMER hijo: queda visualmente arriba
                  // del primer mensaje del día (igual que en WhatsApp).
                  // Las marcas de cambio de número viajan en el mismo Column
                  // que el separador de día: no agregan elementos a la lista,
                  // así que los índices que usa el salto no se mueven.
                  final Widget item = showSeparator || numberChange != null || footer
                      ? Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (showSeparator)
                              DaySeparator(day: entryDate, tracker: _dayItems),
                            if (numberChange != null)
                              _NumberChangeMark(
                                icon: Icons.swap_horiz,
                                label: 'Cambio de número · antes ${displayPhone(numberChange.phone)}',
                              ),
                            content,
                            if (footer)
                              _NumberChangeMark(
                                icon: Icons.info_outline,
                                label: 'Lo que envíes ahora sale de '
                                    '${displayPhone(widget.sessionPhone ?? widget.sessionId)}',
                              ),
                          ],
                        )
                      : content;

                  // El salto necesita saber qué índices están construidos para
                  // decidir hacia dónde seguir (ver jump_to_message.dart).
                  // Y la fecha flotante, qué día pasa por debajo.
                  return IndexProbe(
                    index: index,
                    tracker: _builtItems,
                    child: DayProbe(
                      day: entryDate,
                      tracker: _dayItems,
                      child: item,
                    ),
                  );
                },
              );
                },
              );
                },
              );
            },
          ),
              ),
              Positioned(
                right: 16,
                bottom: 16,
                child: _scrollToBottomButton(),
              ),
            ],
          ),
          ),
        ),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          decoration: BoxDecoration(
            color: surfaceDark,
            border: Border(top: BorderSide(color: primaryAqua.withValues(alpha: 0.1), width: 1))
          ),
          child: SafeArea(
            child: Builder(
              builder: (context) {
                final sKey = widget.sessionKey;
                final bool isDisconnected = sKey == null || sKey == 'disconnected';
                
                if (isDisconnected) {
                  return Container(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    width: double.infinity,
                    child: const Text(
                      'Cuenta desvinculada. Re-vincula para enviar mensajes.',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: Colors.redAccent, fontSize: 13, fontWeight: FontWeight.w500),
                    ),
                  );
                }
                
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    // 👥 Choque / compañeros en este chat. Arriba de todo: es
                    // lo que hay que saber antes de escribir.
                    ListenableBuilder(
                      listenable: Listenable.merge(
                          [_collision, TeamPresenceService()]),
                      builder: (context, _) => TeamPresenceBanner(
                        collision: _collision.value,
                        onDismissCollision: _dismissCollision,
                        viewers: TeamPresenceService()
                            .othersIn(widget.sessionId, widget.phoneNumber),
                        myUid: _myUid,
                      ),
                    ),
                    // 🔒 Modo interno: a quién se avisa y qué ve el cliente
                    // (nada).
                    if (_internalMode) _internalStrip(),
                    // ☁️ Cloud API: aviso de ventana de atención de 24h cuando
                    // el cliente aún no ha escrito (o pasaron >24h desde su
                    // último mensaje). Permite abrir el selector de plantillas
                    // con un toque sin bloquear el input.
                    if (widget.isCloudApi && !_internalMode)
                      ValueListenableBuilder<bool>(
                        valueListenable: _hasRecentCustomerMessage,
                        builder: (context, hasRecent, _) {
                          if (hasRecent) return const SizedBox.shrink();
                          return Container(
                            margin: const EdgeInsets.only(bottom: 8),
                            padding: const EdgeInsets.fromLTRB(10, 7, 6, 7),
                            decoration: BoxDecoration(
                              color: primaryAqua.withValues(alpha: 0.08),
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(
                                color: primaryAqua.withValues(alpha: 0.25),
                              ),
                            ),
                            child: Row(
                              children: [
                                const Icon(
                                  Icons.verified_outlined,
                                  size: 16,
                                  color: primaryAqua,
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    'Ventana de 24h cerrada · Usa una plantilla oficial para iniciar o retomar',
                                    style: TextStyle(
                                      color: white.withValues(alpha: 0.9),
                                      fontSize: 12,
                                      height: 1.25,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 6),
                                TextButton.icon(
                                  onPressed: _isSending ? null : _openTemplateSheet,
                                  icon: const Icon(Icons.send_rounded, size: 13),
                                  label: const Text(
                                    'Plantilla',
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                  style: TextButton.styleFrom(
                                    foregroundColor: darkBg,
                                    backgroundColor: primaryAqua,
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 10,
                                      vertical: 6,
                                    ),
                                    minimumSize: const Size(0, 28),
                                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(8),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          );
                        },
                      ),
                    // Selector de respuestas rápidas ("/"): arriba de todo,
                    // pegado al composer y navegable con ↑/↓ + Enter.
                    _quickResponsesPanel(),
                    // Cintillo del agente de seguimiento: aparece cuando el chat
                    // trae un borrador encolado. Comunica que el texto del
                    // composer es una propuesta editable, y ofrece descartarla.
                    ValueListenableBuilder<bool>(
                      valueListenable: _followupScheduled,
                      builder: (context, scheduled, _) {
                        if (!scheduled) return const SizedBox.shrink();
                        return Container(
                          margin: const EdgeInsets.only(bottom: 8),
                          padding: const EdgeInsets.fromLTRB(10, 8, 4, 8),
                          decoration: BoxDecoration(
                            color: primaryAqua.withValues(alpha: 0.1),
                            borderRadius: BorderRadius.circular(8),
                            border: Border(left: BorderSide(color: primaryAqua, width: 3)),
                          ),
                          child: Row(
                            children: [
                              const Icon(Icons.schedule_send_outlined, size: 16, color: primaryAqua),
                              const SizedBox(width: 8),
                              const Expanded(
                                child: Text(
                                  'Seguimiento aprobado · sale solo en la fila de envío',
                                  style: TextStyle(color: primaryAqua, fontSize: 12, fontWeight: FontWeight.w600),
                                ),
                              ),
                              TextButton(
                                onPressed: _unscheduleFollowup,
                                style: TextButton.styleFrom(
                                  foregroundColor: lightText,
                                  padding: const EdgeInsets.symmetric(horizontal: 8),
                                  minimumSize: const Size(0, 32),
                                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                ),
                                child: const Text('No enviar', style: TextStyle(fontSize: 12)),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                    ValueListenableBuilder<bool>(
                      valueListenable: _isFollowupChat,
                      builder: (context, isFollowup, _) {
                        if (!isFollowup) return const SizedBox.shrink();
                        return Container(
                          margin: const EdgeInsets.only(bottom: 8),
                          padding: const EdgeInsets.fromLTRB(10, 8, 4, 8),
                          decoration: BoxDecoration(
                            color: primaryAqua.withValues(alpha: 0.1),
                            borderRadius: BorderRadius.circular(8),
                            border: Border(left: BorderSide(color: primaryAqua, width: 3)),
                          ),
                          child: Row(
                            children: [
                              const Icon(Icons.auto_awesome, size: 16, color: primaryAqua),
                              const SizedBox(width: 8),
                              const Expanded(
                                child: Text(
                                  'Borrador del agente · edítalo y envía',
                                  style: TextStyle(color: primaryAqua, fontSize: 12, fontWeight: FontWeight.w600),
                                ),
                              ),
                              TextButton(
                                onPressed: _dismissFollowupDraft,
                                style: TextButton.styleFrom(
                                  foregroundColor: lightText,
                                  padding: const EdgeInsets.symmetric(horizontal: 8),
                                  minimumSize: const Size(0, 32),
                                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                                ),
                                child: const Text('Descartar', style: TextStyle(fontSize: 12)),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                    // Franja de "respondiendo a..." arriba del input. Se muestra
                    // sólo cuando hay un draft activo. ValueListenableBuilder
                    // evita rebuilds del Row de input cuando cambia el draft.
                    ValueListenableBuilder<ReplyDraft?>(
                      valueListenable: _replyDraft,
                      builder: (context, draft, _) {
                        if (draft == null) return const SizedBox.shrink();
                        final accent = draft.fromMe ? primaryAqua : const Color(0xFF10B981);
                        return Container(
                          margin: const EdgeInsets.only(bottom: 8),
                          padding: const EdgeInsets.fromLTRB(10, 8, 4, 8),
                          decoration: BoxDecoration(
                            color: darkBg.withValues(alpha: 0.6),
                            borderRadius: BorderRadius.circular(8),
                            border: Border(left: BorderSide(color: accent, width: 3)),
                          ),
                          child: Row(
                            children: [
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text(
                                      draft.fromMe ? 'Respondiéndote' : 'Respondiendo al cliente',
                                      style: TextStyle(
                                        color: accent,
                                        fontSize: 11,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      draft.text.isEmpty ? '(sin contenido)' : draft.text,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        color: lightText,
                                        fontSize: 13,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              IconButton(
                                icon: const Icon(Icons.close, size: 18),
                                color: lightText,
                                tooltip: 'Cancelar respuesta',
                                onPressed: _clearReplyDraft,
                                splashRadius: 18,
                                padding: EdgeInsets.zero,
                                constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                    Row(
                  children: [
                    // El botón de adjuntar se retira mientras hay texto para
                    // darle todo el ancho al TextField. Colapsa su ancho + fade
                    // (SizeTransition horizontal) y reaparece igual al vaciarse.
                    ValueListenableBuilder<bool>(
                      valueListenable: _hasText,
                      builder: (context, hasText, _) {
                        return AnimatedSwitcher(
                          duration: const Duration(milliseconds: 200),
                          switchInCurve: Curves.easeOut,
                          switchOutCurve: Curves.easeIn,
                          transitionBuilder: (child, animation) => SizeTransition(
                            sizeFactor: animation,
                            axis: Axis.horizontal,
                            alignment: Alignment.centerLeft,
                            child: FadeTransition(opacity: animation, child: child),
                          ),
                          // En modo interno tampoco: los internos son sólo texto.
                          child: (hasText || _internalMode)
                              ? const SizedBox(key: ValueKey('attach-hidden'))
                              : Row(
                                  key: const ValueKey('attach-btn'),
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    IconButton(
                                      icon: const Icon(Icons.attach_file_rounded, size: 22),
                                      color: lightText,
                                      tooltip: 'Adjuntar archivo',
                                      onPressed: _isSending ? null : _showAttachmentMenu,
                                    ),
                                    if (widget.isCloudApi)
                                      IconButton(
                                        icon: const Icon(Icons.article_outlined, size: 20),
                                        color: primaryAqua,
                                        tooltip: 'Enviar plantilla de Meta',
                                        onPressed: _isSending ? null : _openTemplateSheet,
                                      ),
                                  ],
                                ),
                        );
                      },
                    ),
                    Expanded(
                      child: Focus(
                        // Este Focus está por DEBAJO de DefaultTextEditingShortcuts
                        // en el árbol, así que ve las teclas antes que el
                        // TextField: por eso puede quedarse con las flechas
                        // (que si no moverían el cursor) y con el Enter.
                        onKeyEvent: (node, event) {
                          final key = event.logicalKey;
                          final isPress = event is KeyDownEvent;
                          // Las flechas también aceptan repetición: mantenerlas
                          // pulsadas recorre la lista.
                          final isPressOrRepeat = isPress || event is KeyRepeatEvent;
                          final shift = HardwareKeyboard.instance.isShiftPressed;

                          // Con el selector de respuestas rápidas abierto, el
                          // teclado le pertenece a él.
                          if (_qrOpen) {
                            if (isPressOrRepeat && key == LogicalKeyboardKey.arrowDown) {
                              _moveQuickResponseSelection(1);
                              return KeyEventResult.handled;
                            }
                            if (isPressOrRepeat && key == LogicalKeyboardKey.arrowUp) {
                              _moveQuickResponseSelection(-1);
                              return KeyEventResult.handled;
                            }
                            if (isPress && key == LogicalKeyboardKey.escape) {
                              // Cierra el panel pero deja el "/filtro" escrito:
                              // si de verdad querías mandar ese texto, Enter ya
                              // lo envía en vez de elegir una plantilla.
                              _closeQuickResponses(dismissed: true);
                              return KeyEventResult.handled;
                            }
                            if (isPress &&
                                (key == LogicalKeyboardKey.tab ||
                                    (key == LogicalKeyboardKey.enter && !shift))) {
                              _selectQuickResponse(_qrFiltered[_qrIndex]);
                              return KeyEventResult.handled;
                            }
                          }

                          if (isPress && key == LogicalKeyboardKey.enter && !shift) {
                            _internalMode ? _sendInternal() : _sendMessage();
                            return KeyEventResult.handled;
                          }
                          return KeyEventResult.ignored;
                        },
                        child: TextField(
                          controller: _messageController,
                          focusNode: _inputFocusNode,
                          // Auto-crece de 1 a 6 líneas y, a partir de ahí,
                          // scrollea internamente en vez de crecer sin tope.
                          // Así una respuesta de IA larga nunca queda detrás
                          // del teclado: el final siempre es alcanzable.
                          minLines: 1,
                          maxLines: 6,
                          textCapitalization: TextCapitalization.sentences,
                          style: const TextStyle(color: white, fontSize: 15),
                          onChanged: _handleQuickResponseInput,
                          decoration: InputDecoration(
                            hintText: _internalMode ? 'Mensaje interno…' : '',
                            hintStyle: const TextStyle(color: lightText),
                            // Los tres a mano: con sólo `border`, Flutter le
                            // pone el color del tema y el violeta no se vería.
                            border: _composerBorder(),
                            enabledBorder: _composerBorder(),
                            focusedBorder: _composerBorder(width: 1.5),
                            filled: true,
                            fillColor: _internalMode
                                ? teamViolet.withValues(alpha: 0.12)
                                : darkBg.withValues(alpha: 0.8),
                            contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                            prefixIcon: _teammates.isEmpty ? null : _internalToggle(),
                            prefixIconConstraints:
                                const BoxConstraints(minWidth: 40, minHeight: 40),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    // En modo interno no hay respuesta al cliente que sugerir.
                    if (!_internalMode)
                    _isGenerating
                        ? const SizedBox(width: 44, height: 44, child: Padding(padding: EdgeInsets.all(8), child: CircularProgressIndicator(strokeWidth: 2, valueColor: AlwaysStoppedAnimation<Color>(Color(0xFF06B6D4)))))
                        : Builder(
                            builder: (_) {
                              // Tri-estado del botón "Sugerir respuesta con IA":
                              //  1. Sin credenciales → gris, lleva a settings.
                              //  2. Credenciales + auto-responder ON → aqua sólido.
                              //  3. Credenciales + auto-responder OFF (copiloto) →
                              //     aqua atenuado para indicar "IA disponible pero
                              //     apagada, te sugiere sin enviar nada solo".
                              final hasCreds = widget.sessionAiHasCredentials;
                              final autoOn = widget.sessionAiEnabled;
                              final String tooltip;
                              final Color color;
                              final VoidCallback onPressed;
                              if (!hasCreds) {
                                tooltip = 'Configura el asistente IA primero';
                                color = const Color(0xFF9CA3AF).withValues(alpha: 0.4);
                                onPressed = _openSessionSettings;
                              } else if (autoOn) {
                                tooltip = 'Generar respuesta con IA · mantén pulsado para dar una instrucción';
                                color = const Color(0xFF06B6D4);
                                onPressed = () => _generateAIResponse();
                              } else {
                                tooltip = 'Sugerir respuesta con IA (asistente apagado) · mantén pulsado para dar una instrucción';
                                color = const Color(0xFF06B6D4).withValues(alpha: 0.6);
                                onPressed = () => _generateAIResponse();
                              }
                              // Con credenciales el long-press abre el cuadro de
                              // instrucción; sin ellas, igual que el tap, lleva a
                              // configurar el asistente.
                              //
                              // Ojo: NO usamos el `tooltip` del IconButton. En
                              // móvil ese tooltip se dispara con long-press y, al
                              // estar más adentro del árbol, gana la arena de
                              // gestos y roba nuestro long-press. Por eso el hint
                              // va en un Tooltip externo en modo `manual` (sigue
                              // apareciendo al pasar el mouse en web/desktop, pero
                              // no registra un recognizer de long-press que compita)
                              // y el long-press lo maneja el GestureDetector.
                              return Tooltip(
                                message: tooltip,
                                triggerMode: TooltipTriggerMode.manual,
                                child: GestureDetector(
                                  onLongPress: hasCreds
                                      ? _promptOperatorInstruction
                                      : _openSessionSettings,
                                  child: IconButton(
                                    icon: const Icon(Icons.auto_awesome, size: 20),
                                    color: color,
                                    onPressed: onPressed,
                                  ),
                                ),
                              );
                            },
                          ),
                    const SizedBox(width: 4),
                    Container(
                      decoration: BoxDecoration(
                        color: _internalMode ? teamViolet : primaryAqua,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: IconButton(
                        icon: _isSending ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2, valueColor: AlwaysStoppedAnimation<Color>(darkBg))) : const Icon(Icons.send_rounded, size: 20),
                        color: _internalMode ? white : darkBg,
                        tooltip: _internalMode ? 'Enviar al equipo' : null,
                        onPressed: _isSending
                            ? null
                            : (_internalMode ? _sendInternal : _sendMessage),
                      ),
                    ),
                  ],
                ),
                  ],
                );
              },
            ),
          ),
        ),
      ],
    );
  }
}

// Marca de cambio de número dentro de la conversación: la línea donde termina
// el historial del número anterior, o el aviso al pie de que lo que se envíe
// ahora sale del número nuevo.
class _NumberChangeMark extends StatelessWidget {
  final IconData icon;
  final String label;
  const _NumberChangeMark({required this.icon, required this.label});

  @override
  Widget build(BuildContext context) {
    // Gris como el separador de día: en el chat el ámbar ya dice "tu turno"
    // y "te respondieron mientras escribías".
    final line = Expanded(child: Divider(color: lightText.withValues(alpha: 0.25), height: 1));
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Row(
        children: [
          line,
          Flexible(
            flex: 4,
            child: Container(
              margin: const EdgeInsets.symmetric(horizontal: 8),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
              decoration: BoxDecoration(
                color: darkBg.withValues(alpha: 0.85),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: lightText.withValues(alpha: 0.3)),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(icon, size: 14, color: lightText),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      label,
                      textAlign: TextAlign.center,
                      style: const TextStyle(color: lightText, fontSize: 12, fontWeight: FontWeight.w600),
                    ),
                  ),
                ],
              ),
            ),
          ),
          line,
        ],
      ),
    );
  }
}

// Diálogo de confirmación de una respuesta rápida con adjunto, con el caption
// editable antes de enviar.
//
// Es uno solo para los tres tipos. Antes había dos clases idénticas salvo por
// el preview, así que sumar video habría sido la tercera copia del mismo
// TextField, los mismos botones y el mismo manejo del controller.
//
// Es StatefulWidget para que el controller se libere en dispose() de forma
// segura (sin "used after dispose" al cerrar el diálogo).
class _QuickResponseDialog extends StatefulWidget {
  final String title;
  final String caption;
  final QrAttachment attachment;
  final void Function(String editedCaption) onSend;

  const _QuickResponseDialog({
    required this.title,
    required this.caption,
    required this.attachment,
    required this.onSend,
  });

  @override
  State<_QuickResponseDialog> createState() => _QuickResponseDialogState();
}

class _QuickResponseDialogState extends State<_QuickResponseDialog> {
  late final TextEditingController _captionController;

  @override
  void initState() {
    super.initState();
    _captionController = TextEditingController(text: widget.caption);
  }

  @override
  void dispose() {
    _captionController.dispose();
    super.dispose();
  }

  // Imagen: se ve. Video y documento: ficha con el nombre del archivo, que es
  // lo único que tenemos sin bajar los bytes.
  Widget _preview() {
    final a = widget.attachment;
    if (a.kind == QrAttachKind.image) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: Image.network(
          a.url,
          height: 150,
          fit: BoxFit.cover,
          // Con mala red la foto tarda o no llega, pero enviarla no depende de
          // ella: el backend baja el archivo. Ni hueco que salta ni ícono roto.
          loadingBuilder: (_, child, progress) => progress == null
              ? child
              : Container(
                  height: 150,
                  width: double.infinity,
                  alignment: Alignment.center,
                  color: darkBg.withValues(alpha: 0.5),
                  child: const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2, color: primaryAqua),
                  ),
                ),
          errorBuilder: (_, _, _) =>
              _fileCard(Icons.image, 'Imagen', 'Imagen lista para enviar'),
        ),
      );
    }

    final isVideo = a.kind == QrAttachKind.video;
    return _fileCard(
      isVideo ? Icons.videocam_rounded : Icons.description,
      a.name.isNotEmpty ? a.name : (isVideo ? 'Video' : 'Documento'),
      isVideo ? 'Video listo para enviar' : 'Documento listo para enviar',
    );
  }

  Widget _fileCard(IconData icon, String name, String subtitle) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
      decoration: BoxDecoration(
        color: darkBg.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: primaryAqua.withValues(alpha: 0.2)),
      ),
      child: Column(
        children: [
          Icon(icon, size: 40, color: primaryAqua.withValues(alpha: 0.7)),
          const SizedBox(height: 12),
          Text(
            name,
            style: const TextStyle(color: white, fontWeight: FontWeight.w600, fontSize: 14),
            textAlign: TextAlign.center,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 4),
          Text(
            subtitle,
            style: TextStyle(color: lightText.withValues(alpha: 0.6), fontSize: 12),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: surfaceDark,
      // scrollable: con el teclado abierto en mobile el contenido (preview +
      // caption) se scrollea en vez de comprimirse, así el final del texto
      // largo siempre es alcanzable.
      scrollable: true,
      title: Text(widget.title, style: const TextStyle(color: white, fontWeight: FontWeight.w600)),
      content: SizedBox(
        width: double.maxFinite,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _preview(),
            const SizedBox(height: 16),
            TextField(
              controller: _captionController,
              // maxLines null: el campo crece con el texto y, junto con el
              // AlertDialog scrollable, el final siempre queda alcanzable
              // (sin conflicto entre scroll interno del campo y el del diálogo).
              minLines: 1,
              maxLines: null,
              keyboardType: TextInputType.multiline,
              textCapitalization: TextCapitalization.sentences,
              style: const TextStyle(color: white, fontSize: 13),
              decoration: InputDecoration(
                hintText: 'Añade un texto (opcional)',
                hintStyle: TextStyle(color: lightText.withValues(alpha: 0.5)),
                filled: true,
                fillColor: darkBg.withValues(alpha: 0.5),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide(color: primaryAqua.withValues(alpha: 0.2)),
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide(color: primaryAqua.withValues(alpha: 0.2)),
                ),
                contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text('Cancelar', style: TextStyle(color: lightText.withValues(alpha: 0.6))),
        ),
        ElevatedButton(
          style: ElevatedButton.styleFrom(backgroundColor: primaryAqua),
          onPressed: () {
            // Capturar el texto antes de cerrar (el controller se libera al pop)
            final edited = _captionController.text.trim();
            Navigator.pop(context);
            widget.onSend(edited);
          },
          child: const Text('Enviar', style: TextStyle(color: darkBg, fontWeight: FontWeight.w600)),
        ),
      ],
    );
  }
}

// Se interpone al enviar SÓLO cuando alguien respondió mientras escribías.
// "Revisar" tiene el foco: un Enter reflejo no debe mandar la segunda
// respuesta, que es justo lo que esta guarda existe para evitar.
class _CollisionDialog extends StatelessWidget {
  final ReplyCollision collision;

  const _CollisionDialog({required this.collision});

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: surfaceDark,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      title: Row(
        children: [
          const Icon(Icons.warning_amber_rounded, color: collisionAmber),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              collision.headline,
              style: const TextStyle(color: white, fontWeight: FontWeight.bold, fontSize: 18),
            ),
          ),
        ],
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Mientras escribías, se le envió al cliente:',
            style: TextStyle(color: lightText, fontSize: 14, height: 1.4),
          ),
          const SizedBox(height: 10),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
            decoration: BoxDecoration(
              color: darkBg.withValues(alpha: 0.6),
              borderRadius: BorderRadius.circular(8),
              border: const Border(left: BorderSide(color: collisionAmber, width: 3)),
            ),
            child: Text(
              collision.preview.isEmpty ? '(sin contenido)' : collision.preview,
              maxLines: 4,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: white, fontSize: 14, height: 1.4),
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          autofocus: true,
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Revisar', style: TextStyle(color: lightText)),
        ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text(
            'Enviar igual',
            style: TextStyle(color: collisionAmber, fontWeight: FontWeight.bold),
          ),
        ),
      ],
    );
  }
}

// Preview de un adjunto recién elegido (imagen / video / documento) con caption
// opcional, antes de subirlo. Devuelve el caption al enviar (pop con String) o
// null al cancelar. Trabaja con los bytes en memoria — sin red hasta confirmar.
class _AttachmentPreviewDialog extends StatefulWidget {
  final Uint8List bytes;
  final String fileName;
  final String kind; // image | video | document

  const _AttachmentPreviewDialog({
    required this.bytes,
    required this.fileName,
    required this.kind,
  });

  @override
  State<_AttachmentPreviewDialog> createState() => _AttachmentPreviewDialogState();
}

class _AttachmentPreviewDialogState extends State<_AttachmentPreviewDialog> {
  final TextEditingController _captionController = TextEditingController();

  @override
  void dispose() {
    _captionController.dispose();
    super.dispose();
  }

  String get _title => switch (widget.kind) {
        'image' => 'Enviar imagen',
        'video' => 'Enviar video',
        _ => 'Enviar documento',
      };

  String _humanSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(0)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  Widget _preview() {
    if (widget.kind == 'image') {
      return ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: Image.memory(widget.bytes, height: 160, fit: BoxFit.cover),
      );
    }
    // Video y documento: tarjeta con icono + nombre + tamaño (no decodificamos
    // el video acá; el render real lo hace la burbuja tras enviar).
    final icon = widget.kind == 'video'
        ? Icons.videocam_rounded
        : Icons.insert_drive_file_rounded;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: darkBg.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: primaryAqua.withValues(alpha: 0.2)),
      ),
      child: Row(
        children: [
          Icon(icon, color: primaryAqua, size: 32),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  widget.fileName,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: white, fontSize: 13, fontWeight: FontWeight.w500),
                ),
                const SizedBox(height: 2),
                Text(
                  _humanSize(widget.bytes.length),
                  style: TextStyle(color: lightText.withValues(alpha: 0.7), fontSize: 11),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: surfaceDark,
      // scrollable: con el teclado abierto en mobile el contenido (preview +
      // caption) se scrollea en vez de comprimirse, así el final del texto
      // largo siempre es alcanzable.
      scrollable: true,
      title: Text(_title, style: const TextStyle(color: white, fontWeight: FontWeight.w600)),
      content: SizedBox(
        width: double.maxFinite,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _preview(),
            const SizedBox(height: 16),
            TextField(
              controller: _captionController,
              // maxLines null: el campo crece con el texto y, junto con el
              // AlertDialog scrollable, el final siempre queda alcanzable
              // (sin conflicto entre scroll interno del campo y el del diálogo).
              minLines: 1,
              maxLines: null,
              keyboardType: TextInputType.multiline,
              textCapitalization: TextCapitalization.sentences,
              style: const TextStyle(color: white, fontSize: 13),
              decoration: InputDecoration(
                hintText: 'Añade un texto (opcional)',
                hintStyle: TextStyle(color: lightText.withValues(alpha: 0.5)),
                filled: true,
                fillColor: darkBg.withValues(alpha: 0.5),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide(color: primaryAqua.withValues(alpha: 0.2)),
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide(color: primaryAqua.withValues(alpha: 0.2)),
                ),
                contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text('Cancelar', style: TextStyle(color: lightText.withValues(alpha: 0.6))),
        ),
        ElevatedButton(
          style: ElevatedButton.styleFrom(backgroundColor: primaryAqua),
          onPressed: () => Navigator.pop(context, _captionController.text.trim()),
          child: const Text('Enviar', style: TextStyle(color: darkBg, fontWeight: FontWeight.w600)),
        ),
      ],
    );
  }
}

// Chip de la franja interna: un destinatario de "Avisar a" (seleccionable, con
// 👁 si está en este chat) o un atajo de frase (`subtle`).
class _InternalChip extends StatelessWidget {
  final String label;
  final bool selected;
  final bool inChat;
  final bool subtle;
  final VoidCallback onTap;

  const _InternalChip({
    required this.label,
    required this.selected,
    required this.onTap,
    this.inChat = false,
    this.subtle = false,
  });

  @override
  Widget build(BuildContext context) {
    final fg = selected ? white : teamViolet;
    return InkWell(
      // Sin foco propio: tocar un chip no debe sacar el foco del composer.
      canRequestFocus: false,
      borderRadius: BorderRadius.circular(14),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: selected ? teamViolet : Colors.transparent,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: teamViolet.withValues(alpha: selected ? 1 : (subtle ? 0.3 : 0.6)),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (selected) ...[
              const Icon(Icons.check, size: 12, color: white),
              const SizedBox(width: 4),
            ],
            Text(
              label,
              style: TextStyle(
                color: subtle ? lightText : fg,
                fontSize: 12,
                fontWeight: subtle ? FontWeight.w500 : FontWeight.w600,
              ),
            ),
            if (inChat) ...[
              const SizedBox(width: 4),
              Tooltip(
                message: 'Está en este chat',
                child: Icon(Icons.visibility, size: 11, color: fg),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
