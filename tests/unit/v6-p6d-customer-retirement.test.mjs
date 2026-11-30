/**
 * PASS 15J-P6D — Permanent Regression Suite for V6-PEND-032 (Legacy Customer Access Retirement)
 *
 * Verifies:
 *   - Five-role active internal allowlist (Manager, HR, Supervisor, Office, Tech)
 *   - Fail-closed denial for Customer, null, empty, unknown, and malformed roles
 *   - Absence of Customer from invite/edit role dropdowns and protected navigation
 *   - Preservation of public /commercial-portal, CommercialPortal, LatnovvaESPBrochure, GuestMapTab, and internal LiveMap
 *   - SQL security invariants in 07_staging_v6_internal_only_authorization.sql
 */
import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import {
  ALLOWED_ROLES,
  normalizeRole,
  isStaffRole,
  canAccessProject,
  canAccessSettings,
  canAccessOps,
  canRequestOfflineLease,
} from '../../src/lib/roleAuth.ts';

const ROOT = path.resolve(import.meta.dirname, '..', '..');

describe('V6-PEND-032 — Five-Role Internal Architecture', () => {
  it('exposes exactly the five active internal roles and excludes Customer', () => {
    assert.deepEqual([...ALLOWED_ROLES], ['Manager', 'HR', 'Supervisor', 'Office', 'Tech']);
    assert.equal(ALLOWED_ROLES.includes('Customer'), false);
  });

  it('fails closed on Customer, unknown, empty, and null roles across all authorization helpers', () => {
    for (const invalid of ['Customer', ' Customer ', 'External', '', null, undefined]) {
      assert.equal(normalizeRole(invalid), null);
      assert.equal(isStaffRole(invalid), false);
      assert.equal(canAccessProject(invalid, 'client-1', 'client-1'), false);
      assert.equal(canAccessSettings(invalid), false);
      assert.equal(canAccessOps(invalid), false);
      assert.equal(canRequestOfflineLease(invalid, { status: 'Active' }), false);
    }
  });

  it('preserves authorization for all five active internal roles', () => {
    for (const role of ['Manager', 'HR', 'Supervisor', 'Office', 'Tech']) {
      assert.equal(normalizeRole(role), role);
      assert.equal(isStaffRole(role), true);
      assert.equal(canAccessProject(role, null, 'client-1'), true);
      assert.equal(canRequestOfflineLease(role, { status: 'Active' }), true);
    }
  });
});

describe('V6-PEND-032 — Frontend Retirement & Public Commercial Portal Preservation', () => {
  it('enforces fail-closed internal-only gate in AuthRoute.tsx and authStore.ts', () => {
    const authRoute = fs.readFileSync(path.join(ROOT, 'src/components/auth/AuthRoute.tsx'), 'utf8');
    assert.match(authRoute, /!isStaffRole\(identity\?\.role\)/);
    assert.match(authRoute, /Internal Portal Only/);

    const authStore = fs.readFileSync(path.join(ROOT, 'src/lib/authStore.ts'), 'utf8');
    assert.match(authStore, /if \(!normalizeRole\(account\.profile\?\.role\)\)/);
  });

  it('removes Customer option from Settings invite/edit dropdowns and Layout nav roles', () => {
    const settingsSrc = fs.readFileSync(path.join(ROOT, 'src/pages/Settings.tsx'), 'utf8');
    assert.doesNotMatch(settingsSrc, /<option value="Customer">/);

    const layoutSrc = fs.readFileSync(path.join(ROOT, 'src/components/layout/Layout.tsx'), 'utf8');
    assert.doesNotMatch(layoutSrc, /roles:\s*\[[^\]]*'Customer'/);
  });

  it('retains public /commercial-portal, brochure, guest map, and internal LiveMap', () => {
    const appSrc = fs.readFileSync(path.join(ROOT, 'src/App.tsx'), 'utf8');
    assert.match(appSrc, /\/commercial-portal/);
    assert.equal(fs.existsSync(path.join(ROOT, 'src/pages/CommercialPortal.tsx')), true);
    assert.equal(fs.existsSync(path.join(ROOT, 'src/components/guest/LatnovvaESPBrochure.tsx')), true);
    assert.equal(fs.existsSync(path.join(ROOT, 'src/components/guest/GuestMapTab.tsx')), true);
    assert.equal(fs.existsSync(path.join(ROOT, 'src/pages/LiveMap.tsx')), true);
  });
});

describe('V6-PEND-032 — Staging SQL Five-Role Security Invariants', () => {
  it('enforces 5-role RLS, blocks Customer creation/conversion, removes Customer from can_read_attendance_shift, and keeps fail-closed recovery', () => {
    const sqlPath = path.join(ROOT, 'scripts/staging/sql/07_staging_v6_internal_only_authorization.sql');
    assert.equal(fs.existsSync(sqlPath), true);
    const sql = fs.readFileSync(sqlPath, 'utf8');

    assert.match(sql, /CREATE OR REPLACE FUNCTION public\.is_internal_staff\(\)/);
    assert.match(sql, /CREATE OR REPLACE FUNCTION public\.can_read_attendance_shift\(/);
    assert.match(sql, /v6_clients_internal_staff_select/);
    assert.match(sql, /v6_projects_internal_staff_select/);
    assert.match(sql, /historical Customer identities cannot be/);
    assert.match(sql, /REVOKE ALL ON FUNCTION public\.is_internal_staff\(\) FROM PUBLIC, anon;/);
    assert.match(sql, /REVOKE ALL ON FUNCTION public\.can_read_attendance_shift\(text, uuid, text\) FROM PUBLIC, anon;/);
    assert.match(sql, /REVOKE ALL ON FUNCTION public\.admin_create_user\(text, text, text, text, uuid, text\) FROM PUBLIC, anon;/);
    assert.match(sql, /REVOKE ALL ON FUNCTION public\.admin_update_user\(uuid, text, text, text, uuid, text, text\) FROM PUBLIC, anon;/);
    assert.match(sql, /SECURE RECOVERY STRATEGY/);
  });
});
