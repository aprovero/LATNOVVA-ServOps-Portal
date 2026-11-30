/**
 * Deterministic Local SVG Avatar Generator (V6-PEND-030 / PASS 15J-P6C)
 *
 * Replaces external third-party ui-avatars.com requests with zero-dependency,
 * offline-capable inline SVG data URIs. Preserves legitimate uploaded user/client
 * photos while eliminating PII leakage (company/user names) to third-party hosts.
 */

const PALETTE = [
  '#0F766E', // teal-700
  '#1D4ED8', // blue-700
  '#0369A1', // sky-700
  '#4338CA', // indigo-700
  '#6D28D9', // violet-700
  '#047857', // emerald-700
  '#B45309', // amber-700
  '#334155', // slate-700
] as const;

export function extractInitials(name: string | null | undefined): string {
  const cleaned = (name || '').trim();
  if (!cleaned) return 'LT';
  const parts = cleaned.split(/\s+/).filter(Boolean);
  if (parts.length === 1) {
    return parts[0].slice(0, 2).toUpperCase();
  }
  return (parts[0][0] + parts[parts.length - 1][0]).toUpperCase();
}

function hashString(input: string): number {
  let hash = 0;
  for (let i = 0; i < input.length; i++) {
    hash = ((hash << 5) - hash + input.charCodeAt(i)) | 0;
  }
  return Math.abs(hash);
}

/**
 * Generates a deterministic inline SVG data URI displaying clean initials.
 * Safe for offline rendering, zero external requests, zero third-party PII leakage.
 */
export function generateLocalAvatar(name: string | null | undefined, bgHex?: string): string {
  const initials = extractInitials(name);
  const safeInitials = initials.replace(/[<>&"']/g, '');
  const color = bgHex || PALETTE[hashString((name || 'LATNOVVA').toLowerCase()) % PALETTE.length];

  const svg =
    `<svg xmlns="http://www.w3.org/2000/svg" width="128" height="128" viewBox="0 0 128 128">` +
    `<rect width="128" height="128" rx="24" fill="${color}"/>` +
    `<text x="50%" y="52%" dominant-baseline="middle" text-anchor="middle" ` +
    `fill="#FFFFFF" font-family="system-ui,-apple-system,sans-serif" font-size="48" font-weight="700">` +
    `${safeInitials}</text></svg>`;

  return `data:image/svg+xml;utf8,${encodeURIComponent(svg)}`;
}

/**
 * Preserves legitimate local/uploaded photo URLs and data URIs while replacing
 * missing, empty, or legacy external ui-avatars.com URLs with a local SVG avatar.
 */
export function resolveLocalAvatar(
  existingUrl: string | null | undefined,
  name: string | null | undefined,
  bgHex?: string
): string {
  const trimmed = (existingUrl || '').trim();
  if (trimmed && !/^https?:\/\/(?:www\.)?ui-avatars\.com\//i.test(trimmed)) {
    return trimmed;
  }
  return generateLocalAvatar(name, bgHex);
}
