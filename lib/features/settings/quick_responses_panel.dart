import 'dart:math' as math;
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'package:image_picker/image_picker.dart';
import 'package:file_picker/file_picker.dart';
import 'package:crm_whatsapp/core.dart';
import 'package:crm_whatsapp/core/utils/media_mime.dart';
import 'package:crm_whatsapp/core/services/account_context_service.dart';
import 'package:crm_whatsapp/core/services/quick_responses_catalog.dart';
import 'package:crm_whatsapp/core/utils/quick_response_attachment.dart';
import 'package:crm_whatsapp/core/utils/quick_responses_location.dart';
import 'package:crm_whatsapp/features/settings/share_quick_responses_sheet.dart';
import 'package:crm_whatsapp/features/chat/quick_response_search.dart';
import 'package:crm_whatsapp/features/chat/widgets/fullscreen_video.dart';

/// Abre la lista de respuestas rápidas en una hoja encima de lo que haya.
/// Es la única forma de abrirla: la usan el ⚡ de la lista de chats y el
/// "Editar" del selector "/" del chat.
///
/// [catalog] es el de `ChatsScreen`: la lista abre al instante, sin esperar al
/// servidor, y lo que se guarda aparece solo. Es obligatorio porque también
/// dice DÓNDE viven hoy las respuestas de la línea (las suyas o un catálogo
/// compartido con otras líneas): sin él, el editor escribiría en una ruta
/// armada a mano. [initialQuery] abre la lista ya filtrada: desde el chat, lo
/// que el operador estaba buscando.
///
/// El atrás respeta el flujo: con el editor abierto vuelve a la lista; desde
/// la lista cierra la hoja y vuelve al chat tal como estaba.
Future<void> openQuickResponsesEditor(
  BuildContext context, {
  required String accountId,
  required String sessionId,
  required QuickResponsesCatalog catalog,
  String initialQuery = '',
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (_) => QuickResponsesPanel(
      sessionId: sessionId,
      accountId: accountId,
      catalog: catalog,
      initialQuery: initialQuery,
    ),
  );
}

class QuickResponsesPanel extends StatefulWidget {
  final String sessionId;
  final String accountId;
  final QuickResponsesCatalog catalog;
  final String initialQuery;

  const QuickResponsesPanel({
    required this.sessionId,
    required this.accountId,
    required this.catalog,
    this.initialQuery = '',
    super.key,
  });

  @override
  State<QuickResponsesPanel> createState() => _QuickResponsesPanelState();
}

class _QuickResponsesPanelState extends State<QuickResponsesPanel> {
  late TextEditingController _titleController;
  late TextEditingController _textController;
  late TextEditingController _searchController;
  List<Map<String, dynamic>> _quickResponses = [];
  bool _isSaving = false;
  bool _isLoading = true;

  // Vista activa: false = lista, true = editor (estilo WhatsApp iOS)
  bool _showEditor = false;
  // Si es null → estamos creando; si tiene id → editando esa respuesta
  String? _editingId;
  // Snapshot de los valores originales para detectar cambios (habilita Guardar)
  String _origTitle = '';
  String _origText = '';
  QrAttachment _origAttach = QrAttachment.none;
  // El doc crudo que se está editando. Se guarda entero porque al salvar hay
  // que saber qué objetos de Storage tenía antes para borrar los que sobran.
  Map<String, dynamic> _origDoc = const {};

  // El adjunto del editor: imagen O video O documento, nunca dos.
  //
  // La exclusividad no necesita lógica de cruce porque hay un solo slot:
  // elegir cualquier cosa pisa lo que hubiera. Es la misma regla de WhatsApp
  // (un media por mensaje) y la del backend, que manda el primero de
  // `documentUrl > videoUrl > imageUrl` y descarta el resto en silencio.
  //
  // - `_uploadTask` != null → recién elegido y subiendo; `_attach.url` vacía
  // - `_attach.url` con valor → ya está en Storage (subido al elegirlo, o el
  //   que la respuesta tenía guardado)
  QrAttachment _attach = QrAttachment.none;
  // Bytes del recién elegido: preview de la imagen sin bajarla, y su peso.
  Uint8List? _pickedBytes;

  // El archivo se sube apenas se elige, no al tocar "Guardar": el operador
  // escribe el título mientras sube, y guardar es instantáneo.
  //
  // [_stagedRef] es lo subido en esta edición que el doc todavía no
  // referencia. Si se elige otro, se quita o el editor se cierra sin guardar,
  // se borra: no le sirve a nadie. (Cerrar la pestaña a mitad de edición sí
  // deja un huérfano; es raro y pesa poco.)
  UploadTask? _uploadTask;
  double? _uploadProgress;
  Reference? _stagedRef;

  // Id del doc que se edita, o el que va a tener la respuesta nueva. Hace
  // falta antes de guardar porque va en el path del archivo.
  String _docId = '';

  // Dónde se lee y se escribe: las respuestas propias de la línea o el
  // catálogo que comparte. Se fija al abrir, y el editor sólo escribe aquí.
  late QuickResponsesLocation _at;
  // El owner compartió (o dejó de compartir) con el editor abierto: lo que se
  // está editando vive ahora en otra parte. No se guarda, porque un adjunto
  // ya subido quedó en la carpeta vieja y la colección vieja ya no acepta
  // escrituras; al volver a la lista se abre la nueva.
  bool _moved = false;
  // Cuántas líneas usan el catálogo, para un miembro restringido que no las
  // ve todas. null = no hace falta (o todavía no llegó).
  int? _catalogSize;

