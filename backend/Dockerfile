# Baileys v7.0 uses ESM - run directly with tsx in both dev and prod
FROM node:20-alpine

# ffmpeg: Baileys lo invoca para extraer la miniatura de los videos salientes.
# Sin el binario falla dentro de un catch que solo loguea en debug, y el
# destinatario ve un recuadro negro hasta que descarga el video.
# El mismo paquete trae ffprobe: src/utils/videoProbe.ts mide ancho, alto y
# duración, que Baileys no calcula para video (sin eso la burbuja dice 0:00).
RUN apk add --no-cache ffmpeg

WORKDIR /app

# Create auth_info directory with proper permissions
RUN mkdir -p auth_info && chmod 755 auth_info

# Copy package files
COPY package*.json ./
COPY tsconfig.json ./

# Parches a node_modules (patch-package via postinstall). Hoy: preservar el
# messageContextInfo exterior de deviceSentMessage en Baileys para poder
# descifrar ediciones de mensajes enviados desde el teléfono conectado.
COPY patches ./patches

# Install dependencies
RUN npm ci

# Copy source code
COPY src ./src
COPY index.ts ./

# Chequeo de tipos: tsx corre el TypeScript sin revisarlo y no hay CI, así que
# éste es el único paso que ve cada deploy. Si falla, Railway no despliega y
# sigue sirviendo la versión anterior. Ver "Tipos del backend" en CLAUDE.md.
RUN npm run typecheck

# Expose port 3000
EXPOSE 3000

# Health check
HEALTHCHECK --interval=30s --timeout=10s --start-period=5s --retries=3 \
  CMD node -e "require('http').get('http://localhost:3000', (r) => {if (r.statusCode !== 404) throw new Error(r.statusCode)})"

# Start the application
CMD ["npm", "start"]
