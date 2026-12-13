import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'dart:ui';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter_slidable/flutter_slidable.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:crm_whatsapp/core.dart';
import 'package:crm_whatsapp/core/services/account_context_service.dart';
import 'package:crm_whatsapp/core/services/active_chat_tracker.dart';
import 'package:crm_whatsapp/core/services/ai_state_service.dart';
import 'package:crm_whatsapp/core/services/api_client.dart';
import 'package:crm_whatsapp/core/services/internal_messages_service.dart';
import 'package:crm_whatsapp/core/services/notification_service.dart';
import 'package:crm_whatsapp/core/services/presence_reporter.dart';
import 'package:crm_whatsapp/core/services/quick_responses_catalog.dart';
import 'package:crm_whatsapp/core/services/socket_service.dart';
import 'package:crm_whatsapp/core/services/storage_service.dart';
import 'package:crm_whatsapp/core/services/team_presence_service.dart';
import 'package:crm_whatsapp/core/services/user_prefs_service.dart';
import 'package:crm_whatsapp/core/utils/contact_photo.dart';
import 'package:crm_whatsapp/core/utils/hold_cache_until_server.dart';
import 'package:crm_whatsapp/core/utils/phone_input.dart';
import 'package:crm_whatsapp/core/utils/phone_search.dart';
import 'package:crm_whatsapp/core/utils/quick_responses_location.dart';
import 'package:crm_whatsapp/core/utils/session_phone.dart';
import 'package:crm_whatsapp/core/widgets/contact_avatar.dart';
import 'package:crm_whatsapp/core/widgets/layer_visibility.dart';
import 'package:crm_whatsapp/features/settings.dart';
import 'package:crm_whatsapp/features/accounts.dart';
import 'package:crm_whatsapp/features/accounts/session_switch.dart';
import 'package:crm_whatsapp/features/accounts/widgets/pending_chats_badge.dart';
import 'package:crm_whatsapp/features/followups/followup_campaigns_screen.dart';
import 'chat_filter.dart';
import 'customer_edits.dart';
import 'messages_view.dart';
import 'number_change_divider.dart';
import 'widgets/delivery_tick.dart';
import 'media_vault_screen.dart';
import 'sticky_day_header.dart' show calendarDaysAgo;
import 'system_back.dart';
import 'widgets/ai_state_indicator.dart';
import 'widgets/chat_header_title.dart';
import 'widgets/chat_nav_stepper.dart';
import 'widgets/inbox_view_dropdown.dart';
import 'widgets/message_search_results.dart';
import 'widgets/new_chat_sheet.dart';
import 'widgets/session_switcher.dart';
import 'widgets/team_inbox_panel.dart';
import 'widgets/team_presence_banner.dart';
import 'widgets/undo_snack_bar.dart';
import 'widgets/unread_badge.dart';
import 'widgets/label_chip.dart';
import 'widgets/labels_selector_sheet.dart';
import 'widgets/note_editor_dialog.dart';

/// La lista de chats de una sesión con su detalle. La crea SÓLO el
/// SessionDispatcher (main.dart), como pantalla raíz: cambiar de cuenta es
/// cambiar esta pantalla por la de otra sesión, nunca apilar una encima (ver
/// CLAUDE.md, "🔀 Cambiar de cuenta").
class ChatsScreen extends StatefulWidget {
  final String? sessionId;
  final String? sessionKey;
  final String accountId;

  /// Las sesiones que el usuario puede abrir, en vivo desde el dispatcher.
  /// Alimentan el título (nombre, número, estado) y el selector de cuenta.
  final List<SessionOption> sessions;

  /// Pide al dispatcher que muestre otra sesión.
  final ValueChanged<String> onSwitchSession;

  const ChatsScreen({
    this.sessionId,
    this.sessionKey,
    required this.accountId,
    this.sessions = const [],
    required this.onSwitchSession,
    super.key,
  });

  @override
  State<ChatsScreen> createState() => _ChatsScreenState();
}

class _ChatsScreenState extends State<ChatsScreen> {
  String? selectedChatPhone;

  // Esta sesión, en vivo desde el dispatcher. null sólo en la bienvenida.
  SessionOption? get _current {
    for (final s in widget.sessions) {
      if (s.id == widget.sessionId) return s;
    }
    return null;
  }

  // Dónde viven hoy las respuestas rápidas de esta línea: las suyas o el
  // catálogo que comparte con otras. Sale de la lista en vivo del dispatcher,
  // así que compartir o dejar de compartir mueve el "/" sin reabrir la sesión
  // (didUpdateWidget → retarget).
  QuickResponsesLocation get _quickResponsesLocation => QuickResponsesLocation.forSession(
        accountId: widget.accountId,
        sessionId: widget.sessionId!,
        catalogId: _current?.quickResponsesCatalogId,
      );

  List<QuickResponsesLine> get _quickResponsesLines => [
        for (final s in widget.sessions)
          QuickResponsesLine(id: s.id, name: s.name, catalogId: s.quickResponsesCatalogId),
      ];

  // Número que hoy usa la sesión (`phone_number`). Tras un cambio de número no
  // es `widget.sessionId`.
  String? get _sessionPhone => _current?.phone;
  // Para rotular "tu usuario en otro dispositivo" en la presencia del equipo.
  final String? _myUid = FirebaseAuth.instance.currentUser?.uid;
  // Salto a un mensaje concreto al abrir un chat desde el buscador. Lo consume
  // MessagesView (carga hasta él + scroll + resalte) y avisa con onJumpConsumed
  // para limpiarlo, de modo que volver a tocar el mismo resultado re-dispare.
  String? _jumpToMessageId;
  DateTime? _jumpToTimestamp;
  String searchQuery = '';
  // Búsqueda expandible: colapsada muestra solo el icono 🔍 junto al nombre de
  // la sesión; al expandir, el campo tapa nombre+número para escribir cómodo.
  bool _searchExpanded = false;
  // Vista principal (el desplegable): Todos / Pendientes / Listos. Abre en la
  // que el usuario dejó elegida, guardada en Firestore para todas sus
  // sesiones y dispositivos.
  InboxView _inboxView = inboxViewFromPref(UserPrefs().chatInboxView.value);
  // Chip activo (Seguimiento, Con notas o una etiqueta), que filtra DENTRO de
  // la vista; null = ninguno. Vista y chip se aplican en memoria sobre los
  // chats ya descargados, antes de la búsqueda — cero lecturas extra.
  ChatFilter? _chipFilter;
  // Etiqueta activa cuando `_chipFilter == ChatFilter.etiqueta`. Es el id del
  // doc en el catálogo; null en cualquier otro chip.
  String? _activeLabelId;
  // Contadores por filtro. Los chips viven en el AppBar (fuera del StreamBuilder
  // del body), así que el body los publica aquí y los chips se suscriben sin
  // rebuildar toda la pantalla.
  final ValueNotifier<({int unresponded, int notes, int followups})> _filterCounts =
      ValueNotifier((unresponded: 0, notes: 0, followups: 0));
  final TextEditingController searchController = TextEditingController();

  // La lista de chats de la sesión: una sola suscripción por pantalla (ver
  // _listenChats). null = el servidor todavía no confirmó la bandeja.
  final ValueNotifier<QuerySnapshot?> _chats = ValueNotifier(null);
  StreamSubscription? _chatsSubscription;

  // Respuestas rápidas de la sesión, en memoria y en vivo: el "/" del composer
  // filtra aquí sin esperar red. Vive aquí y no en MessagesView porque ésa se
  // recrea por chat. null sólo en la bienvenida.
  QuickResponsesCatalog? _quickResponses;
  // El chat abierto se queda con el atrás si tiene algo encima (el selector
  // "/"). Ver ChatBackHandler.
  final ChatBackHandler _chatBack = ChatBackHandler();

  StreamSubscription? _statusSubscription;
  StreamSubscription? _humanAttentionSubscription;
  StreamSubscription? _labelsSubscription;
  // Intención de deep-link compartida con SessionDispatcher. Esta pantalla solo
  // abre chats de SU sesión; el cambio de sesión lo orquesta el dispatcher.
  ValueNotifier<HumanAttentionPush?>? _pendingTap;

  // Cache del catálogo de etiquetas de la sesión actual. Se mantiene en
  // memoria para que cada `_ChatTile` resuelva sus chips sin abrir su propio
  // StreamBuilder (catálogo pequeño, lookups frecuentes).
  Map<String, ChatLabel> _labelsCatalog = const {};

  // Flash efímero "cancelado": cuando el usuario apaga la IA durante un ciclo
  // activo, marcamos este chat por ~3s para mostrar feedback en subtítulo+barra.
  // Pasados esos segundos volvemos al estado natural (sin etiquetas), porque
  // con la IA off en este chat ya no aplica "tu turno" — responde el humano.
  String? _cancelledChatPhone;
  Timer? _cancelledTimer;

  // Galería de medios como capa (no como ruta): así queda viva Offstage debajo
  // de un chat abierto desde ella, y el back regresa a la galería con su scroll
  // y filtros intactos — mismo patrón que la persistencia del buscador.
  bool _showMediaVault = false;

  // Campañas de seguimiento como capa, por lo mismo que la galería: "Ver
  // conversación" abre el chat encima y volver muestra la revisión tal como
  // estaba (pestaña, scroll, lo escrito), sin volver a leer Firestore.
  // Campañas → Revisar navega dentro de su propio Navigator. Está al frente
  // sólo sin chat abierto (ver _followupsInFront).
  bool _followupsOpen = false;
  final GlobalKey<NavigatorState> _followupsNav = GlobalKey();

  // Cola de navegación entre chats: una FOTO del orden filtrado, tomada al
  // abrir un chat desde la lista. NO es la lista viva, y esa es toda la idea:
  // contestar un chat lo manda al tope (`orderBy lastMessageTimestamp`) y en
  // "Pendientes" además lo saca del filtro, así que caminar la lista viva
  // perdería el lugar justo en la pasada de revisión donde más duele.
  // Congelada, ↑/↓ recorren la misma secuencia que veías al entrar — incluido
  // el chat que acabas de contestar, al que ↑ te devuelve aunque ya no figure.
  List<String> _navQueue = const [];
  int _navIndex = -1;

  // 🔒 Bandeja del equipo ("Para ti"). Sólo existe si hay con quién hablar:
  // en una cuenta sin miembros la pantalla queda exactamente como antes.
  bool _hasTeam = false;
  // chatId → internos sin ver para mí. Sale del mismo snapshot de la lista
  // (cero lecturas extra) y alimenta la barra, la bandeja y el ícono móvil.
  final ValueNotifier<Map<String, int>> _internalUnread = ValueNotifier(const {});
  // Barra desplegada en escritorio. Se recuerda por dispositivo.
  bool _inboxExpanded = true;
  static const _inboxExpandedPref = 'team_inbox_expanded';
  static const _inboxPanelWidth = 320.0;
  // Ancho que el detalle conserva con la bandeja desplegada al lado. Por
  // debajo, la bandeja flota encima en vez de aplastar el chat (su AppBar está
  // probado a 360 dp; esto deja margen).
  static const _minDetailWidth = 420.0;
  // Info del contacto en escritorio: panel a la derecha del chat (o encima de
  // él si no cabe al lado). Sigue al chat abierto. En móvil es una hoja.
  bool _contactInfoOpen = false;
  static const _contactPanelWidth = 360.0;
  // Uno por Scaffold: el de la lista (móvil) y el de escritorio (cuando la
  // bandeja no cabe al lado). Cada uno abre su propio panel flotante.
  final GlobalKey<ScaffoldState> _listScaffoldKey = GlobalKey();
  final GlobalKey<ScaffoldState> _desktopScaffoldKey = GlobalKey();
  // Chats cuyo badge interno se está limpiando (ver _clearInternalUnread).
  final Set<String> _clearingInternal = {};

  @override
  void initState() {
    super.initState();
    // Presencia del equipo: esta pantalla cuenta como "dónde estoy" mientras
    // esté en pantalla (ver build).
    PresenceReporter.instance.register(this);
    UserPrefs().chatInboxView.addListener(_onInboxViewPref);
    if (widget.sessionId != null && widget.sessionKey != null) {
      _setupSocketListeners();
      // Guardar esta sesión como la última activa
      StorageService().saveLastSessionId(widget.sessionId!);
    }
    if (widget.sessionId != null) {
      _listenChats();
      // Arranca ya, no al primer "/": así llega mientras el operador lee la
      // lista y el selector abre al instante.
      _quickResponses = QuickResponsesCatalog.at(_quickResponsesLocation)
        ..lines.value = _quickResponsesLines
        ..start();
      _subscribeToLabels();
      _loadTeamInbox();
    }

    // Cold-start: la app abrió por un tap a una notificación push.
    // Future-based: NotificationService completa el Future cuando terminó de
    // chequear getInitialMessage. Así no importa si esto resuelve antes o
    // después de que ChatsScreen se montó — la race condition desaparece.
    NotificationService().initialTapReady.then((push) {
      if (push != null) _handlePushTap(push);
    });

    // Tap a notif con app viva (background/foreground): intención compartida.
    // La leemos al montar (clave: si el dispatcher acaba de remontar esta
    // pantalla por un cambio de sesión, el valor ya está puesto y debemos
    // consumirlo aquí) y también escuchamos cambios en vivo.
    _pendingTap = NotificationService().pendingTap;
    _pendingTap!.addListener(_onPendingTap);
    if (_pendingTap!.value != null) _handlePushTap(_pendingTap!.value!);
  }

  // La vista guardada cambió desde otra pantalla (la raíz queda montada bajo
  // Mis Cuentas) o desde otro dispositivo: la seguimos. El cambio hecho aquí
  // mismo llega con la vista ya puesta y no hace nada. El chip no se toca.
  void _onInboxViewPref() {
    final view = inboxViewFromPref(UserPrefs().chatInboxView.value);
    if (!mounted || view == _inboxView) return;
    setState(() {
      _inboxView = view;
      _clearNavQueue();
    });
  }

  void _onPendingTap() {
    final push = _pendingTap?.value;
    if (push != null) _handlePushTap(push);
  }