  final ImagePicker _picker = ImagePicker();

  // Búsqueda en la lista: la misma del selector "/" del chat (título, texto y
  // archivo, sin mayúsculas ni acentos), para que las dos encuentren lo mismo.
  String _searchQuery = '';
  QuickResponseIndex _index = QuickResponseIndex(const []);

  @override
  void initState() {
    super.initState();
    _titleController = TextEditingController();
    _textController = TextEditingController();
    _searchController = TextEditingController(text: widget.initialQuery);
    _searchQuery = widget.initialQuery;
    // Recalcular el estado de "Guardar" mientras se edita
    _titleController.addListener(_onFieldChanged);
    _textController.addListener(_onFieldChanged);
    _searchController.addListener(() {
      setState(() => _searchQuery = _searchController.text);
    });
    _at = widget.catalog.location;
    widget.catalog.addListener(_onCatalog);
    // Revive el listener si murió por un error (el "/" hace lo mismo).
    widget.catalog.start();
    _loadQuickResponses();
    _loadCatalogSize();
  }

  // Sólo para quien no ve todas las líneas: el owner y el acceso total ya las
  // tienen en `catalog.lines`.
  Future<void> _loadCatalogSize() async {
    final doc = _at.catalogDoc;
    if (doc == null || AccountContextService().hasAllSessionsAccess) return;
    final at = _at;
    try {
      final snap = await doc.get();
      final ids = snap.data()?['sessionIds'];
      if (mounted && at == _at) setState(() => _catalogSize = ids is List ? ids.length : null);
    } catch (e) {
      debugPrint('[QuickResponses] No se pudo leer el catálogo compartido: $e');
    }
  }

  // Las respuestas se mudaron y no hay nada a medio editar: se pasa a mostrar
  // las de su nuevo lugar.
  void _adoptLocation() {
    final catalog = widget.catalog;
    setState(() {
      _at = catalog.location;
      _moved = false;
      _catalogSize = null;
      if (catalog.loaded) {
        _setList(catalog.value);
      } else {
        _quickResponses = [];
        _index = QuickResponseIndex(const []);
        _isLoading = true;
      }
    });
    _loadCatalogSize();
  }

  void _setList(List<Map<String, dynamic>> list) {
    _quickResponses = list;
    _index = QuickResponseIndex(list);
    _isLoading = false;
  }

  // El catálogo en vivo cambió (lo que se acaba de guardar, o lo que editó
  // otro dispositivo).
  void _onCatalog() {
    final catalog = widget.catalog;
    if (!mounted) return;
    if (catalog.location != _at) {
      if (!_showEditor) {
        _adoptLocation();
      } else if (!_moved) {
        setState(() => _moved = true);
      }
      return;
    }
    if (!catalog.loaded) return;
    setState(() => _setList(catalog.value));
  }

  void _onFieldChanged() {
    if (_showEditor && mounted) setState(() {});
  }

  Future<void> _loadQuickResponses() async {
    // Con el catálogo ya en memoria no hay nada que esperar.
    final catalog = widget.catalog;
    if (catalog.loaded && catalog.location == _at) {
      if (mounted) setState(() => _setList(catalog.value));
      return;
    }
    final at = _at;
    try {
      final snapshot = await at.collection.orderBy('order', descending: false).get();

      // La hoja pudo cerrarse mientras esperaba; si el catálogo llegó mientras
      // tanto manda él (está en vivo), y si las respuestas se mudaron esto es
      // de la lista vieja.
      if (!mounted || catalog.loaded || at != _at) return;
      setState(() => _setList([
            for (final doc in snapshot.docs) {...doc.data(), 'id': doc.id},
          ]));
    } catch (e) {
      debugPrint('Error loading quick responses: $e');
      if (mounted) setState(() => _isLoading = false);
    }
  }

  // La colección donde viven hoy: las de la línea o el catálogo compartido.
  CollectionReference<Map<String, dynamic>> get _collectionRef => _at.collection;

  // Abre el editor: con qr=null crea una nueva; con qr edita la existente
  void _openEditor([Map<String, dynamic>? qr]) {
    setState(() {
      _editingId = qr?['id'] as String?;
      // doc() genera el id sin escribir nada: la respuesta nueva lo necesita
      // ya, porque su adjunto se sube antes de guardar.
      _docId = _editingId ?? _collectionRef.doc().id;
      _origTitle = qr?['title'] as String? ?? '';
      _origText = qr?['text'] as String? ?? '';
      _origDoc = qr ?? const {};
      // Un doc legacy puede traer imagen Y documento a la vez. attachmentFromDoc
      // resuelve cuál es "el" adjunto con la misma prioridad que usaría el
      // backend al enviarlo, para que el editor muestre lo que realmente sale.
      _origAttach = attachmentFromDoc(_origDoc);

      _titleController.text = _origTitle;
      _textController.text = _origText;
      _attach = _origAttach;
      _pickedBytes = null;
      _showEditor = true;
    });
  }

  // Vuelve a la lista descartando el estado del editor, incluido lo subido y
  // no guardado.
  void _closeEditor() {
    _discardStaged();
    setState(() {
      _showEditor = false;
      _editingId = null;
      _docId = '';
      _titleController.clear();
      _textController.clear();
      _origDoc = const {};
      _origAttach = QrAttachment.none;
      _attach = QrAttachment.none;
      _pickedBytes = null;
    });
    if (_moved) _adoptLocation();
  }

