import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:crm_whatsapp/core.dart';
import 'package:crm_whatsapp/core/utils/contact_photo.dart';
import 'package:crm_whatsapp/core/utils/phone_input.dart';
import 'package:crm_whatsapp/core/widgets/contact_avatar.dart';
import 'package:crm_whatsapp/features/chat/widgets/fullscreen_image.dart';
import 'package:crm_whatsapp/features/chat/widgets/label_chip.dart';
import 'package:crm_whatsapp/features/chat/widgets/labels_selector_sheet.dart';
import 'package:crm_whatsapp/features/chat/widgets/note_editor_dialog.dart';

// Info del contacto. Ocupa toda la altura: en móvil como hoja a pantalla
// completa y en escritorio como panel a la derecha del chat (o encima de él si
// no cabe al lado). Quien lo abre decide cómo se cierra, igual que la bandeja
// del equipo.
class ContactInfoPanel extends StatelessWidget {
  final String phoneNumber;
  final String sessionId;
  final String accountId;
  final VoidCallback onClose;
  final IconData closeIcon;

  const ContactInfoPanel({
    required this.phoneNumber,
    required this.sessionId,
    required this.accountId,
    required this.onClose,
    required this.closeIcon,
    super.key,
  });

  @override
  Widget build(BuildContext context) {
    // Scaffold propio para que el aviso "Número copiado" se vea: un SnackBar
    // sólo se pinta en los Scaffold raíz, y en móvil el de la pantalla del
    // chat queda tapado por esta hoja a pantalla completa.
    return Scaffold(
      backgroundColor: Colors.transparent,
      body: Container(
        decoration: BoxDecoration(
          color: surfaceDark,
          border: Border(
            left: BorderSide(color: primaryAqua.withValues(alpha: 0.1)),
          ),
        ),
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 8, 16, 8),
              child: Row(
                children: [
                  IconButton(
                    icon: Icon(closeIcon, size: 20),
                    color: lightText,
                    tooltip: 'Cerrar',
                    onPressed: onClose,
                  ),
                  const SizedBox(width: 4),
                  const Text(
                    'Info. del contacto',
                    style: TextStyle(
                      color: white,
                      fontWeight: FontWeight.w700,
                      fontSize: 16,
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: StreamBuilder<DocumentSnapshot>(
                stream: FirebaseFirestore.instance
                    .collection(accountsCollection)
                    .doc(accountId)
                    .collection('whatsapp_sessions')
                    .doc(sessionId)
                    .collection('chats')
                    .doc(phoneNumber)
                    .snapshots(),
                builder: (context, snapshot) {
                  if (!snapshot.hasData) {
                    return const Center(child: CircularProgressIndicator());
                  }

                  final chatData =
                      snapshot.data!.data() as Map<String, dynamic>?;
                  // Nombre de agenda: el backend sólo guarda `contact.name`,
                  // nunca el pushName. Vacío si no lo tenemos agregado.
                  final contactName =
                      (chatData?['contactName'] as String? ?? '').trim();
                  final assignedIds =
                      ((chatData?['labelIds'] as List?) ?? const [])
                          .whereType<String>()
                          .toList();
                  final note = (chatData?['note'] as String? ?? '').trim();

                  return ListView(
                    padding: const EdgeInsets.fromLTRB(24, 8, 24, 32),
                    children: [
                      ContactInfoHeader(
                        phoneNumber: phoneNumber,
                        contactName: contactName,
                        remoteJid: chatData?['remoteJid'] as String?,
                        photo: contactPhotoOf(
                          chatData: chatData,
                          root: accountsCollection,
                          accountId: accountId,
                          sessionId: sessionId,
                          chatId: phoneNumber,
                        ),
                      ),
                      const SizedBox(height: 32),
                      // Nota y etiquetas van arriba: es lo que se viene a
                      // editar aquí sin tener que volver a la lista.
                      _NoteSection(
                        accountId: accountId,
                        sessionId: sessionId,
                        phoneNumber: phoneNumber,
                        note: note,
                      ),
                      const SizedBox(height: 24),
                      // Sección de etiquetas asignadas. Lee el catálogo de
                      // la sesión y resuelve los IDs guardados en el chat.
                      _LabelsSection(
                        accountId: accountId,
                        sessionId: sessionId,
                        phoneNumber: phoneNumber,
                        assignedIds: assignedIds,
                      ),
                    ],
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Avatar + nombre de agenda (si lo hay) + número. Cada uno copia lo suyo:
/// tocar el nombre copia el nombre y tocar el número copia el número.
/// Público sólo para sus tests (`test/contact_info_header_test.dart`).
class ContactInfoHeader extends StatelessWidget {
  final String phoneNumber;
  final String contactName;

  /// El JID con el que WhatsApp entrega los mensajes de este chat. Dice si el
  /// id del chat es un teléfono o un LID sin resolver (ver [phoneToCopy]).
  final String? remoteJid;

  /// La foto de perfil, si el contacto la tiene visible. Tocarla la abre
  /// grande; sin ella el avatar es la inicial y no hace nada.
  final ContactPhoto? photo;

  static const String _hiddenNumber = 'WhatsApp no compartió su número';

  const ContactInfoHeader({
    required this.phoneNumber,
    required this.contactName,
    required this.remoteJid,
    this.photo,
    super.key,
  });

  void _copyName(BuildContext context) {
    Clipboard.setData(ClipboardData(text: contactName));
    _toast(context, 'Nombre copiado: $contactName', primaryAqua);
  }

  // Copia `+525561642726`: código de país y número, sin el `1` mexicano ni
  // separadores, para que el CRM donde se pegue sepa de qué país es. El aviso
  // muestra exactamente lo copiado.
  void _copyPhone(BuildContext context, String? copyable) {
    if (copyable == null) {
      _toast(context, _hiddenNumber, surfaceDark);
      return;
    }
    Clipboard.setData(ClipboardData(text: copyable));
    _toast(context, 'Número copiado: $copyable', primaryAqua);
  }

  void _toast(BuildContext context, String text, Color background) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          text,
          style: const TextStyle(
            color: white,
            fontSize: 14,
            fontWeight: FontWeight.w500,
          ),
        ),
        backgroundColor: background,
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 2),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        margin: const EdgeInsets.symmetric(horizontal: 40, vertical: 20),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final hasName = contactName.isNotEmpty;
    final copyable = phoneToCopy(phoneNumber, remoteJid: remoteJid);
    // Se muestra agrupado (`+52 55 6164 2726`) y se copia compacto: es el
    // mismo número. Un LID sin resolver no se muestra como si fuera uno.
    final phoneLabel =
        copyable == null ? _hiddenNumber : displayPhone(phoneNumber);
    final initial = hasName
        ? contactName.characters.first.toUpperCase()
        : (copyable == null ? '?' : phoneNumber.substring(0, 1));

    return Column(
      children: [
        GestureDetector(
          key: const ValueKey('contact-info-avatar'),
          // Sin acciones de guardar o copiar: el enlace lleva un token que
          // sirve para siempre a quien lo reciba.
          onTap: photo == null
              ? null
              : () => openFullscreenImage(context, photo!.fullUrl),
          child: ContactAvatar(
            initial: initial,
            size: 80,
            rounded: true,
            // La chica ya está en memoria por la lista: se ve al instante
            // mientras llega la de 640 px.
            lowResUrl: photo?.thumbUrl,
            photoUrl: photo?.fullUrl,
            decodeWidth:
                (80 * MediaQuery.devicePixelRatioOf(context)).round(),
          ),
        ),
        const SizedBox(height: 24),
        if (hasName) ...[
          GestureDetector(
            onTap: () => _copyName(context),
            child: Text(
              contactName,
              textAlign: TextAlign.center,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 20,
                fontWeight: FontWeight.bold,
                color: white,
              ),
            ),
          ),
          const SizedBox(height: 6),
        ],
        GestureDetector(
          onTap: () => _copyPhone(context, copyable),
          child: Text(
            phoneLabel,
            textAlign: TextAlign.center,
            style: hasName
                ? const TextStyle(fontSize: 15, color: lightText)
                : const TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.bold,
                    color: white,
                  ),
          ),
        ),
        if (!hasName) ...[
          const SizedBox(height: 8),
          const Text(
            'Contacto de WhatsApp',
            style: TextStyle(fontSize: 13, color: lightText),
          ),
        ],
      ],
    );
  }
}

// Card con la nota del chat + botón para añadirla o editarla. La nota llega del
// doc del chat que el panel ya escucha, así que se refresca sola al guardar.
class _NoteSection extends StatelessWidget {
  final String accountId;
  final String sessionId;
  final String phoneNumber;
  final String note;

  static const Color _amber = Color(0xFFF59E0B);

  const _NoteSection({
    required this.accountId,
    required this.sessionId,
    required this.phoneNumber,
    required this.note,
  });

  void _openEditor(BuildContext context) {
    showChatNoteEditor(
      context: context,
      accountId: accountId,
      sessionId: sessionId,
      phoneNumber: phoneNumber,
      currentNote: note,
    );
  }

  @override
  Widget build(BuildContext context) {
    final hasNote = note.isNotEmpty;

    return Container(
      decoration: BoxDecoration(
        color: darkBg.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: primaryAqua.withValues(alpha: 0.1)),
      ),
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Expanded(
                child: Text(
                  'Nota',
                  style: TextStyle(
                    fontSize: 12,
                    color: lightText,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              TextButton.icon(
                onPressed: () => _openEditor(context),
                icon: Icon(hasNote ? Icons.edit_outlined : Icons.add,
                    size: 14, color: primaryAqua),
                label: Text(
                  hasNote ? 'Editar' : 'Añadir',
                  style: const TextStyle(color: primaryAqua, fontSize: 12, fontWeight: FontWeight.bold),
                ),
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 0),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: () => _openEditor(context),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: hasNote
                  ? Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Icon(Icons.sticky_note_2_outlined, size: 16, color: _amber),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            note,
                            style: const TextStyle(
                              color: _amber,
                              fontSize: 14,
                              fontWeight: FontWeight.w500,
                              height: 1.4,
                            ),
                          ),
                        ),
                      ],
                    )
                  : Text(
                      'Sin nota. Toca "Añadir" para escribir una.',
                      style: TextStyle(
                        color: lightText.withValues(alpha: 0.7),
                        fontSize: 13,
                        fontStyle: FontStyle.italic,
                      ),
                    ),
            ),
          ),
        ],
      ),
    );
  }
}

