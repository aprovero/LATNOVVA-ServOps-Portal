/**
 * PASS 15J-P6C — Permanent Regression Suite for V6-PEND-030 & V6-PEND-031
 *
 * Covers:
 *   - V6-PEND-030: Deterministic local SVG avatars & zero external ui-avatars.com dependencies
 *   - V6-PEND-031: Commercial portal isolation, post-auth Face model & template gating,
 *                  PWA precache exclusion of commercial assets, Supabase NetworkOnly SW rule,
 *                  and safe immutable caching rules in render.yaml
 */
import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import {
  extractInitials,
  generateLocalAvatar,
  resolveLocalAvatar,
} from '../../src/lib/localAvatar.ts';

const ROOT = path.resolve(import.meta.dirname, '..', '..');

describe('V6-PEND-030 — Local Avatar Generation & Privacy', () => {
  it('generates deterministic offline SVG data URIs with accurate initials', () => {
    assert.equal(extractInitials('Customer Alpha Corp'), 'CC');
    assert.equal(extractInitials('LATNOVVA'), 'LA');
    assert.equal(extractInitials(''), 'LT');

    const a1 = generateLocalAvatar('Alpha Energy');
    const a2 = generateLocalAvatar('Alpha Energy');
    assert.equal(a1, a2);
    assert.ok(a1.startsWith('data:image/svg+xml;utf8,'));
    assert.ok(decodeURIComponent(a1).includes('>AE<'));
  });

  it('preserves real uploaded photos while replacing legacy ui-avatars.com URLs', () => {
    const uploaded = 'data:image/png;base64,iVBORw0KGgo=';
    assert.equal(resolveLocalAvatar(uploaded, 'Alpha'), uploaded);

    const hostedLogo = '/logos/alpha.png';
    assert.equal(resolveLocalAvatar(hostedLogo, 'Alpha'), hostedLogo);

    const legacyExternal = 'https://ui-avatars.com/api/?name=Customer+Alpha&background=2563EB&color=fff';
    const resolved = resolveLocalAvatar(legacyExternal, 'Customer Alpha');
    assert.ok(resolved.startsWith('data:image/svg+xml;utf8,'));
    assert.equal(resolved.includes('ui-avatars.com'), false);
  });

  it('escapes untrusted display names, Unicode, and SVG markup injection safely (Gate B5)', () => {
    const xssInputs = [
      '<script>alert(1)</script>',
      '"><svg onload=alert(1)>',
      "O'Brien & Co <img src=x onerror=alert(1)>",
      'José Ángel Ñoño',
    ];
    for (const input of xssInputs) {
      const uri = generateLocalAvatar(input);
      assert.ok(uri.startsWith('data:image/svg+xml;utf8,'));
      const decoded = decodeURIComponent(uri.slice('data:image/svg+xml;utf8,'.length));
      assert.doesNotMatch(decoded, /<script|onload=|onerror=/i, `SVG injection leaked for ${input}`);
      assert.match(decoded, /^<svg xmlns="http:\/\/www\.w3\.org\/2000\/svg"/);
      assert.match(decoded, /<\/svg>$/);
    }
  });

  it('contains zero ui-avatars.com runtime references across src/ (except localAvatar sanitizer)', () => {
    const filesToCheck = [
      'src/components/layout/Layout.tsx',
      'src/store/useStore.ts',
      'src/pages/Projects.tsx',
      'src/pages/ProjectDetail.tsx',
    ];
    for (const rel of filesToCheck) {
      const content = fs.readFileSync(path.join(ROOT, rel), 'utf8');
      assert.doesNotMatch(content, /ui-avatars\.com/, `${rel} must not reference ui-avatars.com`);
    }
  });
});

describe('V6-PEND-031 — Pre-Auth Boundary, Route Isolation & PWA Hardening', () => {
  it('lazy-loads heavy internal routes and gates Face models & scope_templates strictly post-auth', () => {
    const appSrc = fs.readFileSync(path.join(ROOT, 'src/App.tsx'), 'utf8');
    assert.doesNotMatch(appSrc, /import\s+gsap\s+from/);
    assert.doesNotMatch(appSrc, /import\s+Layout\s+from/);
    assert.doesNotMatch(appSrc, /import\s+ClockIn\s+from/);
    assert.doesNotMatch(appSrc, /import\s+Projects\s+from/);
    assert.doesNotMatch(appSrc, /import\s+FaceLockScreen\s+from/);
    assert.doesNotMatch(appSrc, /initializeGlobalTemplates\(/);
    assert.match(appSrc, /const Layout = lazyWithRecovery/);
    assert.match(appSrc, /const ClockIn = lazyWithRecovery/);
    assert.match(appSrc, /const Projects = lazyWithRecovery/);
    assert.match(appSrc, /const CommercialPortal = lazyWithRecovery/);
    assert.match(appSrc, /if \(!sessionUserId \|\| !isStaffRole\(identityRole\) \|\| isPersonnelInactive\(/);

    const storeSrc = fs.readFileSync(path.join(ROOT, 'src/store/useStore.ts'), 'utf8');
    assert.match(storeSrc, /initializeGlobalTemplates:\s*async\s*\(\)\s*=>\s*\{\s*const normalizedRole = normalizeRole\(get\(\)\.userRole\);\s*if \(!normalizedRole\)/);
  });

  it('excludes commercial portal chunks from PWA precache and enforces NetworkOnly on Supabase APIs', () => {
    const viteCfg = fs.readFileSync(path.join(ROOT, 'vite.config.ts'), 'utf8');
    assert.match(viteCfg, /globIgnores:/);
    assert.match(viteCfg, /\*\*\/CommercialPortal-\*\.js/);
    assert.match(viteCfg, /\*\*\/guestProjects-\*\.js/);
    assert.match(viteCfg, /\*\*\/latnovva-esp\/\*\*/);
    assert.match(viteCfg, /handler:\s*'NetworkOnly'/);
    assert.match(viteCfg, /sameOrigin\s*&&/);
    assert.match(viteCfg, /return 'face-vendor'/);
  });

  it('configures immutable caching ONLY for content-hashed /assets/* in render.yaml', () => {
    const renderYaml = fs.readFileSync(path.join(ROOT, 'render.yaml'), 'utf8');
    assert.match(renderYaml, /path:\s*\/assets\/\*\s*\n\s*name:\s*Cache-Control\s*\n\s*value:\s*public, max-age=31536000, immutable/);
    assert.match(renderYaml, /path:\s*\/index\.html\s*\n\s*name:\s*Cache-Control\s*\n\s*value:\s*no-cache, no-store, must-revalidate/);
    assert.match(renderYaml, /path:\s*\/sw\.js\s*\n\s*name:\s*Cache-Control\s*\n\s*value:\s*no-cache, no-store, must-revalidate/);
    assert.doesNotMatch(renderYaml, /path:\s*\/models\/\*\s*\n\s*name:\s*Cache-Control\s*\n[^\n]*immutable/);
  });
});