  // Abre el chat indicado por el push. Validaciones:
  // - widget aún montado
  // - payload válido (accountId + chatId)
  // - existe sessionId actual (sin él, _buildMessageDetail renderiza vacío y
  //   el usuario vería pantalla en negro; mejor no navegar)
  // - el push apunta a ESTA sesión. Si apunta a otra, NO es nuestro trabajo:
  //   SessionDispatcher remonta la ChatsScreen de la sesión correcta y esa
  //   instancia entra aquí con la sesión ya coincidente. Por eso NO consumimos
  //   la intención cuando no es nuestra — la deja viva para esa otra pantalla.
  void _handlePushTap(HumanAttentionPush push) {
    if (!mounted) return;
    if (!push.isValid) return;
    if (widget.sessionId == null) return;
    if (push.sessionPhone.isNotEmpty &&
        push.sessionPhone != widget.sessionId) {
      return;
    }
    debugPrint('[ChatsScreen] Deep-link a chat ${push.chatId}');
    setState(() {
      selectedChatPhone = push.chatId;
      // Un push no define ninguna secuencia que recorrer: sin cola, sin flechas.
      _clearNavQueue();
    });
    // Consumimos la intención (si vino del notifier compartido) para que no se
    // re-dispare en rebuilds. El cold-start llega por initialTapReady, donde
    // pendingTap es null, así que el guard `== push` evita limpiar de más.
    if (_pendingTap?.value == push) _pendingTap!.value = null;
  }

  // La bandeja se pinta sólo con lo que confirma el servidor. El primer
  // snapshot del caché trae únicamente los chats que otro listener dejó ahí
  // (el badge de Mis Cuentas cachea los pendientes) y la lista aparecía un
  // instante con puros pendientes. Vive aquí y no en build: un `.snapshots()`
  // en build re-suscribe en cada setState (cada tecla del buscador) y en web
  // vuelve a empezar desde ese caché parcial.
  void _listenChats() {
    final query = FirebaseFirestore.instance
        .collection(accountsCollection)
        .doc(widget.accountId)
        .collection('whatsapp_sessions')
        .doc(widget.sessionId)
        .collection('chats')
        .orderBy('lastMessageTimestamp', descending: true);
    _chatsSubscription = holdCacheUntilServer<QuerySnapshot>(
      query.snapshots(includeMetadataChanges: true),
      isFromCache: (s) => s.metadata.isFromCache,
    ).listen(
      (snap) {
        if (mounted) _chats.value = snap;
      },
      onError: (Object e) =>
          debugPrint('[ChatsScreen] No se pudieron leer los chats: $e'),
    );
  }

  void _subscribeToLabels() {
    _labelsSubscription = FirebaseFirestore.instance
        .collection(accountsCollection)
        .doc(widget.accountId)
        .collection('whatsapp_sessions')
        .doc(widget.sessionId)
        .collection('labels')
        .snapshots()
        .listen((snap) {
      if (!mounted) return;
      setState(() {
        _labelsCatalog = {
          for (final d in snap.docs) d.id: ChatLabel.fromDoc(d),
        };
      });
    });
  }

