import { defineConfig, loadEnv } from 'vite';
import react from '@vitejs/plugin-react';
import { VitePWA } from 'vite-plugin-pwa';
import path from 'path';
import pkg from './package.json';
import { execSync } from 'child_process';

const PROHIBITED_PROD_REF = 'dvkkxwtqonjgrvloisid';
const AUTHORIZED_STAGING_URL = 'https://pxgvqszeqvoldhiozvko.supabase.co';

let buildId = 'unknown';
try {
  buildId = execSync('git rev-parse --short HEAD').toString().trim();
} catch (e) {
  buildId = process.env.RENDER_GIT_COMMIT ? process.env.RENDER_GIT_COMMIT.substring(0, 8) : 'unknown';
}

// https://vitejs.dev/config/
export default defineConfig(({ mode }) => {
  const env = loadEnv(mode, process.cwd(), '');
  const appEnv = (process.env.VITE_APP_ENV || env.VITE_APP_ENV || '').trim().toLowerCase();
  const isStaging = appEnv === 'staging';
  const supaUrl = (process.env.VITE_SUPABASE_URL || env.VITE_SUPABASE_URL || '').trim();
  const supaKey = (process.env.VITE_SUPABASE_ANON_KEY || env.VITE_SUPABASE_ANON_KEY || '').trim();

  // Build-time fail-closed isolation checks (PASS 15J-P3 / V6-PEND-026)
  if (supaKey.startsWith('sb_secret_')) {
    throw new Error('BUILD BLOCKED: Secret API key (sb_secret_*) must never be passed as VITE_SUPABASE_ANON_KEY.');
  }

  if (isStaging) {
    const normalizedUrl = supaUrl.replace(/\/+$/, '').toLowerCase();
    const isLocalTestHost =
      normalizedUrl.startsWith('http://127.0.0.1:') ||
      normalizedUrl.startsWith('http://localhost:');

    if (!normalizedUrl || !supaKey) {
      throw new Error('BUILD BLOCKED: VITE_APP_ENV=staging requires explicit VITE_SUPABASE_URL and VITE_SUPABASE_ANON_KEY.');
    }
    if (normalizedUrl.includes(PROHIBITED_PROD_REF)) {
      throw new Error(`BUILD BLOCKED: Prohibited production backend (${PROHIBITED_PROD_REF}) cannot be targeted in a staging build.`);
    }
    if (normalizedUrl !== AUTHORIZED_STAGING_URL && !isLocalTestHost) {
      throw new Error(`BUILD BLOCKED: Staging build requires ${AUTHORIZED_STAGING_URL}, got "${supaUrl}".`);
    }
  }

  const appTitle = isStaging ? 'LATNOVVA Service Ops [STAGING]' : 'LATNOVVA Service Operations';
  const shortName = isStaging ? 'ServOps STG' : 'Service Operations';
  const themeColor = isStaging ? '#D97706' : '#0097A7';

  return {
  define: {
    __APP_VERSION__: JSON.stringify(pkg.version),
    __BUILD_ID__: JSON.stringify(buildId),
    __RELEASE_ID__: 60,
  },
  plugins: [
    {
      name: 'latnovva-staging-html-identity',
      transformIndexHtml(html) {
        if (!isStaging) return html;
        return html
          .replace(/<title>.*?<\/title>/, `<title>${appTitle}</title>`)
          .replace(/<meta name="theme-color" content="[^"]*"\s*\/?>/, `<meta name="theme-color" content="${themeColor}" />`)
          .replace(/<meta name="apple-mobile-web-app-title" content="[^"]*"\s*\/?>/, `<meta name="apple-mobile-web-app-title" content="${shortName}" />`);
      },
    },
    react(),
    VitePWA({
      registerType: 'autoUpdate',
      // Inline service worker registration so PWA works immediately
      injectRegister: 'auto',
      // Ensure the service worker is activated right away
      devOptions: {
        enabled: true,          // Enable PWA in dev for local testing
        type: 'module',
      },
      includeAssets: [
        'favicon.ico',
        'apple-touch-icon.png',
        'pwa-192x192.png',
        'pwa-512x512.png',
      ],
      manifest: {
        name: appTitle,
        short_name: shortName,
        description: isStaging
          ? 'STAGING / UAT — Isolated LATNOVVA v6.0.0 staging environment (NOT PRODUCTION).'
          : 'COR Solutions / LATNOVVA field service & construction site management platform.',
        theme_color: themeColor,
        background_color: '#ffffff',
        display: 'standalone',
        orientation: 'portrait-primary',
        start_url: '/',
        scope: '/',
        lang: 'en-US',
        categories: ['business', 'productivity', 'utilities'],
        icons: [
          {
            src: 'pwa-192x192.png',
            sizes: '192x192',
            type: 'image/png',
            purpose: 'any',
          },
          {
            src: 'pwa-512x512.png',
            sizes: '512x512',
            type: 'image/png',
            purpose: 'any',
          },
          {
            // Maskable icon — centered with safe-zone padding to avoid clipping on Android
            src: 'pwa-maskable-512x512.png',
            sizes: '512x512',
            type: 'image/png',
            purpose: 'maskable',
          },
          {
            // Apple Touch Icon
            src: 'apple-touch-icon.png',
            sizes: '512x512',
            type: 'image/png',
          },
        ],
        screenshots: [
          {
            src: 'pwa-512x512.png',
            sizes: '512x512',
            type: 'image/png',
            form_factor: 'wide',
            label: 'LATNOVVA Service Operations Hub',
          },
        ],
      },
      workbox: {
        importScripts: ['/sw-push.js'],
        // Force new service worker to activate immediately — no waiting for tabs to close
        skipWaiting: true,
        clientsClaim: true,
        // Allow caching up to 5 MB for the core JS/CSS app bundles
        maximumFileSizeToCacheInBytes: 5 * 1024 * 1024,
        // Pre-cache only essential operational app shell files (HTML, core JS/CSS, icons)
        // Commercial portal chunks, brochure assets, and heavy admin-only chunks are excluded
        // from mandatory operational precaching (V6-PEND-031 / PASS 15J-P6C).
        globPatterns: [
          '**/*.{js,css,html,ico}',
          'pwa-*.png',
          'apple-touch-icon.png',
          '*-logo.png'
        ],
        globIgnores: [
          '**/CommercialPortal-*.js',
          '**/CommercialPortal-*.css',
          '**/LatnovvaESPBrochure-*.js',
          '**/GuestMapTab-*.js',
          '**/guestProjects-*.js',
          '**/guestProjects-*.css',
          '**/latnovva-esp/**',
          '**/Nomina-*.js',
          '**/face-vendor-*.js',
        ],
        // Clean stale caches on each service worker update
        cleanupOutdatedCaches: true,
        // Single page app fallback — serves index.html for all navigation
        navigateFallback: 'index.html',
        navigateFallbackDenylist: [/^\/api\//, /^\/models\//],
        runtimeCaching: [
          {
            // Security Hardening (PASS 15J-P6C): NEVER cache Supabase Auth, REST API,
            // Edge Functions, or private Storage signed URLs in Service Worker caches.
            urlPattern: /^https:\/\/[a-z0-9-]+\.supabase\.co\/(?:rest|auth|storage|functions)\/v1\/.*/i,
            handler: 'NetworkOnly',
          },
          {
            // Same-origin static images, logos, and brochure assets — on-demand CacheFirst
            // Restricted strictly to sameOrigin so cross-origin signed media URLs are never cached.
            urlPattern: ({ url, sameOrigin }) =>
              sameOrigin && /\.(?:png|jpg|jpeg|svg|webp)$/i.test(url.pathname),
            handler: 'CacheFirst',
            options: {
              cacheName: 'images-cache',
              expiration: {
                maxEntries: 60,
                maxAgeSeconds: 60 * 60 * 24 * 30, // 30 days
              },
              cacheableResponse: { statuses: [0, 200] },
            },
          },
          {
            // Lazy-loaded JS chunks (e.g. face-vendor for authenticated offline Attendance) — CacheFirst
            urlPattern: ({ url, sameOrigin }) =>
              sameOrigin && /^\/assets\/face-vendor-.*\.js$/i.test(url.pathname),
            handler: 'CacheFirst',
            options: {
              cacheName: 'face-vendor-cache',
              expiration: {
                maxEntries: 4,
                maxAgeSeconds: 60 * 60 * 24 * 365,
              },
              cacheableResponse: { statuses: [200] },
            },
          },
          {
            // Face-API ML Models & weights from origin — CacheFirst for offline operation
            urlPattern: /\/models\/.*(\.bin|\.json)$/i,
            handler: 'CacheFirst',
            options: {
              cacheName: 'face-api-models-cache',
              expiration: {
                maxEntries: 30,
                maxAgeSeconds: 60 * 60 * 24 * 365, // 1 year
              },
              cacheableResponse: { statuses: [200] },
            },
          },
          {
            // Face-API ML Models from jsDelivr CDN
            urlPattern: /^https:\/\/cdn\.jsdelivr\.net\/npm\/@vladmandic\/face-api\/model\/.*(\.bin|\.json)$/i,
            handler: 'CacheFirst',
            options: {
              cacheName: 'face-api-models-cache',
              expiration: {
                maxEntries: 30,
                maxAgeSeconds: 60 * 60 * 24 * 365, // 1 year
              },
              cacheableResponse: { statuses: [200] },
            },
          },
          {
            // Weather API — network first, 24-hour stale fallback
            urlPattern: /^https:\/\/api\.openweathermap\.org\/.*/i,
            handler: 'NetworkFirst',
            options: {
              cacheName: 'weather-api-cache',
              expiration: {
                maxEntries: 10,
                maxAgeSeconds: 60 * 60 * 24, // 24 hours
              },
              cacheableResponse: { statuses: [0, 200] },
            },
          },

          {
            // Google Fonts — cache first (they're immutable)
            urlPattern: /^https:\/\/fonts\.(googleapis|gstatic)\.com\/.*/i,
            handler: 'CacheFirst',
            options: {
              cacheName: 'google-fonts-cache',
              expiration: {
                maxEntries: 10,
                maxAgeSeconds: 60 * 60 * 24 * 365, // 1 year
              },
              cacheableResponse: { statuses: [0, 200] },
            },
          },
        ],
      },
    }),
  ],
  resolve: {
    alias: {
      '@': path.resolve(__dirname, './src'),
    },
  },
  build: {
    chunkSizeWarningLimit: 3000,
    rollupOptions: {
      output: {
        manualChunks(id) {
          if (id.includes('@vladmandic/face-api') || id.includes('@tensorflow')) {
            return 'face-vendor';
          }
          if (id.includes('node_modules/leaflet') || id.includes('node_modules/react-leaflet')) {
            return 'map-vendor';
          }
          if (id.includes('node_modules/recharts') || id.includes('node_modules/d3-')) {
            return 'charts-vendor';
          }
        },
      },
    },
  }
  };
});
