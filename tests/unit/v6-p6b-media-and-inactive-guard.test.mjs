/**
 * PASS 15J-P6B — Permanent Regression Suite for V6-PEND-028 & V6-PEND-029
 *
 * Covers:
 *   - V6-PEND-029: Authoritative inactive-personnel frontend gate & offline lease guard
 *   - V6-PEND-028: Private media upload/confirmation separation, failure retention, retry & SQL security invariants
 */
import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import {
  isPersonnelInactive,
  canRequestOfflineLease,
  ACTIVE_PERSONNEL_STATUS,
} from '../../src/lib/roleAuth.ts';

const ROOT = path.resolve(import.meta.dirname, '..', '..');

describe('V6-PEND-029 — Inactive Personnel Frontend Gate & Lease Guard', () => {
  it('blocks mapped internal staff whose status is not strictly Active', () => {
    for (const role of ['Tech', 'Supervisor', 'Office', 'HR', 'Manager']) {
      assert.equal(isPersonnelInactive(role, { status: 'Inactive' }), true);
      assert.equal(isPersonnelInactive(role, { status: 'Terminated' }), true);
      assert.equal(isPersonnelInactive(role, { status: '' }), true);
      assert.equal(isPersonnelInactive(role, { status: null }), true);
      assert.equal(isPersonnelInactive(role, { status: undefined }), true);
    }
  });

  it('permits mapped internal staff with strictly Active status', () => {
    for (const role of ['Tech', 'Supervisor', 'Office', 'HR', 'Manager']) {
      assert.equal(isPersonnelInactive(role, { status: ACTIVE_PERSONNEL_STATUS }), false);
      assert.equal(isPersonnelInactive(role, { status: ' Active ' }), false);
    }
  });

  it('does not block authorized Managers without an Attendance personnel mapping', () => {
    assert.equal(isPersonnelInactive('Manager', null), false);
    assert.equal(isPersonnelInactive('Manager', undefined), false);
  });

  it('allows offline lease requests strictly for Active internal staff with a personnel record', () => {
    assert.equal(canRequestOfflineLease('Tech', { status: 'Active' }), true);
    assert.equal(canRequestOfflineLease('Supervisor', { status: 'Active' }), true);
    assert.equal(canRequestOfflineLease('HR', { status: 'Active' }), true);
    assert.equal(canRequestOfflineLease('Office', { status: 'Active' }), true);
    assert.equal(canRequestOfflineLease('Manager', { status: 'Active' }), true);

    assert.equal(canRequestOfflineLease('Tech', { status: 'Inactive' }), false);
    assert.equal(canRequestOfflineLease('Tech', { status: 'Terminated' }), false);
    assert.equal(canRequestOfflineLease('Tech', { status: null }), false);
    assert.equal(canRequestOfflineLease('Tech', null), false);
    assert.equal(canRequestOfflineLease('Manager', null), false);
    assert.equal(canRequestOfflineLease('Customer', { status: 'Active' }), false);
    assert.equal(canRequestOfflineLease(null, { status: 'Active' }), false);
  });

  it('wires AuthRoute.tsx and useStore.ts to enforce inactive guard without clearing IndexedDB evidence', () => {
    const authRoute = fs.readFileSync(path.join(ROOT, 'src/components/auth/AuthRoute.tsx'), 'utf8');
    assert.match(authRoute, /isPersonnelInactive\(/);
    assert.match(authRoute, /Account Inactive/);
    assert.doesNotMatch(authRoute, /deleteDatabase|clear\(\)/);

    const storeSrc = fs.readFileSync(path.join(ROOT, 'src/store/useStore.ts'), 'utf8');
    assert.match(storeSrc, /canRequestOfflineLease\(/);
    assert.match(storeSrc, /is_revoked:\s*true/);
  });
});

describe('V6-PEND-028 & V6-PEND-029 — SQL Remediation Security Invariants', () => {
  it('enforces event-bound pathing, storage object existence, 5 MB limit, and REVOKE PUBLIC/anon in 04_staging_v6_attendance_media_remediation.sql', () => {
    const sqlPath = path.join(ROOT, 'scripts/staging/sql/04_staging_v6_attendance_media_remediation.sql');
    assert.equal(fs.existsSync(sqlPath), true, '04_staging_v6_attendance_media_remediation.sql must exist');
    const sql = fs.readFileSync(sqlPath, 'utf8');

    assert.match(sql, /CREATE OR REPLACE FUNCTION public\.request_attendance_selfie_upload\(p_event_id UUID\)/);
    assert.match(sql, /CREATE OR REPLACE FUNCTION public\.confirm_attendance_selfie_upload\(/);
    assert.match(sql, /SET search_path = public, pg_temp/);
    assert.match(sql, /REVOKE ALL ON FUNCTION public\.request_attendance_selfie_upload\(UUID\) FROM PUBLIC, anon;/);
    assert.match(sql, /REVOKE ALL ON FUNCTION public\.confirm_attendance_selfie_upload\(UUID, TEXT, INT, TEXT\) FROM PUBLIC, anon;/);
    assert.match(sql, /STORAGE_OBJECT_NOT_FOUND/);
    assert.match(sql, /5242880/);
    assert.match(sql, /ALREADY_CONFIRMED/);
    assert.match(sql, /public = false/);
    assert.match(sql, /stg_att_media_insert_own_event/);
    assert.doesNotMatch(sql, /FOR UPDATE[\s\S]*ON storage\.objects/i);
    assert.doesNotMatch(sql, /FOR DELETE[\s\S]*ON storage\.objects/i);
  });

  it('enforces authoritative Active status and REVOKE PUBLIC/anon on both overloads in 05_staging_v6_inactive_personnel_guard.sql', () => {
    const sqlPath = path.join(ROOT, 'scripts/staging/sql/05_staging_v6_inactive_personnel_guard.sql');
    assert.equal(fs.existsSync(sqlPath), true, '05_staging_v6_inactive_personnel_guard.sql must exist');
    const sql = fs.readFileSync(sqlPath, 'utf8');

    assert.match(sql, /PERSONNEL_INACTIVE/);
    assert.match(sql, /PERSONNEL_RECORD_NOT_FOUND/);
    assert.match(sql, /AMBIGUOUS_PERSONNEL_MAPPING/);
    assert.match(sql, /INVALID_DEVICE_ID/);
    assert.match(sql, /REVOKE ALL ON FUNCTION public\.issue_attendance_offline_lease\(TEXT, INTEGER, INTEGER, TEXT\) FROM PUBLIC, anon;/);
    assert.match(sql, /REVOKE ALL ON FUNCTION public\.issue_attendance_offline_lease\(TEXT, TEXT, INTEGER, TEXT, INTEGER\) FROM PUBLIC, anon;/);
  });

  it('enforces authoritative storage.objects size/mimetype verification and CLIENT_REPORTED_UNVERIFIED checksum tagging in 06_staging_v6_media_metadata_integrity.sql (V6-PEND-034)', () => {
    const sqlPath = path.join(ROOT, 'scripts/staging/sql/06_staging_v6_media_metadata_integrity.sql');
    assert.equal(fs.existsSync(sqlPath), true, '06_staging_v6_media_metadata_integrity.sql must exist');
    const sql = fs.readFileSync(sqlPath, 'utf8');

    assert.match(sql, /CREATE OR REPLACE FUNCTION public\.confirm_attendance_selfie_upload\(/);
    assert.match(sql, /SET search_path = public, pg_temp/);
    assert.match(sql, /REVOKE ALL ON FUNCTION public\.confirm_attendance_selfie_upload\(UUID, TEXT, INT, TEXT\) FROM PUBLIC, anon;/);
    assert.match(sql, /ALREADY_CONFIRMED/);
    assert.match(sql, /STORAGE_OBJECT_NOT_FOUND/);
    assert.match(sql, /INVALID_STORAGE_SIZE_METADATA/);
    assert.match(sql, /STORAGE_OBJECT_EXCEEDS_LIMIT/);
    assert.match(sql, /BYTE_SIZE_MISMATCH/);
    assert.match(sql, /UNSUPPORTED_STORAGE_CONTENT_TYPE/);
    assert.match(sql, /CLIENT_REPORTED_UNVERIFIED/);
    assert.match(sql, /'image\/jpeg',\s*'image\/png',\s*'image\/webp'/);

    // Ensure client mediaSync preserves local blob on confirmation failure and only deletes after confirm succeeds (T12/T13)
    const mediaSyncSrc = fs.readFileSync(path.join(ROOT, 'src/lib/attendanceV2/mediaSync.ts'), 'utf8');
    const confirmIdx = mediaSyncSrc.indexOf('confirmAttendanceSelfieUpload');
    const deleteIdx = mediaSyncSrc.indexOf('deleteMediaBlob');
    assert.ok(confirmIdx > 0 && deleteIdx > confirmIdx, 'deleteMediaBlob must only occur after confirmAttendanceSelfieUpload');
  });
});