  void _setupSocketListeners() {
    if (widget.sessionKey == null) return;
    
    // Escuchar el estado de la sesión
    _statusSubscription = SocketService().statusStream.listen((event) {
      if (event.sessionKey == widget.sessionKey) {
        if (event.status == 'logged_out' || event.status == 'disconnected') {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text('Sesión ${displayPhone(_sessionPhone ?? widget.sessionId ?? '')} desconectada'),
                backgroundColor: Colors.red,
              ),
            );
          }
        }
      }
    });

    // Escuchar alertas de atención humana
    _humanAttentionSubscription = SocketService().humanAttentionStream.listen((data) {
      if (data['sessionKey'] == widget.sessionKey) {
        debugPrint('[ChatsScreen] Atención humana requerida para: ${data['contactPhone']}');
      }
    });
  }

  @override
  void didUpdateWidget(covariant ChatsScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    // La lista del dispatcher cambió: si esta línea empezó o dejó de compartir
    // sus respuestas rápidas, el catálogo se muda solo. Sin la línea en la
    // lista (un instante, mientras el dispatcher cambia de cuenta) no se toca:
    // sin su doc no se sabe dónde viven, y mudarse a la colección propia
    // mostraría una lista vacía.
    final catalog = _quickResponses;
    if (catalog != null && widget.sessionId != null && _current != null) {
      catalog.retarget(_quickResponsesLocation);
      final lines = _quickResponsesLines;
      if (!listEquals(catalog.lines.value, lines)) catalog.lines.value = lines;
    }
  }

  @override
  void dispose() {
    searchController.dispose();
    _chatsSubscription?.cancel();
    _chats.dispose();
    _quickResponses?.dispose();
    _statusSubscription?.cancel();
    _humanAttentionSubscription?.cancel();
    _labelsSubscription?.cancel();
    _pendingTap?.removeListener(_onPendingTap);
    UserPrefs().chatInboxView.removeListener(_onInboxViewPref);
    _cancelledTimer?.cancel();
    _filterCounts.dispose();
    _internalUnread.dispose();
    PresenceReporter.instance.unregister(this);
    // Sólo si el rastreador es nuestro: al cambiar de sesión, SessionDispatcher
    // desmonta esta pantalla DESPUÉS de que la nueva ya reportó su chat.
    ActiveChatTracker.instance.clearIfSession(widget.sessionId);
    super.dispose();
  }

  // Marca este chat como "recién cancelado" durante ~3s. Reinicia el timer si
  // se apaga repetidamente, así no se acumulan ventanas zombies.
  void _markChatCancelled(String chatPhone) {
    _cancelledTimer?.cancel();
    setState(() => _cancelledChatPhone = chatPhone);
    _cancelledTimer = Timer(const Duration(seconds: 3), () {
      if (mounted) {
        setState(() => _cancelledChatPhone = null);
      }
    });
  }

  // 📌 Ethereal Bubble Notification with face_retouching_natural icon
  void _showEtherealToast(bool success, String message, {bool isActivating = true}) {
    final overlayState = Overlay.of(context);
    late OverlayEntry overlayEntry;

    // Determine colors based on explicit isActivating parameter (not message content)
    final primaryColor = isActivating ? const Color(0xFF10B981) : const Color(0xFF9CA3AF);

    overlayEntry = OverlayEntry(
      builder: (context) => Center(
        child: TweenAnimationBuilder<double>(
          tween: Tween(begin: 0, end: 1),
          duration: const Duration(milliseconds: 400),
          builder: (context, value, child) {
            return Opacity(
              opacity: value,
              child: Transform.scale(
                scale: 0.8 + (value * 0.2),
                child: child,
              ),
            );
          },
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 36, vertical: 28),
            decoration: BoxDecoration(
              color: primaryColor.withValues(alpha: 0.12),
              border: Border.all(
                color: primaryColor.withValues(alpha: 0.25),
                width: 1.5,
              ),
              borderRadius: BorderRadius.circular(32),
              boxShadow: [
                BoxShadow(
                  color: primaryColor.withValues(alpha: 0.15),
                  blurRadius: 24,
                  spreadRadius: 4,
                ),
              ],
            ),
            clipBehavior: Clip.antiAlias,
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 16, sigmaY: 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                    // Icon with dynamic indicator
                    Stack(
                      alignment: Alignment.center,
                      children: [
                        Icon(
                          Icons.face_retouching_natural,
                          size: 48,
                          color: primaryColor.withValues(alpha: 0.7),
                        ),
                        // Dynamic check/indicator
                        Positioned(
                          bottom: -4,
                          right: -4,
                          child: Container(
                            padding: const EdgeInsets.all(4),
                            decoration: BoxDecoration(
                              color: isActivating ? const Color(0xFF10B981) : const Color(0xFF9CA3AF),
                              shape: BoxShape.circle,
                              boxShadow: [
                                BoxShadow(
                                  color: (isActivating ? const Color(0xFF10B981) : const Color(0xFF9CA3AF))
                                      .withValues(alpha: 0.3),
                                  blurRadius: 8,
                                  spreadRadius: 1,
                                ),
                              ],
                            ),
                            child: Icon(
                              isActivating ? Icons.check : Icons.close,
                              size: 16,
                              color: Colors.white,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Text(
                      message,
                      textAlign: TextAlign.center,
                      softWrap: true,
                      style: TextStyle(
                        color: primaryColor,
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                        letterSpacing: 0.3,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
    );

    overlayState.insert(overlayEntry);

    Future.delayed(const Duration(seconds: 2), () {
      if (mounted) {
        overlayEntry.remove();
      }
    });
  }

  // "Nuevo chat": escribirle a un número que nunca nos escribió.
  //
  // El sheet devuelve el chatId YA VERIFICADO contra WhatsApp (ver
  // /resolve-contact en el backend), así que aquí sólo abrimos. No creamos
  // ningún doc: el chat existe en Firestore recién cuando el operador manda
  // el primer mensaje y su eco vuelve por messages.upsert. Si se arrepiente y
  // no escribe nada, no queda basura en la lista.
  Future<void> _openNewChat() async {
    if (widget.sessionId == null || widget.sessionKey == null) return;
    final target = await showModalBottomSheet<NewChatTarget>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => NewChatSheet(
        accountId: widget.accountId,
        sessionId: widget.sessionId!,
        sessionKey: widget.sessionKey,
        sessionPhone: _sessionPhone,
      ),
    );
    if (target == null || !mounted) return;

    setState(() {
      selectedChatPhone = target.chatId;
      // Un chat recién abierto no pertenece a ninguna secuencia de revisión.
      _clearNavQueue();
      // Salir de la búsqueda: el chat que se abre casi nunca es uno de los
      // resultados que quedaron en pantalla.
      if (_searchExpanded) {
        _searchExpanded = false;
        searchController.clear();
        searchQuery = '';
      }
    });

    // Tecleó a alguien que ya le había escrito: avisamos para que el historial
    // que aparece no lo tome por sorpresa.
    if (target.hasHistory) {
      final who = (target.contactName ?? '').trim();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(who.isEmpty
              ? 'Ya tenías una conversación con este número'
              : 'Ya tenías una conversación con $who'),
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  // Abre la galería de medios de la sesión actual. En vez de empujar una ruta,
  // levantamos una capa dentro de esta pantalla (ver build): así, al saltar a un
  // chat desde la galería, ésta sobrevive Offstage y el back vuelve a ella.
  void _openMediaVault() {
    if (widget.sessionId == null) return;
    setState(() => _showMediaVault = true);
  }

  // "Ver en chat" desde la galería. Móvil: dejamos la galería viva (Offstage)
  // debajo del chat para volver a ella con el back. Desktop: la cerramos y el
  // chat aparece en el split view (comportamiento previo de la ruta).
  void _onMediaJumpToChat(String chatId) {
    if (!mounted) return;
    // La galería sobrevive montada al saltar; soltamos el foco de su buscador
    // para que su teclado no quede sobre el detalle del chat.
    FocusScope.of(context).unfocus();
    final isMobile = MediaQuery.of(context).size.width < 600;
    setState(() {
      selectedChatPhone = chatId;
      // Saltar desde la galería no es recorrer la lista: sin cola, sin flechas.
      _clearNavQueue();
      if (!isMobile) _showMediaVault = false;
    });
  }

  // La cola sólo vale si su cursor apunta al chat que está abierto. Toda
  // apertura fuera de la lista (push, galería, búsqueda de mensajes, chat
  // nuevo) la limpia, así que este guard es la última red contra un contador
  // que mienta.
  bool get _hasNavQueue =>
      _navQueue.length > 1 &&
      _navIndex >= 0 &&
      _navIndex < _navQueue.length &&
      _navQueue[_navIndex] == selectedChatPhone;

  void _clearNavQueue() {
    _navQueue = const [];
    _navIndex = -1;
  }

  // El salto a un mensaje concreto pertenece al chat del que salió: si no se
  // limpia al cambiar de chat, MessagesView intentaría anclar en un id que no
  // vive en esta conversación.
  void _clearJumpTarget() {
    _jumpToMessageId = null;
    _jumpToTimestamp = null;
  }

  // ─── Bandeja del equipo ────────────────────────────────────────────────

  Future<void> _loadTeamInbox() async {
    final team = await InternalMessagesService()
        .teammates(widget.accountId, widget.sessionId!);
    var expanded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      expanded = prefs.getBool(_inboxExpandedPref) ?? true;
    } catch (_) {/* sin storage: queda desplegada */}
    if (!mounted) return;
    setState(() {
      _hasTeam = team.isNotEmpty && _myUid != null;
      _inboxExpanded = expanded;
    });
  }

  void _setInboxExpanded(bool expanded) {
    setState(() => _inboxExpanded = expanded);
    SharedPreferences.getInstance()
        .then((prefs) => prefs.setBool(_inboxExpandedPref, expanded))
        .catchError((_) => false);
  }

  int _internalUnreadIn(Map<String, dynamic>? chatData) {
    final map = chatData?['internal_unread'];
    if (map is! Map || _myUid == null) return 0;
    return (map[_myUid] as num?)?.toInt() ?? 0;
  }

  // Tener el chat abierto = haber visto sus internos: el badge violeta se
  // apaga solo. Lo dispara el stream del chat abierto y no `_openChatFromList`,
  // así cubre todas las formas de entrar (lista, push, flechas, buscador,
  // bandeja) y también el interno que llega mientras ya lo estás mirando.
  void _clearInternalUnread(String chatId) {
    final uid = _myUid;
    if (uid == null || !_clearingInternal.add(chatId)) return;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      try {
        await FirebaseFirestore.instance
            .collection(accountsCollection)
            .doc(widget.accountId)
            .collection('whatsapp_sessions')
            .doc(widget.sessionId)
            .collection('chats')
            .doc(chatId)
            .update({
              FieldPath(['internal_unread', uid]): FieldValue.delete(),
              // Cuándo los vi. Si el autor borra uno, el backend sólo me
              // descuenta el badge si llegó después de esto: si no, se comería
              // el de un interno más nuevo (ver unreadAfterDelete).
              FieldPath(['internal_seen_at', uid]): FieldValue.serverTimestamp(),
            });
      } catch (e) {
        debugPrint('[Interno] No se pudo limpiar el badge de $chatId: $e');
      } finally {
        _clearingInternal.remove(chatId);
      }
    });
  }

  // Desde la bandeja o desde la revisión de seguimiento: abrir el chat del que
  // te hablan. No es una posición en una secuencia, así que sin flechas (igual
  // que abrir por push). La revisión queda viva debajo.
  void _openChatFromInbox(String chatId) {
    _listScaffoldKey.currentState?.closeEndDrawer();
    _desktopScaffoldKey.currentState?.closeEndDrawer();
    setState(() {
      selectedChatPhone = chatId;
      _clearNavQueue();
      _clearJumpTarget();
    });
  }

  Widget _teamInboxPanel({required VoidCallback onClose, required IconData closeIcon}) {
    return TeamInboxPanel(
      accountId: widget.accountId,
      sessionId: widget.sessionId!,
      myUid: _myUid!,
      unreadByChat: _internalUnread,
      onOpenChat: _openChatFromInbox,
      onClose: onClose,
      closeIcon: closeIcon,
    );
  }

  // Panel flotante que entra desde la derecha: siempre en móvil, y en
  // escritorio cuando la bandeja no cabe al lado del chat.
  Widget _teamInboxDrawer(GlobalKey<ScaffoldState> key) {
    return Drawer(
      width: _inboxPanelWidth,
      backgroundColor: surfaceDark,
      child: SafeArea(
        child: _teamInboxPanel(
          onClose: () => key.currentState?.closeEndDrawer(),
          closeIcon: Icons.close,
        ),
      ),
    );
  }

  // Escritorio: desplegada al lado si el chat conserva su ancho; si no, la
  // franja plegada abre el panel flotante.
  // `reserved`: lo que ya ocupa el panel de info del contacto al lado.
  Widget _buildTeamInboxSide(double screenWidth, {double reserved = 0}) {
    final fits =
        screenWidth - 400 - reserved - _inboxPanelWidth >= _minDetailWidth;
    if (_inboxExpanded && fits) {
      return SizedBox(
        width: _inboxPanelWidth,
        child: _teamInboxPanel(
          onClose: () => _setInboxExpanded(false),
          closeIcon: Icons.chevron_right,
        ),
      );
    }
    return TeamInboxRail(
      unreadByChat: _internalUnread,
      onExpand: fits
          ? () => _setInboxExpanded(true)
          : () => _desktopScaffoldKey.currentState?.openEndDrawer(),
    );
  }

  // Móvil: el ícono de la lista con el contador; abre el panel flotante.
  Widget _teamInboxButton() {
    return ValueListenableBuilder<Map<String, int>>(
      valueListenable: _internalUnread,
      builder: (context, unread, _) {
        final total = unread.values.fold(0, (a, b) => a + b);
        return IconButton(
          tooltip: 'Mensajes del equipo para ti',
          onPressed: () => _listScaffoldKey.currentState?.openEndDrawer(),
          icon: Badge(
            isLabelVisible: total > 0,
            backgroundColor: teamViolet,
            label: Text('$total'),
            child: Icon(
              Icons.forum_outlined,
              size: 20,
              color: total > 0 ? teamViolet : null,
            ),
          ),
        );
      },
    );
  }

  // Campañas de seguimiento. El owner las lanza; cualquiera con acceso a la
  // sesión revisa. El contador es el mismo del chip "Seguimiento" (chats con
  // una propuesta por revisar), que la lista ya cuenta: cero lecturas extra.
  // Para un miembro sólo aparece cuando hay algo que revisar.
  Widget _campaignsButton() {
    return ValueListenableBuilder<({int unresponded, int notes, int followups})>(
      valueListenable: _filterCounts,
      builder: (context, counts, _) {
        final owner = AccountContextService().isOwner;
        if (!owner && counts.followups == 0) return const SizedBox.shrink();
        return IconButton(
          tooltip: 'Campañas de seguimiento',
          onPressed: _openCampaigns,
          icon: Badge(
            isLabelVisible: counts.followups > 0,
            backgroundColor: primaryAqua,
            textColor: darkBg,
            label: Text('${counts.followups}'),
            child: Icon(
              Icons.campaign_outlined,
              size: 20,
              color: counts.followups > 0 ? primaryAqua : null,
            ),
          ),
        );
      },
    );
  }

  // La revisión está al frente si está abierta y no hay chat encima. No hay
  // un flag de "tapada": cualquier forma de abrir un chat (Ver conversación,
  // push, bandeja, lista, buscador, galería) la tapa sola, así que un chat no
  // puede quedar abierto invisible debajo de ella. Cerrar el chat la destapa.
  bool get _followupsInFront => _followupsOpen && selectedChatPhone == null;

  // Abre la revisión, o la vuelve a mostrar donde se quedó si estaba detrás de
  // un chat (escritorio: el megáfono sigue a la vista). Cierra el chat abierto
  // porque la revisión sólo está al frente sin chat; en móvil el megáfono ya
  // sólo se ve sin chat.
  void _openCampaigns() {
    setState(() {
      _followupsOpen = true;
      selectedChatPhone = null;
      _clearNavQueue();
      _clearJumpTarget();
    });
  }

  void _closeFollowups() => setState(() => _followupsOpen = false);

  // La flecha del chat y el atrás del sistema. Lo que estuviera debajo (la
  // lista, la galería en móvil, la revisión) reaparece tal como estaba.
  void _closeChat() => setState(() => selectedChatPhone = null);

  // La primera ruta del Navigator anidado (Campañas). Las de adentro las abre
  // ella misma con Navigator.of(context), que resuelve al anidado.
  Widget _buildFollowupsLayer() {
    return Navigator(
      key: _followupsNav,
      onGenerateRoute: (_) => MaterialPageRoute(
        builder: (_) => FollowupCampaignsScreen(
          accountId: widget.accountId,
          sessionId: widget.sessionId!,
          sessionName: _current?.name ?? displayPhone(widget.sessionId!),
          isOwner: AccountContextService().isOwner,
          // Ver conversación: el chat se abre encima, sin flechas (no es una
          // posición dentro de la lista), igual que desde la bandeja.
          onOpenChat: _openChatFromInbox,
          onClose: _closeFollowups,
        ),
      ),
    );
  }

  BackStep _backStep() => systemBackStep(
        isMobile: MediaQuery.of(context).size.width < 600,
        chatOpen: selectedChatPhone != null,
        vaultOpen: _showMediaVault,
        followupsOpen: _followupsOpen,
      );

  // Atrás del sistema (Android, navegador). Un solo PopScope para toda la
  // pantalla: Flutter llama al onPopInvoked de TODOS los de la ruta, y uno por
  // capa haría dos cosas con un solo atrás.
  Future<void> _systemBack() async {
    switch (_backStep()) {
      case BackStep.closeVault:
        setState(() => _showMediaVault = false);
      case BackStep.closeChat:
        // Primero lo que el chat tenga abierto encima (el selector "/").
        if (_chatBack.handle()) return;
        _closeChat();
      case BackStep.followupsBack:
        // Revisar → Campañas. En Campañas (primera ruta) no hay a dónde
        // volver dentro de la capa: se cierra.
        final popped = await _followupsNav.currentState?.maybePop() ?? false;
        if (!popped && mounted) _closeFollowups();
      case BackStep.leave:
        break;
    }
  }

  // Abre un chat desde la lista y congela el orden visible como cola. `order`
  // ya viene con filtro rápido + búsqueda aplicados, así que la secuencia es
  // exactamente la que el operador tenía en pantalla.
  void _openChatFromList(String phoneNumber, List<String> order) {
    // La lista sobrevive Offstage al abrir el chat; si el campo de búsqueda
    // estaba enfocado, su teclado quedaría montado sobre el detalle.
    FocusScope.of(context).unfocus();
    setState(() {
      selectedChatPhone = phoneNumber;
      _navQueue = order;
      _navIndex = order.indexOf(phoneNumber);
      _clearJumpTarget();
    });
  }

  // Salta `delta` posiciones dentro de la cola: +1 baja en la lista (más
  // antiguo), -1 sube (más reciente).
  void _stepChat(int delta) {
    if (!_hasNavQueue) return;
    final next = _navIndex + delta;
    if (next < 0 || next >= _navQueue.length) return;
    HapticFeedback.selectionClick();
    setState(() {
      _navIndex = next;
      selectedChatPhone = _navQueue[next];
      _clearJumpTarget();
    });
  }

  // Cambiar de vista o de chip a mano invalida la cola: la secuencia que
  // recorrías ya no es la que está en pantalla. Las flechas desaparecen hasta
  // que abras un chat desde la lista nueva.

  // La vista además queda como la que verás al volver a entrar (en cualquier
  // sesión y dispositivo). Elegir una sale de Seguimiento: ahí la vista no
  // aplica, y quien la elige quiere verla.
  void _setInboxView(InboxView view) {
    setState(() {
      _inboxView = view;
      if (_chipFilter == ChatFilter.seguimiento) _chipFilter = null;
      _clearNavQueue();
    });
    UserPrefs().setChatInboxView(inboxViewPref(view));
  }

  // Tocar el chip activo lo apaga y deja sólo la vista (ya no hay chip
  // "Todos" al cual volver). Los chips no se recuerdan: son consultas del
  // momento, y una etiqueta es de una sesión.
  void _toggleChip(ChatFilter chip, {String? labelId}) {
    final isActive = _chipFilter == chip && _activeLabelId == labelId;
    setState(() {
      _chipFilter = isActive ? null : chip;
      _activeLabelId = isActive ? null : labelId;
      _clearNavQueue();
    });
  }

  @override
  Widget build(BuildContext context) {
    final isMobile = MediaQuery.of(context).size.width < 600;

    // ¿Esta pantalla es la que se ve? Al cambiar de cuenta, el dispatcher monta
    // la ChatsScreen nueva antes de desmontar la vieja; y bajo Mis Cuentas esta
    // sigue rebuildeando. TickerMode se apaga bajo una ruta opaca y sigue
    // encendido bajo diálogos, hojas y visores de fotos. Leerlo aquí crea la
    // dependencia: al taparse o destaparse, la pantalla se rebuildea y vuelve
    // a reportar.
    final onScreen = TickerMode.valuesOf(context).enabled;

    // Reportamos al rastreador qué chat está abierto, para que el banner de
    // push se suprima si llega un aviso del chat que ya estás viendo. Es un
    // contenedor de valores sin listeners → no provoca rebuilds.
    if (onScreen) {
      ActiveChatTracker.instance.update(
        sessionPhone: widget.sessionId,
        chatId: selectedChatPhone,
      );
    }

    // Presencia del equipo. En desktop la galería de medios tapa el detalle
    // sin ser una ruta: mientras está abierta no estás "en" ese chat. Seguro
    // desde build: sólo compara y agenda el envío.
    PresenceReporter.instance.report(
      this,
      sessionPhone: widget.sessionId,
      chatId: (_showMediaVault && !isMobile) ? null : selectedChatPhone,
      onScreen: onScreen,
    );

    // Info del contacto en escritorio: al lado del chat si éste conserva su
    // ancho (contando la franja de la bandeja); si no, encima del detalle.
    final screenWidth = MediaQuery.of(context).size.width;
    final showContact =
        !isMobile && _contactInfoOpen && selectedChatPhone != null;
    final contactBeside = showContact &&
        screenWidth - 400 - _contactPanelWidth - (_hasTeam ? 48 : 0) >=
            _minDetailWidth;

    final Widget content = isMobile
        // Mantenemos la lista SIEMPRE montada (Offstage cuando hay un chat
        // abierto) en vez de reemplazarla por el detalle. Así el journey
        // búsqueda→chat→back es instantáneo: al volver, MessageSearchResults
        // conserva sus hits (cero re-lecturas, sin spinner) y la lista su scroll.
        // El detalle se dibuja encima solo cuando hace falta, así MessagesView
        // (pesada) no se construye mientras estás en la lista.
        ? Stack(
            children: [
              Offstage(
                offstage: selectedChatPhone != null,
                child: _buildChatsList(),
              ),
              if (selectedChatPhone != null) _buildMessageDetail(),
            ],
          )
        : Scaffold(
            key: _desktopScaffoldKey,
            endDrawer: _hasTeam ? _teamInboxDrawer(_desktopScaffoldKey) : null,
            body: Row(
              children: [
                SizedBox(width: 400, child: _buildChatsList()),
                Expanded(
                  child: selectedChatPhone != null
                      // La galería (a pantalla completa) y la info del
                      // contacto cuando no cabe al lado tapan el detalle sin
                      // ser ruta: con ellas encima las flechas cambiarían de
                      // chat a ciegas. El detalle sigue montado debajo para no
                      // perder el borrador.
                      ? Stack(
                          fit: StackFit.expand,
                          children: [
                            _buildMessageDetail(
                              shortcutsEnabled: !_showMediaVault &&
                                  !(showContact && !contactBeside),
                            ),
                            if (showContact && !contactBeside)
                              Positioned.fill(child: _contactInfoSide()),
                          ],
                        )
                      : Container(
                          color: darkBg,
                          child: const Center(
                            child: Text(
                              'Selecciona un chat para empezar',
                              style: TextStyle(
                                fontSize: 18,
                                color: lightText,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          ),
                        ),
                ),
                if (contactBeside)
                  SizedBox(
                    width: _contactPanelWidth,
                    child: _contactInfoSide(),
                  ),
                if (_hasTeam)
                  _buildTeamInboxSide(
                    screenWidth,
                    reserved: contactBeside ? _contactPanelWidth : 0,
                  ),
              ],
            ),
          );

    // Las capas van en un Stack de estructura fija: poner y quitar el Stack
    // según haya capas recreaba la lista (y perdía su scroll) en móvil al
    // abrir la galería. Orden = qué tapa a qué; systemBackStep lo sigue.
    return PopScope(
      canPop: _backStep() == BackStep.leave,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _systemBack();
      },
      child: Stack(
        fit: StackFit.expand,
        children: [
          LayerVisibility(visible: !_followupsInFront, child: content),
          // Revisión de seguimiento: viva debajo del chat abierto desde ella
          // (ver _followupsInFront).
          if (_followupsOpen)
            LayerVisibility(
              key: const ValueKey('followups'),
              visible: _followupsInFront,
              child: _buildFollowupsLayer(),
            ),
          // Galería de medios, arriba de todo. En móvil queda viva Offstage
          // cuando hay un chat abierto desde ella, para que el back regrese a
          // la galería con su estado intacto (mismo patrón que el buscador).
          // En desktop se muestra full-screen y se cierra al saltar a un chat
          // (ver _onMediaJumpToChat).
          if (_showMediaVault)
            Offstage(
              key: const ValueKey('media_vault'),
              offstage: isMobile && selectedChatPhone != null,
              child: MediaVaultScreen(
                accountId: widget.accountId,
                sessionId: widget.sessionId!,
                sessionAlias: _current?.name ?? widget.sessionId!,
                onClose: () => setState(() => _showMediaVault = false),
                onJumpToChat: _onMediaJumpToChat,
              ),
            ),
        ],
      ),
    );
  }

  // Mis Cuentas: vincular números, miembros, llaves de API y cerrar sesión.
  // Tocar una tarjeta ahí cambia de cuenta por el mismo camino que el selector
  // del título (el dispatcher cierra Mis Cuentas).
  void _openAccounts() {
    Navigator.push(
      context,
      PageRouteBuilder(
        pageBuilder: (context, animation, secondaryAnimation) => AccountsScreen(
          accountId: widget.accountId,
          onOpenSession: widget.onSwitchSession,
        ),
        transitionsBuilder: (context, animation, secondaryAnimation, child) {
          return FadeTransition(
            opacity: animation,
            child: ScaleTransition(
              scale: Tween<double>(begin: 0.98, end: 1.0).animate(
                CurvedAnimation(parent: animation, curve: Curves.easeOutCubic),
              ),
              child: child,
            ),
          );
        },
        transitionDuration: const Duration(milliseconds: 400),
      ),
    );
  }

  Widget _buildChatsList() {
    if (widget.sessionId == null) {
      return Scaffold(
        appBar: AppBar(
          title: const Text('WhatHero', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 24, color: white)),
          elevation: 0,
        ),
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24.0),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  Icons.smartphone,
                  size: 64,
                  color: primaryAqua.withValues(alpha: 0.5),
                ),
                const SizedBox(height: 24),
                const Text(
                  'Bienvenido a WhatHero',
                  style: TextStyle(
                    fontSize: 22,
                    fontWeight: FontWeight.bold,
                    color: white,
                  ),
                ),
                const SizedBox(height: 12),
                const Text(
                  'Para comenzar a gestionar tus chats, vincula una cuenta de WhatsApp.',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 16,
                    color: lightText,
                  ),
                ),
                const SizedBox(height: 32),
                ElevatedButton.icon(
                  onPressed: _openAccounts,
                  icon: const Icon(Icons.manage_accounts_outlined),
                  label: const Text('Gestionar Cuentas'),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: primaryAqua,
                    foregroundColor: darkBg,
                    padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 16),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    final isMobile = MediaQuery.of(context).size.width < 600;
    return Scaffold(
      key: _listScaffoldKey,
      // En escritorio la bandeja vive a la derecha de la pantalla, no dentro
      // de los 400 px de la lista.
      endDrawer: (isMobile && _hasTeam) ? _teamInboxDrawer(_listScaffoldKey) : null,
      // Sólo con el ícono: arrastrar desde el borde derecho le robaría el gesto
      // al deslizamiento "Listo / Pendiente" de cada chat.
      endDrawerEnableOpenDragGesture: false,
      appBar: AppBar(
        // Sin ícono de Mis Cuentas a la izquierda: se llega desde el menú del
        // título ("Gestionar cuentas"), que existe aunque haya una sola sesión.
        // Nombre, número y estado salen de la lista en vivo del dispatcher:
        // sin un stream propio del doc de sesión.
        title: _searchExpanded
            ? _buildSearchField()
            : SessionSwitcher(
                current: _current ??
                    SessionOption(id: widget.sessionId!, name: displayPhone(widget.sessionId!), phone: widget.sessionId!),
                sessions: widget.sessions,
                onSelected: widget.onSwitchSession,
                onManage: _openAccounts,
                pendingBadge: (id) => PendingChatsBadge(
                  accountId: widget.accountId,
                  sessionId: id,
                  borderColor: surfaceDark,
                ),
              ),
        elevation: 0,
        // Expandido: solo la ✕ para cerrar (máximo ancho al campo). Colapsado:
        // 🔍 junto al nombre + galería y respuestas rápidas.
        actions: _searchExpanded
            ? [
                IconButton(
                  icon: const Icon(Icons.close, size: 20),
                  tooltip: 'Cerrar búsqueda',
                  onPressed: _toggleSearch,
                ),
              ]
            : [
                if (isMobile && _hasTeam) _teamInboxButton(),
                _campaignsButton(),
                IconButton(
                  icon: const Icon(Icons.search, size: 20),
                  tooltip: 'Buscar contacto o mensaje',
                  onPressed: _toggleSearch,
                ),
                // La galería de medios ya no vive aquí: al abrir la búsqueda
                // surge como atajo dentro del cuerpo (estilo WhatsApp), así
                // este slot del AppBar queda libre. Ver _buildMediaGalleryEntry.
                IconButton(
                  icon: const Icon(Icons.flash_on, size: 20),
                  tooltip: 'Respuestas rápidas',
                  onPressed: () => openQuickResponsesEditor(
                    context,
                    accountId: widget.accountId,
                    sessionId: widget.sessionId!,
                    catalog: _quickResponses!,
                  ),
                ),
              ],
        bottom: PreferredSize(
          // Solo la fila de chips: la búsqueda ahora vive en el AppBar.
          preferredSize: const Size.fromHeight(48),
          child: Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: _buildFilterChips(),
          ),
        ),
      ),
      // Entrada a "Nuevo chat": escribirle a alguien que nunca escribió. Va
      // como FAB porque es el gesto que el usuario ya tiene aprendido de
      // WhatsApp. Requiere sessionKey: sin sesión conectada no hay a quién
      // preguntarle si el número existe.
      floatingActionButton: widget.sessionKey == null
          ? null
          : FloatingActionButton(
              onPressed: _openNewChat,
              backgroundColor: primaryAqua,
              foregroundColor: darkBg,
              tooltip: 'Nuevo chat',
              child: const Icon(Icons.add_comment_outlined),
            ),
      // ValueListenableBuilder y no un StreamBuilder sobre un stream guardado:
      // esta lista se monta en dos ramas (móvil / escritorio) y al cruzar los
      // 600 px se monta de nuevo. El notifier le da el último valor al
      // instante; un stream no se puede escuchar dos veces.
      body: ValueListenableBuilder<QuerySnapshot?>(
        valueListenable: _chats,
        builder: (context, chatsSnapshot, _) {
          if (chatsSnapshot == null) {
            return const Center(child: CircularProgressIndicator());
          }

          final allChats = chatsSnapshot.docs;

          // Publicamos los totales por filtro para que los chips del AppBar
          // muestren su badge. Post-frame para no notificar durante el build.
          // Un chat cuenta como "pendiente" si tiene mensajes sin responder
          // (contador automático) O si fue marcado a mano (marked_pending).
          // Así el chip y el filtro unifican ambas señales bajo un concepto.
          //
          // Una sola pasada para todos los contadores: `d.data()` reconstruye
          // el mapa entero del doc en cada llamada, y antes eran tres pasadas.
          //
          // Pendientes (el desplegable) y Seguimiento (la cola del agente, que
          // ignora la vista) cuentan sobre toda la sesión. Con notas cuenta
          // dentro de la vista, que es lo que vas a ver al tocarlo.
          var unrespondedTotal = 0;
          var notesTotal = 0;
          // Chats que el agente de seguimiento dejó encolados (con borrador listo).
          var followupsTotal = 0;
          // Internos sin ver para mí, por chat (bandeja del equipo).
          final internalUnread = <String, int>{};
          for (final d in allChats) {
            final m = d.data() as Map<String, dynamic>?;
            if (isChatPending(m)) unrespondedTotal++;
            if (matchesChip(ChatFilter.conNotas, m) &&
                matchesInboxView(_inboxView, m)) {
              notesTotal++;
            }
            if ((m?['followup_status'] as String?) == 'queued') followupsTotal++;
            final mine = _internalUnreadIn(m);
            if (mine > 0) internalUnread[d.id] = mine;
          }
          WidgetsBinding.instance.addPostFrameCallback((_) {
            final next = (unresponded: unrespondedTotal, notes: notesTotal, followups: followupsTotal);
            if (mounted && _filterCounts.value != next) {
              _filterCounts.value = next;
            }
            if (mounted && !mapEquals(_internalUnread.value, internalUnread)) {
              _internalUnread.value = internalUnread;
            }
            // Si vaciaron la cola estando en el filtro "Seguimiento", el chip se
            // oculta; lo apagamos (queda la vista) para no dejar al usuario
            // mirando vacío.
            // Ojo: aquí NO se limpia la cola de navegación. El usuario no
            // cambió de contexto —el agente vació su lista mientras él la
            // recorría— y quitarle las flechas en ese momento sería quitarle
            // justo la forma de volver a lo que acaba de contestar.
            if (mounted &&
                followupsTotal == 0 &&
                _chipFilter == ChatFilter.seguimiento) {
              setState(() => _chipFilter = null);
            }
          });

          // 1) Vista + chip activo. 2) Búsqueda. Se encadenan: puedes buscar
          // dentro de un filtro.
          //
          // Si lo buscado parece un número, lo reducimos a su cola de dígitos
          // UNA vez por build (no por chat) y comparamos contra eso: así pegar
          // `+52 55 1234 5678` encuentra al `5215512345678` guardado. null =
          // no es un número, se busca como texto.
          final searchTail = phoneSearchTail(searchQuery);
          final knownLabelIds = _labelsCatalog.keys.toSet();
          final filteredChats = allChats.where((chatDoc) {
            final chatData = chatDoc.data() as Map<String, dynamic>?;

            // Vista y chip. Con texto en el buscador la vista no acota, y
            // Seguimiento la ignora siempre (ver chatIsVisible).
            if (!chatIsVisible(
              _inboxView,
              _chipFilter,
              chatData,
              labelId: _activeLabelId,
              knownLabelIds: knownLabelIds,
              searching: searchQuery.isNotEmpty,
            )) {
              return false;
            }

            // Búsqueda (vacía = pasa todo). La nota también es buscable:
            // ej. "hombre" encuentra el chat anotado "Quiere masaje pero es
            // hombre".
            if (searchQuery.isEmpty) return true;
            final phoneNumber = chatData?['phoneNumber'] as String? ?? '';
            final contactName = chatData?['contactName'] as String? ?? '';
            final note = chatData?['note'] as String? ?? '';
            if (searchTail != null) {
              // Buscó un número: el `+`, los espacios y el `521` no tienen por
              // qué coincidir, sólo los dígitos del final. El nombre también
              // se compara por si el contacto está guardado con su número.
              return phoneMatchesTail(phoneNumber, searchTail) ||
                  phoneMatchesTail(contactName, searchTail) ||
                  note.toLowerCase().contains(searchQuery);
            }
            return contactName.toLowerCase().contains(searchQuery) ||
                note.toLowerCase().contains(searchQuery);
          }).toList();

          // El orden que las flechas del chat abierto van a recorrer si el
          // operador entra desde aquí. Se calcula una vez por build de la lista
          // (que rebuildea con cada mensaje entrante) y la copia congelada se
          // hace al abrir (_openChatFromList). Por eso guarda SÓLO `d.id`, que
          // ya está materializado: leer un campo obligaría a `d.data()`, y ése
          // reconstruye el mapa completo del documento en cada llamada — sobre
          // todos los chats, no sólo los ~10 visibles que arma el ListView.
          // El id del doc ES el número (el backend siempre escribe en
          // `.doc(phoneNumber)`), así que abrir por id es abrir el mismo chat.
          final navOrder = [for (final d in filteredChats) d.id];

          // El empty-state grande solo aplica SIN búsqueda. Al buscar, aunque
          // ningún chat coincida por nombre, _buildSearchBody igual muestra la
          // sección "Mensajes" (el caso más valioso de la búsqueda de texto).
          if (filteredChats.isEmpty && searchQuery.isEmpty) {
            // Empty state contextual: filtro activo > bandeja vacía. Así el
            // copy explica por qué no hay nada a la vista.
            final IconData emptyIcon;
            final String emptyTitle;
            final String emptySubtitle;
            // " pendiente" / " listo": los chips filtran dentro de la vista, y
            // el texto tiene que decirlo ("Ningún chat pendiente tiene…").
            final viewQualifier = switch (_inboxView) {
              InboxView.todos => '',
              InboxView.pendientes => ' pendiente',
              InboxView.listos => ' listo',
            };
            if (_chipFilter == ChatFilter.seguimiento) {
              emptyIcon = Icons.campaign_outlined;
              emptyTitle = 'Sin seguimientos pendientes';
              emptySubtitle = 'El agente dejará aquí los chats listos para reactivar';
            } else if (_chipFilter == ChatFilter.conNotas) {
              emptyIcon = Icons.sticky_note_2_outlined;
              emptyTitle = 'Sin notas';
              emptySubtitle = _inboxView == InboxView.todos
                  ? 'Ningún chat tiene una nota todavía'
                  : 'Ningún chat$viewQualifier tiene nota';
            } else if (_chipFilter == ChatFilter.etiqueta) {
              final labelName = _labelsCatalog[_activeLabelId]?.name ?? '';
              emptyIcon = Icons.label_off_outlined;
              emptyTitle = 'Sin chats con esta etiqueta';
              emptySubtitle = labelName.isEmpty
                  ? 'Ningún chat$viewQualifier tiene esta etiqueta'
                  : 'Ningún chat$viewQualifier tiene la etiqueta "$labelName"';
            } else if (_inboxView == InboxView.pendientes) {
              emptyIcon = Icons.mark_chat_read_outlined;
              emptyTitle = 'Bandeja limpia';
              emptySubtitle = 'No hay conversaciones esperando respuesta';
            } else if (_inboxView == InboxView.listos) {
              emptyIcon = Icons.task_alt;
              emptyTitle = 'Nada en Listos todavía';
              emptySubtitle = 'Aquí quedan los chats que ya no esperan respuesta';
            } else {
              emptyIcon = Icons.chat_bubble_outline;
              emptyTitle = 'Sin chats';
              emptySubtitle =
                  'Los chats aparecerán aquí cuando recibas mensajes';
            }
            // El botón "Ir a Mis Cuentas" solo tiene sentido en la bandeja
            // realmente vacía, no cuando un filtro no arroja nada.
            final showAccountsCta =
                _chipFilter == null && _inboxView == InboxView.todos;
            // Pendientes y Listos son vistas que se recuerdan: quien entra y ve
            // la pantalla vacía tiene que poder salir sin buscar el
            // desplegable, o creería que no tiene chats. Con un chip, "Ver
            // todos" lo conserva: sin VIP pendientes, muestra todos los VIP.
            final showAllCta = _inboxView != InboxView.todos &&
                _chipFilter != ChatFilter.seguimiento;
            return _withMediaShortcut(Center(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(
                    emptyIcon,
                    size: 48,
                    color: primaryAqua.withValues(alpha: 0.5),
                  ),
                  const SizedBox(height: 16),
                  Text(
                    emptyTitle,
                    style: const TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w600,
                      color: white,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    emptySubtitle,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontSize: 14,
                      color: lightText,
                    ),
                  ),
                  if (showAllCta) ...[
                    const SizedBox(height: 24),
                    OutlinedButton(
                      onPressed: () => _setInboxView(InboxView.todos),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: primaryAqua,
                        side: const BorderSide(color: primaryAqua),
                        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
                      ),
                      child: const Text('Ver todos'),
                    ),
                  ],
                  if (showAccountsCta) ...[
                    const SizedBox(height: 24),
                    ElevatedButton.icon(
                      // Abrir, no `pop`: esta lista es la raíz y ya no vive
                      // encima de Mis Cuentas (ver CLAUDE.md, "Cambiar de cuenta").
                      onPressed: _openAccounts,
                      icon: const Icon(Icons.manage_accounts_outlined),
                      label: const Text('Ir a Mis Cuentas'),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: primaryAqua,
                        foregroundColor: darkBg,
                        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
                      ),
                    ),
                  ],
                ],
              ),
            ));
          }

          // Al buscar mostramos dos secciones (estilo WhatsApp): "Chats"
          // (match en memoria por nombre/teléfono/nota) y "Mensajes" (hits del
          // message_index por contenido). Sin búsqueda, lista normal.
          if (searchQuery.isNotEmpty) {
            return _buildSearchBody(filteredChats, navOrder);
          }

          return _withMediaShortcut(ListView.separated(
            itemCount: filteredChats.length,
            // Divisor sutil entre chats, indentado para arrancar tras el avatar.
            separatorBuilder: (_, __) => Padding(
              padding: const EdgeInsets.only(left: 76),
              child: Divider(
                height: 1,
                thickness: 0.5,
                color: white.withValues(alpha: 0.06),
              ),
            ),
            itemBuilder: (context, index) =>
                _buildChatTile(filteredChats[index], navOrder),
          ));
        },
      ),
    );
  }

  // Construye el tile de un chat (con su swipe). Reutilizado por la lista normal
  // y por la sección "Chats" del buscador.
  Widget _buildChatTile(QueryDocumentSnapshot chatDoc, List<String> navOrder) {
    final chatData = chatDoc.data() as Map<String, dynamic>?;

    final phoneNumber = chatData?['phoneNumber'] as String? ?? '';
    final contactName = chatData?['contactName'] as String? ?? '';
    final lastMessage = chatData?['lastMessage'] ?? 'Sin mensajes';
    final timestamp = (chatData?['lastMessageTimestamp'] as Timestamp?)?.toDate();
    // null en chats que no reciben un mensaje desde antes de este campo: el
    // tile simplemente no pinta ✓ y se auto-repara con el siguiente mensaje.
    final lastMessageFromMe = chatData?['lastMessageFromMe'] as bool?;
    // ✓✓ del último mensaje, si es nuestro y su acuse ya llegó.
    final lastMessageDeliveryStatus = chatListDeliveryStatus(chatData);
    final unrespondedCount = (chatData?['unresponded_count'] as num?)?.toInt() ?? 0;
    final markedPending = chatData?['marked_pending'] as bool? ?? false;
    // Un chat está "pendiente" por la señal automática o por la marca
    // manual de seguimiento. Ambas pintan naranja y abren el swipe.
    final isPending = isChatPending(chatData);
    final displayName = contactName.isNotEmpty ? contactName : phoneNumber;
    // Pendiente → "Listo"; si no → "Pendiente". Con lo que tenía antes, para
    // que Deshacer lo deje exactamente como estaba.
    void togglePending() => isPending
        ? _markAsResponded(phoneNumber,
            displayName: displayName,
            prevCount: unrespondedCount,
            prevMarked: markedPending)
        : _markAsPending(phoneNumber, displayName: displayName);
    final labelIds = ((chatData?['labelIds'] as List?) ?? const [])
        .whereType<String>()
        .toList();
    final note = chatData?['note'] as String? ?? '';
    // Mensajes internos que me escribieron aquí y no he visto.
    final internalUnread = _internalUnreadIn(chatData);

    // La foto sale del id del doc, no de `phoneNumber`: un chat que nació
    // como LID conserva el LID en ese campo.
    final photo = contactPhotoOf(
      chatData: chatData,
      root: accountsCollection,
      accountId: widget.accountId,
      sessionId: widget.sessionId ?? '',
      chatId: chatDoc.id,
    );

    final tile = _ChatTile(
      phoneNumber: phoneNumber,
      contactName: contactName,
      photoUrl: photo?.thumbUrl,
      lastMessage: lastMessage,
      lastMessageFromMe: lastMessageFromMe,
      lastMessageDeliveryStatus: lastMessageDeliveryStatus,
      timestamp: timestamp,
      isSelected: selectedChatPhone == phoneNumber,
      unrespondedCount: unrespondedCount,
      markedPending: markedPending,
      isPending: isPending,
      internalUnread: internalUnread,
      sessionKey: widget.sessionKey,
      sessionPhone: widget.sessionId,
      myUid: _myUid,
      labelIds: labelIds,
      labelsCatalog: _labelsCatalog,
      note: note,
      onTap: () => _openChatFromList(phoneNumber, navOrder),
      onLongPress: () => _showChatOptions(phoneNumber, contactName, labelIds,
          note, isPending, togglePending),
    );

    // Swipe simétrico estilo WhatsApp: si el chat está pendiente,
    // la acción lo cierra ("Listo"); si no, lo marca a mano
    // ("Pendiente") para darle seguimiento aunque no haya pendientes.
    return Slidable(
      key: ValueKey('chat_$phoneNumber'),
      groupTag: 'chats',
      endActionPane: ActionPane(
        motion: const DrawerMotion(),
        extentRatio: 0.25,
        children: [
          if (isPending)
            SlidableAction(
              onPressed: (_) => togglePending(),
              backgroundColor: const Color(0xFFF97316),
              foregroundColor: Colors.white,
              icon: Icons.mark_chat_read,
              label: 'Listo',
            )
          else
            SlidableAction(
              onPressed: (_) => togglePending(),
              backgroundColor: const Color(0xFFF97316),
              foregroundColor: Colors.white,
              icon: Icons.mark_chat_unread,
              label: 'Pendiente',
            ),
        ],
      ),
      child: tile,
    );
  }

  // Antepone el atajo a la galería de medios cuando la búsqueda está abierta
  // pero aún no escribes nada (campo vacío). Es el reemplazo del icono que vivía
  // en el AppBar: estilo WhatsApp, los medios surgen dentro de la vista de
  // búsqueda. Mientras escribes (searchQuery con texto) no aparece, para no
  // ensuciar los resultados de "Chats" y "Mensajes".
  Widget _withMediaShortcut(Widget child) {
    if (!_searchExpanded || searchQuery.isNotEmpty) return child;
    return Column(
      children: [
        _buildMediaGalleryEntry(),
        Divider(
          height: 1,
          thickness: 0.5,
          color: white.withValues(alpha: 0.06),
        ),
        Expanded(child: child),
      ],
    );
  }

  // Fila tappable que abre la galería de medios de la sesión. Mismo lenguaje
  // visual que un avatar de chat (cuadro aqua al 20%) para que se sienta nativa.
  Widget _buildMediaGalleryEntry() {
    return InkWell(
      onTap: _openMediaVault,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Row(
          children: [
            Container(
              width: 44,
              height: 44,
              decoration: BoxDecoration(
                color: primaryAqua.withValues(alpha: 0.2),
                borderRadius: BorderRadius.circular(12),
              ),
              child: const Icon(
                Icons.photo_library_outlined,
                color: primaryAqua,
                size: 22,
              ),
            ),
            const SizedBox(width: 14),
            const Expanded(
              child: Text(
                'Galería de medios',
                style: TextStyle(
                  color: white,
                  fontSize: 16,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
            const Icon(Icons.chevron_right, color: lightText, size: 20),
          ],
        ),
      ),
    );
  }

  // Cuerpo del buscador: sección "Chats" (en memoria) + sección "Mensajes"
  // (asíncrona, contra message_index). La sección Mensajes ignora el chip de
  // filtro activo: busca contenido en toda la sesión.
  Widget _buildSearchBody(
      List<QueryDocumentSnapshot> filteredChats, List<String> navOrder) {
    return ListView(
      children: [
        if (filteredChats.isNotEmpty) ...[
          _searchSectionHeader('Chats'),
          ...filteredChats.map((d) => _buildChatTile(d, navOrder)),
        ],
        _searchSectionHeader('Mensajes'),
        MessageSearchResults(
          accountId: widget.accountId,
          sessionId: widget.sessionId!,
          query: searchQuery,
          onOpenChat: (chatId, {messageId, timestamp}) {
            // Soltamos el foco del campo de búsqueda: con la lista viva Offstage,
            // su teclado quedaría montado sobre el detalle si no lo cerramos.
            FocusScope.of(context).unfocus();
            setState(() {
              selectedChatPhone = chatId;
              // Un hit de texto no es una posición dentro de la lista: la
              // sección "Mensajes" no tiene el mismo orden que los chats.
              _clearNavQueue();
              // Objetivo de salto: si se tocó una fila de mensaje, MessagesView
              // cargará hasta él y lo resaltará. El header del grupo no manda
              // messageId → abre el chat normal (abajo).
              _jumpToMessageId = messageId;
              _jumpToTimestamp = timestamp;
              // A diferencia de WhatsApp, NO colapsamos ni limpiamos la búsqueda
              // al saltar al chat: el estado (searchQuery/controller/expanded)
              // vive en el State, así que al volver con back reaparece la misma
              // búsqueda con sus resultados. Journey clave: evaluar cómo responde
              // el asistente a varios clientes que escribieron lo mismo, sin
              // retipear entre chat y chat. La sección "Chats" ya se comportaba
              // así; esto la alinea. Para salir de la búsqueda queda la ✕ del
              // campo (_toggleSearch).
            });
          },
        ),
      ],
    );
  }

  Widget _searchSectionHeader(String label) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 6),
      child: Text(
        label.toUpperCase(),
        style: TextStyle(
          color: primaryAqua.withValues(alpha: 0.8),
          fontSize: 12,
          fontWeight: FontWeight.w700,
          letterSpacing: 0.5,
        ),
      ),
    );
  }

  // Alterna la búsqueda expandible. Al cerrar limpia el término para no dejar
  // la lista filtrada de forma invisible (sin el campo a la vista).
  void _toggleSearch() {
    setState(() {
      _searchExpanded = !_searchExpanded;
      if (!_searchExpanded) {
        searchController.clear();
        searchQuery = '';
      }
    });
  }

  // Campo de búsqueda que ocupa el slot del título cuando está expandido.
  // Autofocus para que el teclado aparezca apenas se toca el icono.
  Widget _buildSearchField() {
    return TextField(
      controller: searchController,
      autofocus: true,
      onChanged: (value) => setState(() => searchQuery = value.toLowerCase()),
      style: const TextStyle(color: white, fontSize: 18),
      cursorColor: primaryAqua,
      decoration: const InputDecoration(
        hintText: 'Buscar contacto o mensaje...',
        hintStyle: TextStyle(color: lightText, fontSize: 18),
        border: InputBorder.none,
        isCollapsed: true,
      ),
    );
  }

  // Fila horizontal de filtros (estilo WhatsApp): primero el desplegable de la
  // vista (Todos / Pendientes / Listos) y después los chips, que filtran
  // dentro de ella. Vive en el AppBar, así que lee los contadores vía
  // ValueListenableBuilder para que su badge se actualice sin rebuildar toda
  // la pantalla.
  Widget _buildFilterChips() {
    // Etiquetas del catálogo ordenadas, para pintar un chip por cada una.
    final labels = _labelsCatalog.values.toList()
      ..sort((a, b) => a.order.compareTo(b.order));

    return SizedBox(
      height: 36,
      child: ValueListenableBuilder<({int unresponded, int notes, int followups})>(
        valueListenable: _filterCounts,
        builder: (context, counts, _) {
          return ListView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            children: [
              InboxViewDropdown(
                view: _inboxView,
                pendingCount: counts.unresponded,
                dimmed: _chipFilter == ChatFilter.seguimiento,
                onSelected: _setInboxView,
              ),
              // Separa la vista de los chips que filtran dentro de ella.
              Center(
                child: Container(
                  width: 1,
                  height: 20,
                  margin: const EdgeInsets.symmetric(horizontal: 10),
                  color: white.withValues(alpha: 0.12),
                ),
              ),
              // Chip del agente de seguimiento: solo aparece cuando hay chats
              // encolados, primero para máxima visibilidad.
              if (counts.followups > 0) ...[
                _FilterChip(
                  label: 'Seguimiento',
                  count: counts.followups,
                  selected: _chipFilter == ChatFilter.seguimiento,
                  onTap: () => _toggleChip(ChatFilter.seguimiento),
                ),
                const SizedBox(width: 8),
              ],
              _FilterChip(
                label: 'Con notas',
                count: counts.notes,
                selected: _chipFilter == ChatFilter.conNotas,
                onTap: () => _toggleChip(ChatFilter.conNotas),
              ),
              // Un chip por etiqueta del catálogo, con su propio color. Tocar
              // filtra los chats que la tengan asignada.
              for (final label in labels) ...[
                const SizedBox(width: 8),
                _LabelFilterChip(
                  label: label,
                  selected: _chipFilter == ChatFilter.etiqueta &&
                      _activeLabelId == label.id,
                  onTap: () =>
                      _toggleChip(ChatFilter.etiqueta, labelId: label.id),
                ),
              ],
            ],
          );
        },
      ),
    );
  }

  // Abre los Ajustes de la sesión. Lo usamos cuando los iconos de IA están en
  // estado "no configurado": en lugar de mostrar un botón muerto, llevamos al
  // usuario directo a activar el asistente.
  void _openSessionSettings() {
    if (widget.sessionId == null) return;
    openSessionSettings(context, accountId: widget.accountId, sessionId: widget.sessionId!);
  }

  Future<void> _toggleAiAutoResponse(bool currentValue) async {
    try {
      HapticFeedback.lightImpact();

      if (currentValue) {
        // Apagando IA en este chat. Capturamos si había un ciclo IA activo
        // ANTES de emitir el cancel: solo entonces vale la pena mostrar el
        // flash "cancelado". Si la IA estaba ociosa, basta con el toast.
        final wasAiActive = widget.sessionKey != null &&
                selectedChatPhone != null
            ? AiStateService()
                .isActiveFor(widget.sessionKey!, selectedChatPhone!)
            : false;

        // Cortar el buffer pendiente en el backend. Usamos emit() directo:
        // sendMessage() emite 'send_message_socket' (handler de mensajes
        // WhatsApp) y rompía con "Unauthorized accountId" porque el backend
        // intentaba leer 'to' y 'accountId' del payload de cancelación.
        SocketService().emit('cancel_ai_buffer', {
          'sessionKey': widget.sessionKey,
          'contactPhone': selectedChatPhone,
        });
        debugPrint(
            'Emitted cancel_ai_buffer for $selectedChatPhone via SocketService');

        if (wasAiActive && selectedChatPhone != null) {
          _markChatCancelled(selectedChatPhone!);
        }
        _showEtherealToast(true, 'IA desactivada', isActivating: false);
      } else {
        _showEtherealToast(true, 'IA activada', isActivating: true);
      }

      await FirebaseFirestore.instance
          .collection(accountsCollection)
          .doc(widget.accountId)
          .collection('whatsapp_sessions')
          .doc(widget.sessionId)
          .collection('chats')
          .doc(selectedChatPhone)
          // set+merge, no update: un chat recién abierto desde "Nuevo chat"
          // todavía no tiene doc (lo crea el eco del primer saliente), y un
          // update sobre un doc inexistente tira excepción.
          .set({'ai_auto_response': !currentValue}, SetOptions(merge: true));
    } catch (e) {
      debugPrint('Error toggling AI: $e');
      _showEtherealToast(false, 'Error al cambiar IA', isActivating: false);
    }
  }

  Widget _buildMessageDetail({bool shortcutsEnabled = true}) {
    // Los atajos viven mientras el detalle esté montado; no dependen de dónde
    // quede el foco (ver ChatNavShortcuts).
    return ChatNavShortcuts(
      onStep: _stepChat,
      enabled: shortcutsEnabled,
      child: _buildChatDetail(),
    );
  }

  Widget _buildChatDetail() {
    // StreamBuilder externo: escucha el documento de la sesión para conocer
    // si el asistente IA fue configurado (ai_enabled). Ese estado lo necesitan
    // tanto el toggle del AppBar como el botón "generar respuesta" dentro
    // de MessagesView, así que lo leemos una sola vez aquí y lo propagamos.
    return StreamBuilder<DocumentSnapshot>(
      stream: FirebaseFirestore.instance
          .collection(accountsCollection)
          .doc(widget.accountId)
          .collection('whatsapp_sessions')
          .doc(widget.sessionId)
          .snapshots(),
      builder: (context, sessionSnapshot) {
        final sessionData = sessionSnapshot.data?.data() as Map<String, dynamic>?;
        final sessionAiEnabled = sessionData?['ai_enabled'] as bool? ?? false;
        // Credenciales del provider activo. Sirve para habilitar el modo
        // "copiloto" del botón "generar respuesta": el operador puede pedirle
        // sugerencias a la IA aunque el master switch (`ai_enabled`) esté off.
        final aiProvider = sessionData?['ai_provider'] as String? ?? 'gemini';
        final aiApiKeyField = aiProvider == 'openai'
            ? 'ai_openai_api_key'
            : aiProvider == 'deepseek'
                ? 'ai_deepseek_api_key'
                : 'ai_api_key';
        final sessionAiHasCredentials =
            ((sessionData?[aiApiKeyField] as String?) ?? '').trim().isNotEmpty;

        // Stream del documento del chat: lo levantamos al nivel del Scaffold
        // para que título, acciones y franja inferior compartan los mismos
        // datos (sin abrir tres suscripciones a la misma ruta).
        return StreamBuilder<DocumentSnapshot>(
          stream: FirebaseFirestore.instance
              .collection(accountsCollection)
              .doc(widget.accountId)
              .collection('whatsapp_sessions')
              .doc(widget.sessionId)
              .collection('chats')
              .doc(selectedChatPhone)
              .snapshots(),
          builder: (context, chatSnapshot) {
            final chatData =
                chatSnapshot.data?.data() as Map<String, dynamic>?;
            final contactName = chatData?['contactName'] as String? ?? '';
            final aiAutoResponse =
                chatData?['ai_auto_response'] as bool? ?? true;
            final unrespondedCount =
                (chatData?['unresponded_count'] as num?)?.toInt() ?? 0;
            final detailLabelIds =
                ((chatData?['labelIds'] as List?) ?? const [])
                    .whereType<String>()
                    .toList();
            final detailNote = (chatData?['note'] as String? ?? '').trim();
            if (_internalUnreadIn(chatData) > 0) {
              _clearInternalUnread(selectedChatPhone!);
            }
            final displayName = contactName.isNotEmpty
                ? contactName
                : (selectedChatPhone ?? 'Chat');
            // Señal ambiental "tu turno": IA configurada y auto-on, pero hay
            // mensajes pendientes (discriminador derivó al humano u otro flujo
            // dejó cosas sin contestar). En vez de un badge clickable que
            // engaña, lo mostramos como franja ámbar inferior + subtítulo.
            final needsHuman =
                sessionAiEnabled && aiAutoResponse && unrespondedCount > 0;

            final isNarrow = MediaQuery.of(context).size.width < 600;
            final showBack = isNarrow || _followupsOpen;
            final photo = contactPhotoOf(
              chatData: chatData,
              root: accountsCollection,
              accountId: widget.accountId,
              sessionId: widget.sessionId ?? '',
              chatId: selectedChatPhone!,
            );

            return Scaffold(
              appBar: AppBar(
                // En móvil siempre (el chat tapa la lista). En escritorio sólo
                // con la revisión de seguimiento detrás: es el camino de vuelta
                // a ella. Mismo método que el atrás del sistema.
                leading: showBack
                    ? IconButton(
                        icon: const Icon(Icons.arrow_back),
                        tooltip: _followupsOpen ? 'Volver a la revisión' : null,
                        onPressed: _closeChat,
                      )
                    : null,
                // Pegado a la flecha, como WhatsApp: cada dp es del nombre.
                titleSpacing: showBack ? 0 : null,
                title: ChatHeaderTitle(
                  name: displayName,
                  initial: avatarInitial(displayName),
                  photoUrl: photo?.thumbUrl,
                  onTap: () => _showContactInfo(selectedChatPhone!),
                  subtitle:
                    // Subtítulo con prioridad:
                    //   cancelado (3s) > ciclo IA > "tu turno" > vacío.
                    // El flash de cancelación gana siempre durante su ventana
                    // para dar feedback claro al usuario que acaba de apagar
                    // el toggle. Mientras hay ciclo IA, manda la IA. Sin IA y
                    // con pendientes, "tu turno" para el humano.
                    ListenableBuilder(
                      listenable: AiStateService(),
                      builder: (context, _) {
                        final aiStatus = widget.sessionKey == null
                            ? null
                            : AiStateService().statusFor(
                                widget.sessionKey!,
                                selectedChatPhone!,
                              );
                        final aiActive = aiStatus != null &&
                            aiStatus.state != AiChatState.idle;
                        final showCancelled =
                            _cancelledChatPhone == selectedChatPhone;

                        Widget child;
                        if (showCancelled) {
                          child = const Padding(
                            key: ValueKey('appbar-subtitle-cancelled'),
                            padding: EdgeInsets.only(top: 1),
                            child: Text(
                              'cancelado',
                              style: TextStyle(
                                color: Color(0xFF9CA3AF),
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                height: 1.1,
                                letterSpacing: 0.2,
                              ),
                            ),
                          );
                        } else if (aiActive) {
                          child = Padding(
                            key: ValueKey(
                                'appbar-subtitle-ai-${aiStatus.state.name}'),
                            padding: const EdgeInsets.only(top: 1),
                            child: Text(
                              _aiStateLabel(aiStatus.state),
                              style: const TextStyle(
                                color: primaryAqua,
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                height: 1.1,
                                letterSpacing: 0.2,
                              ),
                            ),
                          );
                        } else if (needsHuman) {
                          child = const Padding(
                            key: ValueKey('appbar-subtitle-needs-human'),
                            padding: EdgeInsets.only(top: 1),
                            child: Text(
                              'tu turno',
                              style: TextStyle(
                                color: Color(0xFFF59E0B),
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                height: 1.1,
                                letterSpacing: 0.2,
                              ),
                            ),
                          );
                        } else {
                          child = const SizedBox.shrink(
                            key: ValueKey('appbar-subtitle-empty'),
                          );
                        }

                        return AnimatedSwitcher(
                          duration: const Duration(milliseconds: 220),
                          switchInCurve: Curves.easeOut,
                          switchOutCurve: Curves.easeIn,
                          child: child,
                        );
                      },
                    ),
                ),
                actions: [
                  // Recorrer la cola congelada sin volver a la lista. Sólo
                  // aparece si entraste desde la lista: abrir por push,
                  // galería o búsqueda de mensajes no define secuencia alguna.
                  if (_hasNavQueue)
                    ChatNavStepper(
                      position: _navIndex + 1,
                      total: _navQueue.length,
                      onPrev: _navIndex > 0 ? () => _stepChat(-1) : null,
                      onNext: _navIndex < _navQueue.length - 1
                          ? () => _stepChat(1)
                          : null,
                    ),
                  // Toggle puro de 2 estados: activar/desactivar IA en este
                  // chat. Ya no muta a spinner durante el ciclo IA — la
                  // actividad se comunica vía subtítulo + barra de carga.
                  Builder(
                    builder: (context) {
                      final Color iconColor;
                      final String tooltip;
                      final VoidCallback onPressed;
                      if (!sessionAiEnabled) {
                        iconColor =
                            const Color(0xFF9CA3AF).withValues(alpha: 0.4);
                        tooltip = 'Configura el asistente IA primero';
                        onPressed = _openSessionSettings;
                      } else if (aiAutoResponse) {
                        iconColor = const Color(0xFF10B981);
                        tooltip = 'Desactivar IA automática';
                        onPressed = () => _toggleAiAutoResponse(true);
                      } else {
                        iconColor = const Color(0xFF9CA3AF);
                        tooltip = 'Activar IA automática';
                        onPressed = () => _toggleAiAutoResponse(false);
                      }

                      return IconButton(
                        icon: Icon(Icons.face_retouching_natural,
                            size: 20, color: iconColor),
                        tooltip: tooltip,
                        onPressed: onPressed,
                      );
                    },
                  ),
                  // En celular la info se abre tocando el encabezado (como
                  // WhatsApp): el ⓘ le quitaba al nombre el espacio que
                  // necesita junto a las flechas de la cola.
                  if (!isNarrow)
                    IconButton(
                      icon: const Icon(Icons.info_outline, size: 20),
                      tooltip: 'Info. del contacto',
                      onPressed: () {
                        _showContactInfo(selectedChatPhone!);
                      },
                    ),
                ],
                // Franja inferior 2px con cuatro modos (misma prioridad que
                // el subtítulo para mantenerlos sincronizados):
                // - cancelado  → gris sólida (3s).
                // - ciclo IA   → barra de carga aqua (LinearProgressIndicator
                //                indeterminado — efecto deslizante nativo).
                // - tu turno   → ámbar sólida.
                // - en reposo  → invisible.
                // Altura constante para no saltar el AppBar al alternar.
                bottom: PreferredSize(
                  preferredSize: const Size.fromHeight(2),
                  child: ListenableBuilder(
                    listenable: AiStateService(),
                    builder: (context, _) {
                      final aiStatus = widget.sessionKey == null
                          ? null
                          : AiStateService().statusFor(
                              widget.sessionKey!,
                              selectedChatPhone!,
                            );
                      final aiActive = aiStatus != null &&
                          aiStatus.state != AiChatState.idle;
                      final showCancelled =
                          _cancelledChatPhone == selectedChatPhone;

                      Widget child;
                      if (showCancelled) {
                        child = Container(
                          key: const ValueKey('appbar-bar-cancelled'),
                          height: 2,
                          color: const Color(0xFF9CA3AF),
                        );
                      } else if (aiActive) {
                        child = const SizedBox(
                          key: ValueKey('appbar-bar-ai'),
                          height: 2,
                          child: LinearProgressIndicator(
                            minHeight: 2,
                            backgroundColor: Colors.transparent,
                            valueColor:
                                AlwaysStoppedAnimation<Color>(primaryAqua),
                          ),
                        );
                      } else if (needsHuman) {
                        child = Container(
                          key: const ValueKey('appbar-bar-human'),
                          height: 2,
                          color: const Color(0xFFF59E0B),
                        );
                      } else {
                        child = const SizedBox(
                          key: ValueKey('appbar-bar-empty'),
                          height: 2,
                        );
                      }

                      return AnimatedSwitcher(
                        duration: const Duration(milliseconds: 220),
                        child: child,
                      );
                    },
                  ),
                ),
                elevation: 0,
              ),
              body: Column(
                children: [
                  // Strip de nota del chat. Contexto rápido al abrir; tap →
                  // editor de nota. Solo se renderiza si hay nota.
                  if (detailNote.isNotEmpty)
                    _MessagesNoteStrip(
                      note: detailNote,
                      onTap: () => _editNote(selectedChatPhone!, detailNote),
                    ),
                  // Strip de etiquetas asignadas al chat. Si no hay, no
                  // reserva altura. Tap → abre el selector (atajo a Fase 2).
                  if (detailLabelIds.isNotEmpty)
                    _MessagesLabelsStrip(
                      labelIds: detailLabelIds,
                      catalog: _labelsCatalog,
                      onTap: () => _openLabelsSelector(selectedChatPhone!),
                    ),
                  Expanded(
                    child: MessagesView(
                      // Key por chat: cada conversación arranca con su propio
                      // estado (límite de paginación, scroll) en vez de heredar
                      // el del chat previo.
                      key: ValueKey('msgview_$selectedChatPhone'),
                      phoneNumber: selectedChatPhone!,
                      sessionId: widget.sessionId!,
                      sessionKey: widget.sessionKey,
                      accountId: widget.accountId,
                      quickResponses: _quickResponses!,
                      backHandler: _chatBack,
                      sessionAiEnabled: sessionAiEnabled,
                      sessionAiHasCredentials: sessionAiHasCredentials,
                      isCloudApi: sessionData?['provider'] == 'cloud_api',
                      sessionPhone: sessionPhone(sessionData, widget.sessionId!),
                      numberHistory: parseNumberHistory(sessionData?['number_history']),
                      customerEdits: parseCustomerEdits(chatData?['customer_edits']),
                      jumpToMessageId: _jumpToMessageId,
                      jumpToTimestamp: _jumpToTimestamp,
                      onJumpConsumed: () {
                        if (_jumpToMessageId != null) {
                          setState(() {
                            _jumpToMessageId = null;
                            _jumpToTimestamp = null;
                          });
                        }
                      },
                    ),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }

  // Bottom sheet de opciones al pulsar largo un chat. Mismo patrón visual que
  // el menú de opciones de mensajes (message_bubble.dart). Aquí irán futuras
  // acciones: archivar, marcar como listo, etc.
  void _showChatOptions(
    String phoneNumber,
    String contactName,
    List<String> labelIds,
    String note,
    bool isPending,
    VoidCallback togglePending,
  ) {
    HapticFeedback.mediumImpact();
    // Si el chat ya tiene etiquetas asignadas la acción es "administrar";
    // si no, invitamos a "añadir" la primera. Mismo destino (el selector),
    // distinto copy según el contexto.
    final hasLabels = labelIds.isNotEmpty;
    final hasNote = note.trim().isNotEmpty;
    showModalBottomSheet(
      context: context,
      backgroundColor: surfaceDark,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: (sheetCtx) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 40,
              height: 4,
              margin: const EdgeInsets.only(bottom: 12),
              decoration: BoxDecoration(
                color: primaryAqua.withValues(alpha: 0.3),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            ListTile(
              leading: Icon(
                hasNote
                    ? Icons.sticky_note_2
                    : Icons.sticky_note_2_outlined,
                size: 20,
                color: const Color(0xFFF59E0B),
              ),
              title: Text(
                hasNote ? 'Editar nota' : 'Añadir nota',
                style: const TextStyle(color: white),
              ),
              // Vista previa de la nota actual como contexto.
              subtitle: hasNote
                  ? Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        note.trim(),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: lightText,
                          fontSize: 12,
                        ),
                      ),
                    )
                  : null,
              onTap: () {
                Navigator.pop(sheetCtx);
                _editNote(phoneNumber, note);
              },
            ),
            ListTile(
              leading: Icon(
                hasLabels ? Icons.label : Icons.label_outline,
                size: 20,
                color: primaryAqua,
              ),
              title: Text(
                hasLabels ? 'Administrar etiquetas' : 'Añadir etiqueta',
                style: const TextStyle(color: white),
              ),
              // Chips actuales como contexto cuando ya hay etiquetas asignadas.
              subtitle: hasLabels
                  ? Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: LabelChipsRow(
                        labelIds: labelIds,
                        catalog: _labelsCatalog,
                        compact: true,
                        maxVisible: 4,
                      ),
                    )
                  : null,
              onTap: () {
                Navigator.pop(sheetCtx);
                _openLabelsSelector(phoneNumber);
              },
            ),
            // Toggle de pendiente manual. Si ya está pendiente, lo cierra
            // ("Listo"); si no, lo marca para darle seguimiento.
            ListTile(
              leading: Icon(
                isPending ? Icons.mark_chat_read : Icons.mark_chat_unread,
                size: 20,
                color: const Color(0xFFF97316),
              ),
              title: Text(
                isPending ? 'Marcar como listo' : 'Marcar como pendiente',
                style: const TextStyle(color: white),
              ),
              onTap: () {
                Navigator.pop(sheetCtx);
                togglePending();
              },
            ),
            ListTile(
              leading: const Icon(Icons.delete, size: 20, color: Color(0xFFF87171)),
              title: const Text('Eliminar chat', style: TextStyle(color: white)),
              onTap: () {
                Navigator.pop(sheetCtx);
                _confirmDeleteChat(phoneNumber, contactName);
              },
            ),
          ],
        ),
      ),
    );
  }

  // Hard-delete del chat: borra Storage + mensajes + chat doc en el backend.
  // Acción irreversible: la UI exige que el usuario confirme en el AlertDialog.
  Future<void> _confirmDeleteChat(String phoneNumber, String contactName) async {
    final displayName = contactName.isNotEmpty ? contactName : phoneNumber;

    final confirmed = await showDialog<bool>(
      context: context,
      barrierDismissible: true,
      builder: (ctx) => AlertDialog(
        backgroundColor: surfaceDark,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: const Text(
          '¿Eliminar chat?',
          style: TextStyle(color: white, fontWeight: FontWeight.bold),
        ),
        content: RichText(
          text: TextSpan(
            style: const TextStyle(color: lightText, fontSize: 14, height: 1.4),
            children: [
              const TextSpan(text: 'Se eliminarán '),
              const TextSpan(
                text: 'todos los mensajes y archivos',
                style: TextStyle(fontWeight: FontWeight.bold, color: white),
              ),
              const TextSpan(text: ' del chat con '),
              TextSpan(
                text: displayName,
                style: const TextStyle(fontWeight: FontWeight.bold, color: white),
              ),
              const TextSpan(text: '.\n\n'),
              const TextSpan(
                text: 'Esta acción no se puede deshacer.',
                style: TextStyle(fontWeight: FontWeight.bold, color: Color(0xFFEF4444)),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancelar', style: TextStyle(color: lightText)),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text(
              'Eliminar',
              style: TextStyle(color: Color(0xFFEF4444), fontWeight: FontWeight.bold),
            ),
          ),
        ],
      ),
    );

    if (confirmed != true || !mounted) return;

    try {
      final response = await http.post(
        Uri.parse('$backendUrl/delete-chat'),
        headers: await authHeaders(),
        body: jsonEncode({
          'phoneNumber': phoneNumber,
          'sessionKey': widget.sessionKey,
          'sessionId': widget.sessionId,
          'accountId': widget.accountId,
        }),
      ).timeout(const Duration(seconds: 30));

      if (!mounted) return;

      if (response.statusCode == 200) {
        setState(() {
          // Fuera de la cola: las flechas no pueden aterrizar en una
          // conversación que ya no existe.
          final gone = _navQueue.indexOf(phoneNumber);
          if (gone >= 0) {
            _navQueue = List.of(_navQueue)..removeAt(gone);
            if (gone <= _navIndex) _navIndex--;
          }
          // Si estaba abierto en split-view, cerramos el panel.
          if (selectedChatPhone == phoneNumber) selectedChatPhone = null;
        });
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Chat con $displayName eliminado'),
            backgroundColor: primaryAqua,
            duration: const Duration(seconds: 2),
          ),
        );
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Error al eliminar (${response.statusCode})'),
            backgroundColor: const Color(0xFFEF4444),
          ),
        );
      }
    } catch (e) {
      debugPrint('Error deleting chat: $e');
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Error de conexión al eliminar el chat'),
            backgroundColor: Color(0xFFEF4444),
          ),
        );
      }
    }
  }

  DocumentReference<Map<String, dynamic>> _chatDoc(String contactPhone) =>
      FirebaseFirestore.instance
          .collection(accountsCollection)
          .doc(widget.accountId)
          .collection('whatsapp_sessions')
          .doc(widget.sessionId)
          .collection('chats')
          .doc(contactPhone);

  void _onMarkError(Object e) {
    debugPrint('Error al marcar el chat: $e');
    if (mounted) {
      _showEtherealToast(false, 'Error al marcar', isActivating: false);
    }
  }

  // "Listo": cierra el pendiente por completo. Limpia el contador automático
  // y también la marca manual de seguimiento, para que el chat salga del filtro
  // "Pendientes" y pase a "Listos".
  //
  // No se espera a la escritura: Firestore la aplica local al instante (el
  // chat ya se fue de la lista) y su Future sólo completa con el servidor.
  void _markAsResponded(
    String contactPhone, {
    required String displayName,
    required int prevCount,
    required bool prevMarked,
  }) {
    HapticFeedback.lightImpact();
    final chat = _chatDoc(contactPhone);
    // Capturados: el aviso puede cerrarse con esta pantalla ya desmontada.
    final sessionKey = widget.sessionKey;
    final accountId = widget.accountId;
    var failed = false;
    chat.set(
      {'unresponded_count': 0, 'marked_pending': false},
      SetOptions(merge: true),
    ).catchError((Object e) {
      failed = true;
      _onMarkError(e);
    });
    showUndoSnackBar(
      ScaffoldMessenger.of(context),
      'Marcado como listo: $displayName',
      // `increment` y no el valor previo: si el cliente escribió en estos
      // segundos, su mensaje se suma en vez de pisarse.
      onUndo: () => chat.set({
        if (prevCount > 0) 'unresponded_count': FieldValue.increment(prevCount),
        if (prevMarked) 'marked_pending': true,
      }, SetOptions(merge: true)).catchError(_onMarkError),
      // El teléfono se entera recién al confirmarse: si se deshace, el chat
      // sigue pendiente y tiene que seguir en negrita allá.
      onCommit: () {
        if (failed) return;
        unawaited(_markChatReadOnWhatsApp(contactPhone,
            sessionKey: sessionKey, accountId: accountId));
      },
    );
  }

  // Confirma lectura en el WhatsApp del teléfono, sin enviar nada. Así el chat
  // no se queda en negrita allá para siempre ensuciando justo la bandeja que
  // usamos para pescar los mensajes que WhatsApp nunca le entregó a WhatHero.
  // Best-effort a propósito: el pendiente ya quedó cerrado en Firestore (que
  // es lo que ve el operador), así que un fallo de red acá no merece
  // molestarlo con un error. El backend respeta el switch `mark_read_on_reply`.
  Future<void> _markChatReadOnWhatsApp(
    String contactPhone, {
    required String? sessionKey,
    required String accountId,
  }) async {
    try {
      await http.post(
        Uri.parse('$backendUrl/mark-chat-read'),
        headers: await authHeaders(),
        body: jsonEncode({
          'phoneNumber': contactPhone,
          'sessionKey': sessionKey,
          'accountId': accountId,
        }),
      ).timeout(const Duration(seconds: 10));
    } catch (e) {
      debugPrint('No se pudo marcar leído en WhatsApp: $e');
    }
  }

  // Marca manual de seguimiento (estilo "marcar como no leído" de WhatsApp).
  // Escribe directo a Firestore: el backend nunca toca este campo, así que la
  // marca sobrevive hasta que respondas (el backend la limpia en
  // resetUnrespondedCount) o la quites con "Listo".
  void _markAsPending(String contactPhone, {required String displayName}) {
    HapticFeedback.lightImpact();
    final chat = _chatDoc(contactPhone);
    chat
        .set({'marked_pending': true}, SetOptions(merge: true))
        .catchError(_onMarkError);
    showUndoSnackBar(
      ScaffoldMessenger.of(context),
      'Marcado como pendiente: $displayName',
      onUndo: () => chat
          .set({'marked_pending': false}, SetOptions(merge: true))
          .catchError(_onMarkError),
    );
  }

  // Etiqueta corta del ciclo IA — se muestra en el subtítulo del AppBar
  // mientras la IA está activa (mismo slot que "tu turno", con prioridad).
  String _aiStateLabel(AiChatState state) {
    switch (state) {
      case AiChatState.buffering:
        return 'esperando…';
      case AiChatState.thinking:
        return 'pensando…';
      case AiChatState.responding:
        return 'respondiendo…';
      case AiChatState.idle:
        return '';
    }
  }

  // Editor de la nota del chat (diálogo compartido con ContactInfoPanel).
  Future<void> _editNote(String phoneNumber, String currentNote) async {
    if (widget.sessionId == null) return;
    await showChatNoteEditor(
      context: context,
      accountId: widget.accountId,
      sessionId: widget.sessionId!,
      phoneNumber: phoneNumber,
      currentNote: currentNote,
    );
  }

  void _openLabelsSelector(String phoneNumber) {
    if (widget.sessionId == null) return;
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      // Con muchas etiquetas la hoja crece: que no se meta bajo la barra
      // de estado.
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      builder: (_) => LabelsSelectorSheet(
        accountId: widget.accountId,
        sessionId: widget.sessionId!,
        phoneNumber: phoneNumber,
      ),
    );
  }

  // Móvil: hoja a pantalla completa. Hoja y no MaterialPageRoute a propósito:
  // una ruta opaca apaga TickerMode y para la presencia el operador saldría
  // del chat (y con él su "respondiendo…", así que la IA en espera dispararía
  // encima de su borrador). Escritorio: el botón alterna el panel lateral.
  void _showContactInfo(String phoneNumber) {
    if (MediaQuery.of(context).size.width >= 600) {
      setState(() => _contactInfoOpen = !_contactInfoOpen);
      return;
    }
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: surfaceDark,
      shape: const RoundedRectangleBorder(),
      builder: (sheetContext) => ContactInfoPanel(
        phoneNumber: phoneNumber,
        sessionId: widget.sessionId!,
        accountId: widget.accountId,
        closeIcon: Icons.arrow_back,
        onClose: () => Navigator.of(sheetContext).pop(),
      ),
    );
  }

  // Escritorio: sigue al chat abierto, así recorrer con las flechas o abrir
  // otro chat muestra la info del nuevo sin tocar cada camino de apertura.
  Widget _contactInfoSide() {
    return ContactInfoPanel(
      phoneNumber: selectedChatPhone!,
      sessionId: widget.sessionId!,
      accountId: widget.accountId,
      closeIcon: Icons.close,
      onClose: () => setState(() => _contactInfoOpen = false),
    );
  }
}

