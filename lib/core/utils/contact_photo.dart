import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/widgets.dart';

// La foto de perfil de un contacto.
//
// El backend la copia de WhatsApp a Storage (la URL de WhatsApp caduca y no
// manda CORS) y en el doc del chat deja SÓLO un token:
// `profilePhoto: {token, hash, checkedAt}`. La URL se arma aquí con la misma
// ruta que `profilePhotoPaths` del backend (contactPhotos.ts). Así cada chat de
// la lista pesa ~80 B más en vez de dos URLs, y un miembro que escriba ese
// campo a mano no puede hacer que la app cargue una imagen de otro sitio: lo
// peor es un token falso, que pinta la inicial.
//
// Ver CLAUDE.md, "🖼️ Fotos de perfil de los contactos".

final _uuid = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
);

/// El token de la foto del chat, o null si no tiene foto visible (o el campo
/// no es lo que escribe el backend).
String? contactPhotoToken(Map<String, dynamic>? chatData) {
  final photo = chatData?['profilePhoto'];
  if (photo is! Map) return null;
  final token = photo['token'];
  return token is String && _uuid.hasMatch(token) ? token : null;
}

/// URL de descarga de la foto. `full` es la de 640 px (info del contacto y
/// visor); sin él, la de 96 px (lista y encabezado).
String contactPhotoUrl({
  required String bucket,
  required String root,
  required String accountId,
  required String sessionId,
  required String chatId,
  required String token,
  bool full = false,
}) {
  final path =
      '$root/$accountId/whatsapp_sessions/$sessionId/chats/$chatId'
      '/profile/${full ? 'full' : 'thumb'}.jpg';
  return 'https://firebasestorage.googleapis.com/v0/b/$bucket/o/'
      '${Uri.encodeComponent(path)}?alt=media&token=$token';
}

class ContactPhoto {
  final String thumbUrl;
  final String fullUrl;
  const ContactPhoto({required this.thumbUrl, required this.fullUrl});
}

/// Las dos URLs de la foto de un chat, o null si no hay foto que pintar.
/// `chatId` es el id del doc del chat, nunca su campo `phoneNumber`: un chat
/// que nació como LID conserva ahí el LID.
ContactPhoto? contactPhotoOf({
  required Map<String, dynamic>? chatData,
  required String root,
  required String accountId,
  required String sessionId,
  required String chatId,
  String? bucket,
}) {
  final token = contactPhotoToken(chatData);
  final b = bucket ?? defaultStorageBucket();
  if (token == null || b == null || b.isEmpty) return null;
  if (accountId.isEmpty || sessionId.isEmpty || chatId.isEmpty) return null;
  String url({required bool full}) => contactPhotoUrl(
    bucket: b,
    root: root,
    accountId: accountId,
    sessionId: sessionId,
    chatId: chatId,
    token: token,
    full: full,
  );
  return ContactPhoto(thumbUrl: url(full: false), fullUrl: url(full: true));
}

String? _bucket;

/// El bucket de Storage del proyecto. null sin Firebase (tests de widgets):
/// ahí no se pintan fotos.
String? defaultStorageBucket() {
  if (_bucket != null) return _bucket;
  if (Firebase.apps.isEmpty) return null;
  return _bucket = Firebase.app().options.storageBucket;
}

/// La letra del avatar cuando no hay foto. Un emoji o una letra con acento
/// cuentan como una sola letra; un nombre vacío no revienta.
String avatarInitial(String name) {
  final trimmed = name.trim();
  if (trimmed.isEmpty) return '?';
  return trimmed.characters.first.toUpperCase();
}