  // Guardar habilitado solo si es válido y (al editar) hay cambios reales.
  // Así "si no hay cambios, no pasa nada" → el botón queda inactivo.
  bool get _canSave {
    if (_moved) return false;
    // Mientras el adjunto sube todavía no hay URL que guardar.
    if (_uploadTask != null) return false;
    final title = _titleController.text.trim();
    final text = _textController.text.trim();
    final isValid = title.isNotEmpty && (text.isNotEmpty || _attach.isNotEmpty);
    if (!isValid) return false;
    if (_editingId == null) return true; // crear: cualquier contenido válido
    // editar: exige al menos un cambio real respecto al original
    final attachChanged =
        _attach.kind != _origAttach.kind || _attach.url != _origAttach.url;
    return title != _origTitle || text != _origText || attachChanged;
  }

  // Un path nuevo por cada archivo subido: `<docId>-<ms>.<ext>`. No puede ser
  // uno fijo por respuesta porque el archivo se sube al elegirlo, antes de
  // "Guardar": sobre el path fijo pisaría el que la respuesta guardada está
  // usando, y "Cancelar" la dejaría rota. El reemplazado se borra al guardar
  // (orphanAttachmentUrls). La carpeta sale de la ubicación (la de la línea o
  // la del catálogo compartido, que vive fuera de la carpeta de la sesión
  // para que eliminar una línea no se lleve los adjuntos de las demás).
  //
  // La extensión es la del archivo real: si fuera fija, un png subido desde la
  // web quedaría servido como .jpg y un video como un archivo sin tipo.
  Reference _attachRef(String ext) => FirebaseStorage.instance.ref(
        '${_at.storageFolder}/'
        '$_docId-${DateTime.now().millisecondsSinceEpoch}.${ext.isNotEmpty ? ext : 'bin'}',
      );

  String _megabytes(int bytes) => (bytes / (1024 * 1024)).toStringAsFixed(1);

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  // Rechaza lo que no entra, diciendo cuánto pesa y cuánto cabe: con sólo el
  // límite el operador no sabe si le sobra un poco o si eligió el archivo
  // equivocado. Se usa antes de leer el archivo y sobre los bytes leídos.
  bool _fits(int size, String what) {
    if (size <= maxAttachmentBytes) return true;
    _toast('$what pesa ${_megabytes(size)} MB y el límite es '
        '$maxAttachmentMegabytes MB');
    return false;
  }

  // Pone el adjunto elegido en el slot, pisando el que hubiera, y lo empieza a
  // subir ya.
  void _setPicked(QrAttachKind kind, Uint8List bytes, String name) {
    if (!mounted) return;
    _discardStaged();

    final ext = fileExtension(name);
    final mime = mimeForExtension(ext, fallback: _defaultMime(kind));
    final ref = _attachRef(ext);
    final task = ref.putData(bytes, SettableMetadata(contentType: mime));

    setState(() {
      _attach = QrAttachment(kind: kind, name: name, mimeType: mime);
      _pickedBytes = bytes;
      _uploadTask = task;
      _uploadProgress = 0;
      _stagedRef = ref;
    });

    task.snapshotEvents.listen(
      (s) {
        if (!mounted || _uploadTask != task || s.totalBytes <= 0) return;
        setState(() => _uploadProgress = s.bytesTransferred / s.totalBytes);
      },
      // El error lo atiende _finishUpload. Sin este handler, cancelar una
      // subida saldría como error no capturado.
      onError: (_) {},
    );
    _finishUpload(task, ref);
  }

  // Espera la subida y deja su URL en el slot.
  //
  // Si mientras tanto se eligió otro archivo o se cerró el editor,
  // `_uploadTask` ya no es esta tarea: el archivo quedó sin dueño y se borra.
  // Eso cubre la subida que terminó justo antes de que la cancelaran.
  Future<void> _finishUpload(UploadTask task, Reference ref) async {
    try {
      await task;
      final url = await ref.getDownloadURL();
      if (!mounted || _uploadTask != task) {
        ref.delete().ignore();
        return;
      }
      setState(() {
        _attach = QrAttachment(
          kind: _attach.kind,
          url: url,
          name: _attach.name,
          mimeType: _attach.mimeType,
        );
        _uploadTask = null;
        _uploadProgress = null;
      });
    } catch (e) {
      // Cancelada a propósito (otro archivo, Quitar, Cancelar): nada que avisar.
      if (!mounted || _uploadTask != task) return;
      // Falló de verdad: vuelve lo que la respuesta tenía guardado.
      _discardStaged();
      setState(() {
        _attach = _origAttach;
        _pickedBytes = null;
      });
      _toast('No se pudo subir el archivo: $e');
    }
  }

  // Suelta lo subido en esta edición que el doc todavía no referencia: cancela
  // la subida si sigue en curso y borra el archivo si ya llegó. No llama a
  // setState porque también corre en dispose().
  void _discardStaged() {
    _uploadTask?.cancel().ignore();
    _stagedRef?.delete().ignore();
    _uploadTask = null;
    _uploadProgress = null;
    _stagedRef = null;
  }

  // Elige una imagen de la galería. image_picker ya redimensiona y recomprime
  // (maxWidth 1600 / quality 80) → archivo liviano sin librería extra.
  Future<void> _pickImage() async {
    try {
      final picked = await _picker.pickImage(
        source: ImageSource.gallery,
        maxWidth: 1600,
        imageQuality: 80,
      );
      if (picked == null) return;

      if (!_fits(await picked.length(), 'La imagen')) return;
      final bytes = await picked.readAsBytes();
      // Confirmar el peso real aunque el selector haya informado otro tamaño.
      if (!_fits(bytes.length, 'La imagen')) return;

      _setPicked(QrAttachKind.image, bytes, picked.name);
    } catch (e) {
      _toast('No se pudo cargar la imagen: $e');
    }
  }