// Franja horizontal scrollable de etiquetas que aparece justo bajo el AppBar
// del MessagesView. Solo se renderiza si el chat tiene al menos una etiqueta.
class _MessagesLabelsStrip extends StatelessWidget {
  final List<String> labelIds;
  final Map<String, ChatLabel> catalog;
  final VoidCallback onTap;

  const _MessagesLabelsStrip({
    required this.labelIds,
    required this.catalog,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final resolved = labelIds
        .map((id) => catalog[id])
        .whereType<ChatLabel>()
        .toList()
      ..sort((a, b) => a.order.compareTo(b.order));

    if (resolved.isEmpty) return const SizedBox.shrink();

    return InkWell(
      onTap: onTap,
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: surfaceDark,
          border: Border(
            bottom: BorderSide(color: white.withValues(alpha: 0.05)),
          ),
        ),
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              const Icon(Icons.label_outline, size: 14, color: lightText),
              const SizedBox(width: 6),
              ...resolved.map((l) => Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: LabelChip(label: l),
                  )),
            ],
          ),
        ),
      ),
    );
  }
}

// Franja de nota/comentario bajo el AppBar del chat abierto. Mismo lenguaje
// visual que _MessagesLabelsStrip pero en ámbar para diferenciar la anotación
// del usuario de las etiquetas. Tap → editor de nota.
class _MessagesNoteStrip extends StatelessWidget {
  final String note;
  final VoidCallback onTap;

