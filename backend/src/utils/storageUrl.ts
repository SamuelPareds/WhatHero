// ============================================
// URLs de descarga de Firebase Storage.
//
// Un archivo que la app tiene que mostrar se sube con un token propio
// (`firebaseStorageDownloadTokens`) y su URL se arma a mano: el token ES la
// credencial, así que la URL funciona sin importar las reglas de Storage y
// `firebasestorage.googleapis.com` responde con CORS abierto (la web la puede
// pintar con CanvasKit).
// ============================================

import type * as admin from 'firebase-admin';

type Bucket = ReturnType<ReturnType<typeof admin.storage>['bucket']>;

export const DOWNLOAD_URL_PREFIX = 'https://firebasestorage.googleapis.com/v0/b/';

export function downloadUrl(bucketName: string, path: string, token: string): string {
  return `${DOWNLOAD_URL_PREFIX}${bucketName}/o/${encodeURIComponent(path)}?alt=media&token=${token}`;
}

/**
 * Sube `buffer` a `path` con el token dado (reemplaza el archivo y su token si
 * ya existía: la URL vieja deja de servir) y devuelve su URL de descarga.
 */
export async function saveWithToken(
  bucket: Bucket,
  path: string,
  buffer: Buffer,
  opts: { contentType: string; token: string; cacheControl?: string },
): Promise<string> {
  await bucket.file(path).save(buffer, {
    contentType: opts.contentType,
    metadata: {
      ...(opts.cacheControl && { cacheControl: opts.cacheControl }),
      metadata: { firebaseStorageDownloadTokens: opts.token },
    },
    resumable: false,
  });
  return downloadUrl(bucket.name, path, opts.token);
}