  // Elige un video de la galería.
  //
  // Va SIN `maxDuration` y sin recomprimir a propósito: Baileys sube a
  // WhatsApp exactamente los bytes que le damos, así que no tocar el archivo
  // es lo que hace que el cliente reciba el video en su calidad original. No
  // hay un flag "HD" que activar — hay un original que no hay que estropear.
  Future<void> _pickVideo() async {
    try {
      final picked = await _picker.pickVideo(source: ImageSource.gallery);
      if (picked == null) return;

      if (!_fits(await picked.length(), 'El video')) return;
      final bytes = await picked.readAsBytes();
      if (!_fits(bytes.length, 'El video')) return;

      _setPicked(QrAttachKind.video, bytes, picked.name);
    } catch (e) {
      _toast('No se pudo cargar el video: $e');
    }
  }

  // Validación de seguridad: rechazar tipos peligrosos
  bool _isSafeFileType(String ext) {
    final dangerous = {'exe', 'bat', 'cmd', 'com', 'scr', 'vbs', 'js', 'jar', 'app', 'deb', 'rpm'};
    return !dangerous.contains(ext.toLowerCase());
  }

  Future<void> _pickDocument() async {
    try {
      final f = await FilePicker.pickFile();
      if (f == null) return;

      if (!_fits(await f.length(), 'El documento')) return;
      final bytes = await f.readAsBytes();
      if (!_fits(bytes.length, 'El documento')) return;

      final ext = fileExtension(f.name);
      if (!_isSafeFileType(ext)) {
        _toast('Tipo de archivo no permitido: .$ext');
        return;
      }

      _setPicked(QrAttachKind.document, bytes, f.name);
    } catch (e) {
      _toast('Error al cargar documento: $e');
    }
  }

  // Quita el adjunto del editor. Lo recién subido se borra ya; el que la
  // respuesta tenía guardado, recién al guardar.
  void _removeAttachment() {
    _discardStaged();
    setState(() {
      _attach = QrAttachment.none;
      _pickedBytes = null;
    });
  }

  // Lo que se editaba ya no vive donde el editor iba a escribir.
  bool _guardMoved() {
    if (!_moved && widget.catalog.location == _at) return false;
    if (!_moved) setState(() => _moved = true);
    _toast('Las respuestas de esta línea acaban de cambiar de lugar. Cancela y vuelve a abrirla.');
    return true;
  }