  static const Color _amber = Color(0xFFF59E0B);

  const _MessagesNoteStrip({required this.note, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: _amber.withValues(alpha: 0.08),
          border: Border(
            bottom: BorderSide(color: white.withValues(alpha: 0.05)),
          ),
        ),
        child: Row(
          children: [
            const Icon(Icons.sticky_note_2_outlined, size: 16, color: _amber),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                note,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: _amber,
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                  height: 1.3,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// Pill seleccionable de la barra de filtros rápidos. Activo: relleno aqua con
// texto oscuro. Inactivo: superficie tenue con borde sutil. Opcionalmente
// muestra un badge con el conteo (en `badgeColor`) cuando hay elementos.
class _FilterChip extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;
  final int count;

  const _FilterChip({
    required this.label,
    required this.selected,
    required this.onTap,
    this.count = 0,
  });

  @override
  Widget build(BuildContext context) {
    final Color bg = selected ? primaryAqua : surfaceDark.withValues(alpha: 0.6);
    final Color fg = selected ? darkBg : lightText;

    return Center(
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(18),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(18),
              border: Border.all(
                color: selected
                    ? Colors.transparent
                    : white.withValues(alpha: 0.08),
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  label,
                  style: TextStyle(
                    color: fg,
                    fontSize: 13,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  ),
                ),
                // Badge de conteo neutro: mismo color que el texto del chip,
                // sobre un pill tenue del mismo tono. Sin color propio para no
                // recargar la barra de filtros visualmente.
                if (count > 0) ...[
                  const SizedBox(width: 6),
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                    decoration: BoxDecoration(
                      color: fg.withValues(alpha: selected ? 0.22 : 0.12),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      '$count',
                      style: TextStyle(
                        color: fg,
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// Chip de filtro por etiqueta. Usa el color propio de la etiqueta: seleccionado
// va relleno (texto por luminancia para contraste); sin seleccionar muestra un
// tinte tenue con punto de color y texto coloreado, para diferenciarse de los
// chips fijos sin perder identidad visual.
class _LabelFilterChip extends StatelessWidget {
  final ChatLabel label;
  final bool selected;
  final VoidCallback onTap;

  const _LabelFilterChip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final color = label.color;
    final fgSelected =
        color.computeLuminance() > 0.55 ? darkBg : Colors.white;

    return Center(
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(18),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
            decoration: BoxDecoration(
              color:
                  selected ? color : color.withValues(alpha: 0.15),
              borderRadius: BorderRadius.circular(18),
              border: Border.all(
                color: selected
                    ? Colors.transparent
                    : color.withValues(alpha: 0.4),
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                // Punto de color solo cuando no está seleccionado (al estar
                // seleccionado el relleno ya es el color de la etiqueta).
                if (!selected) ...[
                  Container(
                    width: 8,
                    height: 8,
                    decoration:
                        BoxDecoration(color: color, shape: BoxShape.circle),
                  ),
                  const SizedBox(width: 6),
                ],
                Text(
                  label.name,
                  style: TextStyle(
                    color: selected ? fgSelected : color,
                    fontSize: 13,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _ChatTile extends StatelessWidget {
  final String phoneNumber;
  final String contactName;
  // Foto de perfil (preview de 96 px). null = se pinta la inicial.
  final String? photoUrl;
  final String lastMessage;
  // Dirección del último mensaje. true → ✓ antes del preview (salió de
  // nosotros); false → sin marca (habló el cliente, igual que WhatsApp).
  // null → chat sin mensajes nuevos desde que existe el campo: sin marca.
  final bool? lastMessageFromMe;
  // Entregado / leído del último mensaje (`chatListDeliveryStatus`). null →
  // la ✓ sola: salió y todavía no sabemos más.
  final String? lastMessageDeliveryStatus;
  final DateTime? timestamp;
  final bool isSelected;
  final int unrespondedCount;
  // Marca manual de seguimiento (sin número). Pinta un punto naranja en el
  // avatar cuando no hay contador automático visible.
  final bool markedPending;
  // Pendiente = señal automática o marca manual (`isChatPending`). Llega
  // calculado para que la definición viva en un solo lugar.
  final bool isPending;
  // Mensajes internos del equipo para mí, sin ver. Pastilla violeta bajo la
  // hora: el número es de ESOS mensajes, no del cliente.
  final int internalUnread;
  // Necesario para consultar AiStateService (clave: sessionKey:contactPhone).
  // Puede ser null si la sesión está desconectada — en ese caso nunca habrá
  // estado de IA activo y el tile cae al render normal con el badge.
  final String? sessionKey;
  // Presencia del equipo (clave: sesión + chat). myUid rotula "tu usuario en
  // otro dispositivo" en equipos que comparten login.
  final String? sessionPhone;
  final String? myUid;
  final List<String> labelIds;
  final Map<String, ChatLabel> labelsCatalog;
  final String note;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  const _ChatTile({
    required this.phoneNumber,
    required this.contactName,
    required this.photoUrl,
    required this.lastMessage,
    required this.lastMessageFromMe,
    required this.lastMessageDeliveryStatus,
    required this.timestamp,
    required this.isSelected,
    required this.unrespondedCount,
    required this.markedPending,
    required this.isPending,
    required this.internalUnread,
    required this.sessionKey,
    required this.sessionPhone,
    required this.myUid,
    required this.labelIds,
    required this.labelsCatalog,
    required this.note,
    required this.onTap,
    this.onLongPress,
  });

  List<TeamViewer> _teamHere() =>
      TeamPresenceService().othersIn(sessionPhone, phoneNumber);

  String _formatTimestamp(DateTime? dateTime) {
    if (dateTime == null) return '';

    // El corte de día se hace por calendario, no por duración: 'Ayer' debe
    // significar "el día calendario anterior", no "hace 24-48h". El mismo
    // conteo que los separadores de la conversación (calendarDaysAgo).
    final now = DateTime.now();
    final diffDays = calendarDaysAgo(dateTime, now: now);

    if (diffDays <= 0) {
      // Mismo día: tiempo relativo reciente.
      final difference = now.difference(dateTime);
      if (difference.inMinutes < 1) return 'Ahora';
      if (difference.inHours < 1) return 'Hace ${difference.inMinutes}m';
      return 'Hace ${difference.inHours}h';
    } else if (diffDays == 1) {
      return 'Ayer';
    } else if (diffDays == 2) {
      return 'Antier';
    } else if (diffDays < 7) {
      return 'Hace ${diffDays}d';
    } else {
      return '${dateTime.day}/${dateTime.month}';
    }
  }

  @override
  Widget build(BuildContext context) {
    final displayName = contactName.isNotEmpty ? contactName : phoneNumber;

    return GestureDetector(
      onTap: onTap,
      onLongPress: onLongPress,
      child: Container(
        color: isSelected ? surfaceDark.withValues(alpha: 0.8) : Colors.transparent,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        // Row exterior con avatar centrado verticalmente respecto a todo el
        // contenido (nombre + mensaje + chips). El bloque de texto va en un
        // Expanded para que la fila de chips ocupe el ancho completo hasta el
        // borde derecho.
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            // Avatar circular con badge de pendientes superpuesto (estilo iOS
            // app icon, igual que la pantalla "Mis cuentas").
            Stack(
              clipBehavior: Clip.none,
              children: [
                ContactAvatar(
                  initial: avatarInitial(displayName),
                  photoUrl: photoUrl,
                  size: 52,
                ),
                if (unrespondedCount > 0)
                  Positioned(
                    top: -4,
                    right: -4,
                    // Borde del color de fondo para separar del avatar.
                    child: Container(
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: darkBg, width: 2),
                      ),
                      child: UnrespondedBadge(count: unrespondedCount),
                    ),
                  )
                // Sin contador automático pero marcado a mano: punto naranja
                // sólido (sin número), igual que "marcar como no leído".
                else if (markedPending)
                  Positioned(
                    top: -2,
                    right: -2,
                    child: Container(
                      width: 16,
                      height: 16,
                      decoration: BoxDecoration(
                        color: const Color(0xFFF97316),
                        shape: BoxShape.circle,
                        border: Border.all(color: darkBg, width: 2),
                      ),
                    ),
                  ),
                // Compañeros dentro de este chat: inicial violeta abajo a la
                // derecha (arriba a la derecha es de los pendientes). Con más
                // de uno, cuántos son. El tooltip dice quiénes (desktop).
                Positioned(
                  bottom: -4,
                  right: -4,
                  child: ListenableBuilder(
                    listenable: TeamPresenceService(),
                    builder: (context, _) {
                      final here = _teamHere();
                      final presence = describeTeamPresence(here, myUid: myUid);
                      if (presence == null) return const SizedBox.shrink();
                      final people = {for (final v in here) v.uid: v.name};
                      final first = people.values.first;
                      final label = people.length > 1
                          ? '${people.length}'
                          : first.isEmpty
                              ? '?'
                              : first.characters.first.toUpperCase();
                      return Tooltip(
                        message: presence.text,
                        child: Container(
                          width: 20,
                          height: 20,
                          alignment: Alignment.center,
                          decoration: BoxDecoration(
                            color: teamViolet,
                            shape: BoxShape.circle,
                            border: Border.all(color: darkBg, width: 2),
                          ),
                          child: Text(
                            label,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 9,
                              fontWeight: FontWeight.w700,
                              height: 1,
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  // Nombre + (hora / indicador de IA) en la misma fila.
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: Text(
                          displayName,
                          style: const TextStyle(
                            fontWeight: FontWeight.w600,
                            fontSize: 14,
                            color: white,
                          ),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [
                          Text(
                            _formatTimestamp(timestamp),
                            style: TextStyle(
                              fontSize: 11,
                              color: isPending
                                  ? const Color(0xFFF97316)
                                  : lightText,
                              fontWeight: isPending
                                  ? FontWeight.w600
                                  : FontWeight.w400,
                            ),
                          ),
                          if (internalUnread > 0)
                            Padding(
                              padding: const EdgeInsets.only(top: 4),
                              child: Tooltip(
                                message: internalUnread == 1
                                    ? 'Un mensaje del equipo para ti'
                                    : '$internalUnread mensajes del equipo para ti',
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 6, vertical: 2),
                                  decoration: BoxDecoration(
                                    color: teamViolet,
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      const Icon(Icons.lock,
                                          size: 10, color: Colors.white),
                                      const SizedBox(width: 3),
                                      Text(
                                        '$internalUnread',
                                        style: const TextStyle(
                                          color: Colors.white,
                                          fontSize: 10,
                                          fontWeight: FontWeight.w700,
                                          height: 1,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          // Indicador de IA solo cuando hay ciclo activo.
                          ListenableBuilder(
                            listenable: AiStateService(),
                            builder: (context, _) {
                              final aiStatus = sessionKey == null
                                  ? null
                                  : AiStateService()
                                      .statusFor(sessionKey!, phoneNumber);
                              final aiActive = aiStatus != null &&
                                  aiStatus.state != AiChatState.idle;

                              return AnimatedSwitcher(
                                duration: const Duration(milliseconds: 220),
                                switchInCurve: Curves.easeOut,
                                switchOutCurve: Curves.easeIn,
                                child: aiActive
                                    ? Padding(
                                        padding:
                                            const EdgeInsets.only(top: 6),
                                        child: AiStateIndicator(
                                          key: const ValueKey('ai-indicator'),
                                          state: aiStatus.state,
                                          compact: true,
                                        ),
                                      )
                                    : const SizedBox(
                                        key: ValueKey('ai-idle'), height: 0),
                              );
                            },
                          ),
                        ],
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  // Preview del último mensaje. Si salió de nosotros lleva ✓
                  // delante; el entrante va limpio. Esa asimetría (la misma de
                  // WhatsApp) es la que deja leer la dirección de un vistazo:
                  // sin palomita = habló el cliente = probablemente tu turno.
                  // Si un compañero está respondiendo este chat, la línea lo
                  // dice en su lugar (como el "escribiendo…" de WhatsApp):
                  // es lo que decide si entras o lo dejas en paz.
                  ListenableBuilder(
                    listenable: TeamPresenceService(),
                    builder: (context, _) {
                      final presence =
                          describeTeamPresence(_teamHere(), myUid: myUid);
                      if (presence != null && presence.composing) {
                        return Row(
                          children: [
                            const Icon(Icons.edit_note_rounded,
                                size: 14, color: teamViolet),
                            const SizedBox(width: 4),
                            Expanded(
                              child: Text(
                                presence.text,
                                style: const TextStyle(
                                  fontSize: 12,
                                  color: teamViolet,
                                  height: 1.4,
                                  fontWeight: FontWeight.w600,
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ],
                        );
                      }
                      return Row(
                        children: [
                          if (lastMessageFromMe == true) ...[
                            DeliveryTick(status: lastMessageDeliveryStatus),
                            const SizedBox(width: 4),
                          ],
                          Expanded(
                            child: Text(
                              lastMessage,
                              style: const TextStyle(
                                fontSize: 12,
                                color: lightText,
                                height: 1.4,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                  // Etiquetas + nota en UNA línea a lo ancho del Expanded.
                  // Las etiquetas toman su ancho (acotado al 50% para no
                  // desbordar) y la nota ocupa el resto completo con Expanded;
                  // el Align evita que el chip se estire vacío si es corta.
                  if (labelIds.isNotEmpty || note.isNotEmpty)
                    LayoutBuilder(
                      builder: (context, constraints) => Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: Row(
                          children: [
                            if (labelIds.isNotEmpty)
                              ConstrainedBox(
                                constraints: BoxConstraints(
                                  maxWidth: note.isNotEmpty
                                      ? constraints.maxWidth * 0.5
                                      : constraints.maxWidth,
                                ),
                                child: LabelChipsRow(
                                  labelIds: labelIds,
                                  catalog: labelsCatalog,
                                  compact: true,
                                  maxVisible: note.isNotEmpty ? 2 : 3,
                                ),
                              ),
                            if (labelIds.isNotEmpty && note.isNotEmpty)
                              const SizedBox(width: 6),
                            if (note.isNotEmpty)
                              Expanded(
                                child: Align(
                                  alignment: Alignment.centerLeft,
                                  child: NoteChip(
                                    note: note,
                                    compact: true,
                                    maxWidth: double.infinity,
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