// Card con las etiquetas asignadas al chat + botón para abrir el selector.
// Si no hay catálogo creado en la sesión, muestra un CTA hacia Ajustes.
class _LabelsSection extends StatelessWidget {
  final String accountId;
  final String sessionId;
  final String phoneNumber;
  final List<String> assignedIds;

  const _LabelsSection({
    required this.accountId,
    required this.sessionId,
    required this.phoneNumber,
    required this.assignedIds,
  });

  void _openSelector(BuildContext context) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      // Con muchas etiquetas la hoja crece: que no se meta bajo la barra
      // de estado.
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      builder: (_) => LabelsSelectorSheet(
        accountId: accountId,
        sessionId: sessionId,
        phoneNumber: phoneNumber,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: darkBg.withValues(alpha: 0.5),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: primaryAqua.withValues(alpha: 0.1)),
      ),
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Expanded(
                child: Text(
                  'Etiquetas',
                  style: TextStyle(
                    fontSize: 12,
                    color: lightText,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              TextButton.icon(
                onPressed: () => _openSelector(context),
                icon: const Icon(Icons.edit_outlined, size: 14, color: primaryAqua),
                label: const Text(
                  'Editar',
                  style: TextStyle(color: primaryAqua, fontSize: 12, fontWeight: FontWeight.bold),
                ),
                style: TextButton.styleFrom(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 0),
                  minimumSize: Size.zero,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          StreamBuilder<QuerySnapshot>(
            stream: FirebaseFirestore.instance
                .collection(accountsCollection)
                .doc(accountId)
                .collection('whatsapp_sessions')
                .doc(sessionId)
                .collection('labels')
                .snapshots(),
            builder: (context, snap) {
              if (!snap.hasData) {
                return const SizedBox(height: 30);
              }
              final catalog = {
                for (final d in snap.data!.docs) d.id: ChatLabel.fromDoc(d),
              };
              final resolved = assignedIds
                  .map((id) => catalog[id])
                  .whereType<ChatLabel>()
                  .toList();
              if (resolved.isEmpty) {
                return InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: () => _openSelector(context),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Text(
                      'Sin etiquetas asignadas. Toca "Editar" para asignar.',
                      style: TextStyle(
                        color: lightText.withValues(alpha: 0.7),
                        fontSize: 13,
                        fontStyle: FontStyle.italic,
                      ),
                    ),
                  ),
                );
              }
              return LabelChipsRow(
                labelIds: assignedIds,
                catalog: catalog,
              );
            },
          ),
        ],
      ),
    );
  }
}