  Future<void> _saveQuickResponse() async {
    if (_guardMoved()) return;
    final title = _titleController.text.trim();
    final text = _textController.text.trim();

    setState(() => _isSaving = true);

    try {
      final isEditing = _editingId != null;
      final docRef = _collectionRef.doc(_docId);
      // El adjunto ya está en Storage: se subió al elegirlo, y "Guardar" no se
      // habilita hasta que termina (_canSave).
      final attach = _attach;

      final data = {
        'title': title,
        'text': text,
        ...attachmentFields(attach),
      };
      if (isEditing) {
        await docRef.update(data);
      } else {
        await docRef.set({
          ...data,
          'id': _docId,
          'order': _quickResponses.length,
          'createdAt': FieldValue.serverTimestamp(),
        });
      }
      // Lo subido ya es del doc: cerrar el editor no lo tiene que borrar.
      _stagedRef = null;

      // Recién con el doc ya escrito: si el borrado falla, lo peor que queda
      // es un archivo de más, no una respuesta apuntando a un archivo muerto.
      await _deleteStorageObjects(orphanAttachmentUrls(_origDoc, attach));

      await _loadQuickResponses();

      if (mounted) {
        _closeEditor();
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              isEditing ? 'Respuesta rápida actualizada' : 'Respuesta rápida agregada',
            ),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Error: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
  }

  // Borra objetos de Storage por su URL de descarga. Nunca es crítico: un
  // archivo huérfano no rompe nada, y frenar el guardado por eso sí.
  Future<void> _deleteStorageObjects(Iterable<String> urls) async {
    for (final url in urls) {
      try {
        await FirebaseStorage.instance.refFromURL(url).delete();
      } catch (_) {
        // URL externa legacy (no es de nuestro bucket), archivo ya borrado o
        // sin permiso → seguimos.
      }
    }
  }

  // El MIME con el que subir cuando la extensión no está en la tabla. Importa
  // sobre todo para el video: con el genérico, WhatsApp lo trataría como
  // archivo adjunto en vez de reproducirlo.
  String _defaultMime(QrAttachKind kind) => switch (kind) {
        QrAttachKind.image => 'image/jpeg',
        QrAttachKind.video => 'video/mp4',
        QrAttachKind.document || QrAttachKind.none => 'application/octet-stream',
      };

  // Confirma antes de borrar (acción destructiva, estilo WhatsApp)
  Future<void> _confirmDelete() async {
    final id = _editingId;
    if (id == null || _guardMoved()) return;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: surfaceDark,
        title: const Text('Eliminar respuesta', style: TextStyle(color: white)),
        content: const Text(
          '¿Seguro que quieres eliminar esta respuesta rápida? Esta acción no se puede deshacer.',
          style: TextStyle(color: lightText),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancelar', style: TextStyle(color: lightText)),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Eliminar', style: TextStyle(color: Colors.red)),
          ),
        ],
      ),
    );

    if (confirmed != true) return;

    try {
      // Borrar también el adjunto en Storage. Antes sólo se limpiaba la
      // imagen, así que cada respuesta con documento dejaba un huérfano.
      await _deleteStorageObjects(
        orphanAttachmentUrls(_origDoc, QrAttachment.none),
      );
      await _collectionRef.doc(id).delete();
      await _loadQuickResponses();
      if (mounted) {
        _closeEditor();
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Respuesta rápida eliminada')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Error: $e')),
        );
      }
    }
  }

  @override
  void dispose() {
    // Cerrar el panel a mitad de edición es cancelar: lo subido y no guardado
    // se borra. Con un guardado en vuelo no se toca, porque el doc puede estar
    // apuntándole ya.
    if (!_isSaving) _discardStaged();
    widget.catalog.removeListener(_onCatalog);
    _titleController.dispose();
    _textController.dispose();
    _searchController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Sheet alto para sensación full-screen estilo iOS, con la identidad
    // visual de WhatHero (fondo navy, no el negro por defecto del sheet)
    final height = MediaQuery.of(context).size.height * 0.9;
    // El atrás (Android, navegador, tocar fuera de la hoja) sube un nivel:
    // del editor a la lista, y de la lista al chat. Antes cerraba la hoja
    // entera desde el editor y se perdía lo escrito. Mientras guarda no hace
    // nada: cerrar el editor borraría el adjunto que el doc está por usar.
    // (Arrastrar la hoja hacia abajo sí la cierra: es un gesto deliberado.)
    return PopScope(
      canPop: !_showEditor,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _showEditor && !_isSaving) _closeEditor();
      },
      child: Container(
        height: height,
        decoration: const BoxDecoration(
          color: darkBg,
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
        clipBehavior: Clip.antiAlias,
        child: AnimatedSwitcher(
          duration: const Duration(milliseconds: 220),
          child: _showEditor ? _buildEditor() : _buildList(),
        ),
      ),
    );
  }

  // ────────────────────────────── Vista lista ──────────────────────────────
  Widget _buildList() {
    return Column(
      key: const ValueKey('list'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _grabHandle(),
        // Header: cerrar · título · botón "+" sutil para crear
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 4, 8, 4),
          child: Row(
            children: [
              IconButton(
                onPressed: () => Navigator.pop(context),
                icon: const Icon(Icons.close, color: lightText),
                tooltip: 'Cerrar',
              ),
              const Expanded(
                child: Text(
                  'Respuestas rápidas',
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.bold,
                    color: white,
                  ),
                ),
              ),
              IconButton(
                onPressed: () => _openEditor(),
                icon: const Icon(Icons.add, color: primaryAqua),
                tooltip: 'Crear respuesta',
              ),
            ],
          ),
        ),
        Divider(color: primaryAqua.withValues(alpha: 0.1), height: 1),
        _shareStrip(),
        Expanded(
          child: _isLoading
              ? const Center(child: CircularProgressIndicator())
              : _quickResponses.isEmpty
                  ? _emptyState()
                  : ListView(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      children: [
                        _instructions(),
                        _searchBar(),
                        ..._buildResponseTiles(),
                      ],
                    ),
        ),
      ],
    );
  }

  Widget _searchBar() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
      child: TextField(
        controller: _searchController,
        style: const TextStyle(color: white),
        decoration: InputDecoration(
          hintText: 'Buscar respuestas...',
          hintStyle: TextStyle(color: lightText.withValues(alpha: 0.5)),
          prefixIcon: Icon(Icons.search, color: lightText.withValues(alpha: 0.5)),
          suffixIcon: _searchQuery.isNotEmpty
              ? IconButton(
                  icon: Icon(Icons.clear, color: lightText.withValues(alpha: 0.5)),
                  onPressed: () {
                    _searchController.clear();
                    setState(() => _searchQuery = '');
                  },
                )
              : null,
          filled: true,
          fillColor: surfaceDark.withValues(alpha: 0.5),
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: BorderSide(color: primaryAqua.withValues(alpha: 0.1)),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(12),
            borderSide: BorderSide(color: primaryAqua.withValues(alpha: 0.1)),
          ),
          contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        ),
      ),
    );
  }

  // ──────────────────────── Compartir con otras líneas ────────────────────────

  // «A» y «B»: con quién comparte esta línea. Vacío si no comparte (un
  // catálogo de una sola línea cuenta como sin compartir).
  String _sharedLabel(List<QuickResponsesLine> lines) {
    final others = sharedLines(_at, widget.sessionId, lines);
    final size = _catalogSize;
    final hidden = size == null ? 0 : math.max(0, size - 1 - others.length);
    return sharedWithLabel([for (final l in others) l.name], hidden: hidden);
  }

  // Arriba de la lista: con quién se comparte, y para el owner la entrada a
  // compartir. También con la lista vacía: una línea nueva es justo la que
  // quiere usar las respuestas de otra.
  Widget _shareStrip() {
    return ValueListenableBuilder<List<QuickResponsesLine>>(
      valueListenable: widget.catalog.lines,
      builder: (context, lines, _) {
        final label = _sharedLabel(lines);
        final isOwner = AccountContextService().isOwner;
        final hasOtherLines = lines.any((l) => l.id != widget.sessionId);
        if (label.isEmpty && !(isOwner && hasOtherLines)) return const SizedBox.shrink();
        return Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 8, 0),
          child: Row(
            children: [
              Icon(label.isEmpty ? Icons.link_off : Icons.link, size: 18, color: primaryAqua),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  label.isEmpty ? 'Úsalas también en tus otras líneas' : 'Compartidas con $label',
                  style: const TextStyle(color: lightText, fontSize: 13),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (isOwner)
                TextButton(
                  onPressed: () => showShareQuickResponsesSheet(
                    context,
                    accountId: widget.accountId,
                    sessionId: widget.sessionId,
                    catalog: widget.catalog,
                  ),
                  child: Text(
                    label.isEmpty ? 'Compartir' : 'Gestionar',
                    style: const TextStyle(color: primaryAqua, fontWeight: FontWeight.w600),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  Widget _notice(IconData icon, String text, {Color color = primaryAqua}) {
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: color.withValues(alpha: 0.25)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 16, color: color),
          const SizedBox(width: 8),
          Expanded(
            child: Text(text, style: const TextStyle(color: lightText, fontSize: 13, height: 1.35)),
          ),
        ],
      ),
    );
  }

  // Bloque de instrucciones de uso (cómo disparar una respuesta rápida)
  Widget _instructions() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 16),
      child: Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: primaryAqua.withValues(alpha: 0.06),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: primaryAqua.withValues(alpha: 0.15)),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.lightbulb_outline, size: 18, color: primaryAqua.withValues(alpha: 0.8)),
            const SizedBox(width: 10),
            Expanded(
              child: RichText(
                text: TextSpan(
                  style: TextStyle(
                    color: lightText.withValues(alpha: 0.85),
                    fontSize: 13,
                    height: 1.4,
                  ),
                  children: const [
                    TextSpan(text: 'Para usar una respuesta, escribe '),
                    TextSpan(
                      text: '"/"',
                      style: TextStyle(color: primaryAqua, fontWeight: FontWeight.w700),
                    ),
                    TextSpan(text: ' en el chat y elige una de la lista. '
                        'Toca cualquier respuesta de abajo para editarla, o '),
                    TextSpan(
                      text: '"+"',
                      style: TextStyle(color: primaryAqua, fontWeight: FontWeight.w700),
                    ),
                    TextSpan(text: ' para crear una nueva.'),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // Construye las filas con separadores entre ellas, filtrando por búsqueda
  List<Widget> _buildResponseTiles() {
    final filtered = [
      for (final match in _index.search(_searchQuery)) match.response,
    ];

    if (filtered.isEmpty && _searchQuery.trim().isNotEmpty) {
      return [
        Padding(
          padding: const EdgeInsets.all(40),
          child: Column(
            children: [
              Icon(Icons.search_off, size: 40, color: primaryAqua.withValues(alpha: 0.3)),
              const SizedBox(height: 12),
              Text(
                'No se encontraron respuestas',
                style: TextStyle(color: lightText.withValues(alpha: 0.6)),
              ),
            ],
          ),
        ),
      ];
    }

    final tiles = <Widget>[];
    for (var i = 0; i < filtered.length; i++) {
      if (i > 0) {
        tiles.add(Divider(
          color: primaryAqua.withValues(alpha: 0.08),
          height: 1,
          indent: 20,
          endIndent: 20,
        ));
      }
      tiles.add(_responseTile(filtered[i]));
    }
    return tiles;
  }

  Widget _responseTile(Map<String, dynamic> qr) {
    final title = qr['title'] as String? ?? '';
    final text = qr['text'] as String? ?? '';
    final attach = attachmentFromDoc(qr);

    // Preview: el texto si existe, si no el tipo de adjunto
    final preview = text.isNotEmpty ? text : _attachLabel(attach.kind);

    return InkWell(
      onTap: () => _openEditor(qr),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: const TextStyle(
                      color: white,
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  if (preview.isNotEmpty || attach.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 3),
                      child: Row(
                        children: [
                          if (attach.isNotEmpty) ...[
                            Icon(_attachIcon(attach.kind, outlined: true),
                                size: 13, color: lightText.withValues(alpha: 0.6)),
                            const SizedBox(width: 4),
                          ],
                          Expanded(
                            child: Text(
                              preview,
                              style: TextStyle(
                                color: lightText.withValues(alpha: 0.7),
                                fontSize: 13,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            Icon(Icons.chevron_right, color: lightText.withValues(alpha: 0.4), size: 22),
          ],
        ),
      ),
    );
  }

  Widget _emptyState() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.flash_on, size: 48, color: primaryAqua.withValues(alpha: 0.4)),
            const SizedBox(height: 16),
            const Text(
              'Aún no tienes respuestas rápidas',
              textAlign: TextAlign.center,
              style: TextStyle(color: white, fontSize: 16, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 8),
            Text(
              'Crea plantillas reutilizables para responder más rápido. Úsalas escribiendo "/" en el chat.',
              textAlign: TextAlign.center,
              style: TextStyle(color: lightText.withValues(alpha: 0.7), fontSize: 13),
            ),
            const SizedBox(height: 20),
            ElevatedButton.icon(
              onPressed: () => _openEditor(),
              icon: const Icon(Icons.add, color: darkBg, size: 20),
              label: const Text('Crear respuesta',
                  style: TextStyle(color: darkBg, fontWeight: FontWeight.w600)),
              style: ElevatedButton.styleFrom(
                backgroundColor: primaryAqua,
                padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ────────────────────────────── Vista editor ─────────────────────────────
  Widget _buildEditor() {
    final isEditing = _editingId != null;
    return Column(
      key: const ValueKey('editor'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _grabHandle(),
        // Header iOS: Cancelar · título · Guardar
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          child: Row(
            children: [
              TextButton(
                onPressed: _isSaving ? null : _closeEditor,
                child: const Text('Cancelar', style: TextStyle(color: lightText)),
              ),
              Expanded(
                child: Text(
                  isEditing ? 'Editar respuesta' : 'Nueva respuesta',
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.bold,
                    color: white,
                  ),
                ),
              ),
              TextButton(
                onPressed: (_canSave && !_isSaving) ? _saveQuickResponse : null,
                child: _isSaving
                    ? const SizedBox(
                        height: 16,
                        width: 16,
                        child: CircularProgressIndicator(strokeWidth: 2, color: primaryAqua),
                      )
                    : Text(
                        'Guardar',
                        style: TextStyle(
                          color: _canSave ? primaryAqua : lightText.withValues(alpha: 0.4),
                          fontWeight: FontWeight.w600,
                        ),
                      ),
              ),
            ],
          ),
        ),
        Divider(color: primaryAqua.withValues(alpha: 0.1), height: 1),
        if (_moved)
          _notice(
            Icons.sync_problem,
            'Las respuestas de esta línea se acaban de compartir o de dejar de '
            'compartir. Cancela y vuelve a abrir la respuesta para editarla '
            'donde vive ahora.',
            color: Colors.orangeAccent,
          )
        else
          ValueListenableBuilder<List<QuickResponsesLine>>(
            valueListenable: widget.catalog.lines,
            builder: (context, lines, _) {
              final label = _sharedLabel(lines);
              if (label.isEmpty) return const SizedBox.shrink();
              return _notice(Icons.link, 'Compartida: el cambio se ve también en $label.');
            },
          ),
        Expanded(
          child: SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(
              20, 20, 20, 20 + MediaQuery.of(context).viewInsets.bottom,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _fieldLabel('Título'),
                _textField(
                  controller: _titleController,
                  hint: 'Ej: Menú de servicios',
                ),
                const SizedBox(height: 20),
                _fieldLabel('Mensaje'),
                _textField(
                  controller: _textController,
                  hint: 'Mensaje o caption del adjunto',
                  maxLines: 4,
                ),
                const SizedBox(height: 20),
                _fieldLabel('Adjunto (opcional)'),
                _attachmentField(),
                // Eliminar solo tiene sentido al editar una existente
                if (isEditing) ...[
                  const SizedBox(height: 32),
                  SizedBox(
                    width: double.infinity,
                    child: OutlinedButton.icon(
                      onPressed: _confirmDelete,
                      icon: const Icon(Icons.delete_outline, color: Colors.red, size: 20),
                      label: const Text('Eliminar',
                          style: TextStyle(color: Colors.red, fontWeight: FontWeight.w600)),
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(vertical: 14),
                        side: BorderSide(color: Colors.red.withValues(alpha: 0.4)),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ],
    );
  }

  // ────────────────────────────── Helpers UI ───────────────────────────────

  String _attachLabel(QrAttachKind kind) => switch (kind) {
        QrAttachKind.image => 'Imagen',
        QrAttachKind.video => 'Video',
        QrAttachKind.document => 'Documento',
        QrAttachKind.none => '',
      };

  IconData _attachIcon(QrAttachKind kind, {bool outlined = false}) =>
      switch (kind) {
        QrAttachKind.image =>
          outlined ? Icons.image_outlined : Icons.image_rounded,
        QrAttachKind.video =>
          outlined ? Icons.videocam_outlined : Icons.videocam_rounded,
        QrAttachKind.document =>
          outlined ? Icons.description_outlined : Icons.description,
        QrAttachKind.none => Icons.attach_file,
      };

  // La sección de adjunto: un solo slot.
  //
  // Sin adjunto se ven las tres opciones; con uno elegido se ve sólo ése. Esa
  // es toda la explicación de la exclusividad — no hace falta un texto que
  // diga "sólo puedes elegir uno" si nunca hay dos casillas abiertas.
  Widget _attachmentField() =>
      _attach.isEmpty ? _attachmentChooser() : _attachmentPreview();

  Widget _attachmentChooser() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: _attachOption(
                icon: Icons.add_photo_alternate_outlined,
                label: 'Imagen',
                onTap: _pickImage,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: _attachOption(
                icon: Icons.video_call_outlined,
                label: 'Video',
                onTap: _pickVideo,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: _attachOption(
                icon: Icons.upload_file_outlined,
                label: 'Documento',
                onTap: _pickDocument,
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Text(
            // El video es el único que se manda tal cual, y conviene decirlo:
            // es lo que hace que llegue en la calidad original.
            'Imagen, video y documento hasta $maxAttachmentMegabytes MB · '
            'El video se envía sin recomprimir',
            style: TextStyle(color: lightText.withValues(alpha: 0.5), fontSize: 11),
          ),
        ),
      ],
    );
  }

  Widget _attachOption({
    required IconData icon,
    required String label,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 18),
        decoration: BoxDecoration(
          color: darkBg.withValues(alpha: 0.3),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: primaryAqua.withValues(alpha: 0.2)),
        ),
        child: Column(
          children: [
            Icon(icon, size: 26, color: primaryAqua.withValues(alpha: 0.7)),
            const SizedBox(height: 6),
            Text(
              label,
              style: const TextStyle(
                color: primaryAqua,
                fontWeight: FontWeight.w600,
                fontSize: 12,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _attachmentPreview() {
    // "Cambiar" reabre el picker del mismo tipo; para cambiar de tipo se quita
    // primero y vuelven a aparecer las tres opciones.
    final repick = switch (_attach.kind) {
      QrAttachKind.image => _pickImage,
      QrAttachKind.video => _pickVideo,
      QrAttachKind.document || QrAttachKind.none => _pickDocument,
    };

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (_attach.kind == QrAttachKind.image) _imagePreview() else _fileCard(),
        const SizedBox(height: 8),
        Row(
          children: [
            TextButton.icon(
              onPressed: repick,
              icon: const Icon(Icons.swap_horiz, size: 18, color: primaryAqua),
              label: const Text('Cambiar', style: TextStyle(color: primaryAqua)),
            ),
            TextButton.icon(
              onPressed: _removeAttachment,
              icon: const Icon(Icons.delete_outline, size: 18, color: Colors.red),
              label: const Text('Quitar', style: TextStyle(color: Colors.red)),
            ),
          ],
        ),
      ],
    );
  }

  Widget _imagePreview() {
    return ClipRRect(
      borderRadius: BorderRadius.circular(12),
      child: SizedBox(
        width: double.infinity,
        height: 180,
        child: Stack(
          fit: StackFit.expand,
          children: [
            _pickedBytes != null
                ? Image.memory(_pickedBytes!, fit: BoxFit.cover)
                : Image.network(
                    _attach.url,
                    fit: BoxFit.cover,
                    errorBuilder: (_, __, ___) => Container(
                      color: surfaceDark,
                      child: Icon(Icons.broken_image_outlined,
                          color: lightText.withValues(alpha: 0.5), size: 40),
                    ),
                  ),
            if (_uploadTask != null)
              Align(alignment: Alignment.bottomCenter, child: _uploadBar()),
          ],
        ),
      ),
    );
  }

  // Tarjeta para video y documento: icono, nombre, tamaño y, mientras sube,
  // el progreso.
  //
  // Un video ya subido se reproduce con un tap, también antes de guardar. Es
  // la única forma de confirmar que la plantilla es el video correcto: el
  // nombre del archivo no alcanza cuando son "IMG_4821.mov" e "IMG_4822.mov".
  Widget _fileCard() {
    final uploading = _uploadTask != null;
    final playable = _attach.kind == QrAttachKind.video && _attach.url.isNotEmpty;
    final subtitle = uploading
        ? 'Subiendo… ${((_uploadProgress ?? 0) * 100).round()}%'
        : [
            if (_pickedBytes != null) '${_megabytes(_pickedBytes!.length)} MB',
            if (playable) 'Toca para reproducir',
          ].join(' · ');

    return InkWell(
      onTap: playable ? _playAttachedVideo : null,
      borderRadius: BorderRadius.circular(12),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
        decoration: BoxDecoration(
          color: surfaceDark.withValues(alpha: 0.6),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: primaryAqua.withValues(alpha: 0.2)),
        ),
        child: Column(
          children: [
            Row(
              children: [
                Icon(_attachIcon(_attach.kind),
                    size: 24, color: primaryAqua.withValues(alpha: 0.7)),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _attach.name.isNotEmpty
                            ? _attach.name
                            : _attachLabel(_attach.kind),
                        style: const TextStyle(
                            color: white, fontWeight: FontWeight.w600, fontSize: 13),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      const SizedBox(height: 2),
                      Text(
                        subtitle.isNotEmpty ? subtitle : _attachLabel(_attach.kind),
                        style: TextStyle(
                            color: lightText.withValues(alpha: 0.6), fontSize: 11),
                      ),
                    ],
                  ),
                ),
                if (playable)
                  Icon(Icons.play_circle_outline,
                      size: 26, color: primaryAqua.withValues(alpha: 0.8)),
              ],
            ),
            if (uploading) ...[
              const SizedBox(height: 10),
              _uploadBar(),
            ],
          ],
        ),
      ),
    );
  }

  // Barra de la subida en curso. "Guardar" se habilita cuando llega al final.
  Widget _uploadBar() => LinearProgressIndicator(
        value: _uploadProgress,
        minHeight: 3,
        color: primaryAqua,
        backgroundColor: primaryAqua.withValues(alpha: 0.15),
      );

  void _playAttachedVideo() {
    Navigator.of(context).push(
      PageRouteBuilder(
        opaque: false,
        barrierColor: Colors.black,
        pageBuilder: (_, __, ___) => FullscreenVideo(url: _attach.url, loop: false),
      ),
    );
  }

  Widget _grabHandle() => Padding(
        padding: const EdgeInsets.only(top: 10, bottom: 4),
        child: Center(
          child: Container(
            width: 40,
            height: 4,
            decoration: BoxDecoration(
              color: lightText.withValues(alpha: 0.3),
              borderRadius: BorderRadius.circular(2),
            ),
          ),
        ),
      );

  Widget _fieldLabel(String text) => Padding(
        padding: const EdgeInsets.only(bottom: 8, left: 4),
        child: Text(
          text,
          style: const TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w600,
            color: lightText,
          ),
        ),
      );

  Widget _textField({
    required TextEditingController controller,
    required String hint,
    int maxLines = 1,
  }) {
    return TextField(
      controller: controller,
      maxLines: maxLines,
      style: const TextStyle(color: white),
      decoration: InputDecoration(
        hintText: hint,
        hintStyle: TextStyle(color: lightText.withValues(alpha: 0.5)),
        filled: true,
        fillColor: darkBg.withValues(alpha: 0.3),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: primaryAqua.withValues(alpha: 0.2)),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(color: primaryAqua.withValues(alpha: 0.2)),
        ),
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      ),
    );
  }
}
