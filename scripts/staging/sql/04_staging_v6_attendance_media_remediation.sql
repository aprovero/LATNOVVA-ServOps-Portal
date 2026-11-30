-- ==============================================================================
-- STAGING-ONLY REMEDIATION: V6-PEND-028 (PASS 15J-P6B)
-- Private Attendance V2 Selfie Upload & Confirmation RPCs + Event-Bound Storage RLS
-- ==============================================================================
-- Target: Isolated Staging Project ONLY (pxgvqszeqvoldhiozvko)
-- Prohibited Target: Production (dvkkxwtqonjgrvloisid) — DO NOT APPLY TO PRODUCTION
-- Authoritative Contract Basis: scripts/sql/pass13g_attendance_v2_media.sql
-- Hardening Additions:
--   1. Verifies physical object existence in storage.objects before confirmation
--   2. Enforces 5 MB (5,242,880 bytes) size ceiling & strict 64-hex SHA-256 format
--   3. Event-bound storage.objects INSERT policy (no arbitrary paths, no overwrites)
--   4. Fixed SECURITY DEFINER search_path & explicit REVOKE FROM PUBLIC, anon
-- ==============================================================================

BEGIN;

-- 1. Guarantee private bucket configuration (5 MB limit, image MIME types only, public=false)
UPDATE storage.buckets
SET
    public = false,
    file_size_limit = 5242880,
    allowed_mime_types = ARRAY['image/jpeg', 'image/png', 'image/webp']
WHERE id = 'attendance-v2-media-private';

-- 2. REQUEST ATTENDANCE SELFIE UPLOAD RPC (Authoritative Event-Bound Path)
CREATE OR REPLACE FUNCTION public.request_attendance_selfie_upload(p_event_id UUID)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_uid UUID := auth.uid();
    v_personnel_id TEXT;
    v_event RECORD;
    v_shift RECORD;
    v_expected_path TEXT;
    v_bucket TEXT := 'attendance-v2-media-private';
    v_existing_media RECORD;
BEGIN
    IF v_uid IS NULL THEN
        RETURN jsonb_build_object('success', false, 'error', 'NOT_AUTHENTICATED');
    END IF;

    IF p_event_id IS NULL THEN
        RETURN jsonb_build_object('success', false, 'error', 'INVALID_EVENT_ID');
    END IF;

    v_personnel_id := public.get_authoritative_personnel_id();
    IF v_personnel_id IS NULL THEN
        RETURN jsonb_build_object('success', false, 'error', 'IDENTITY_RESOLUTION_FAILED');
    END IF;

    -- Locate immutable attendance event
    SELECT * INTO v_event FROM public.attendance_events WHERE event_id = p_event_id;
    IF v_event.event_id IS NULL THEN
        RETURN jsonb_build_object('success', false, 'error', 'EVENT_NOT_FOUND');
    END IF;

    -- Enforce strict event ownership (both authoritative personnel_id and auth_user_id)
    IF v_event.personnel_id <> v_personnel_id OR v_event.auth_user_id <> v_uid THEN
        RETURN jsonb_build_object('success', false, 'error', 'EVENT_OWNERSHIP_MISMATCH');
    END IF;

    -- Locate parent shift and enforce shift ownership
    SELECT * INTO v_shift FROM public.attendance_shifts WHERE shift_id = v_event.shift_id;
    IF v_shift.shift_id IS NULL THEN
        RETURN jsonb_build_object('success', false, 'error', 'SHIFT_NOT_FOUND');
    END IF;
    IF v_shift.personnel_id <> v_personnel_id THEN
        RETURN jsonb_build_object('success', false, 'error', 'SHIFT_OWNERSHIP_MISMATCH');
    END IF;

    -- Deterministic event-bound private storage path
    v_expected_path := 'selfies/' || v_shift.subsidiary || '/' || v_personnel_id || '/' || v_shift.shift_id::text || '/' || p_event_id::text || '.jpg';

    -- Idempotency awareness if already confirmed
    SELECT media_id INTO v_existing_media
    FROM public.attendance_event_media
    WHERE event_id = p_event_id AND media_type = 'SELFIE';

    RETURN jsonb_build_object(
        'success', true,
        'bucket', v_bucket,
        'storage_path', v_expected_path,
        'event_id', p_event_id,
        'shift_id', v_shift.shift_id,
        'personnel_id', v_personnel_id,
        'subsidiary', v_shift.subsidiary,
        'already_confirmed', (v_existing_media.media_id IS NOT NULL),
        'media_id', v_existing_media.media_id
    );
END;
$$;

REVOKE ALL ON FUNCTION public.request_attendance_selfie_upload(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.request_attendance_selfie_upload(UUID) TO authenticated;

-- 3. CONFIRM ATTENDANCE SELFIE UPLOAD RPC (Verifies Physical Object + Idempotency)
CREATE OR REPLACE FUNCTION public.confirm_attendance_selfie_upload(
    p_event_id UUID,
    p_storage_path TEXT,
    p_byte_size INT,
    p_sha256_hash TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_uid UUID := auth.uid();
    v_personnel_id TEXT;
    v_event RECORD;
    v_shift RECORD;
    v_expected_path TEXT;
    v_bucket TEXT := 'attendance-v2-media-private';
    v_media_id UUID;
    v_existing_media RECORD;
    v_object_exists BOOLEAN := false;
BEGIN
    IF v_uid IS NULL THEN
        RETURN jsonb_build_object('success', false, 'error', 'NOT_AUTHENTICATED');
    END IF;

    IF p_event_id IS NULL THEN
        RETURN jsonb_build_object('success', false, 'error', 'INVALID_EVENT_ID');
    END IF;

    v_personnel_id := public.get_authoritative_personnel_id();
    IF v_personnel_id IS NULL THEN
        RETURN jsonb_build_object('success', false, 'error', 'IDENTITY_RESOLUTION_FAILED');
    END IF;

    -- Validate byte size (must be positive and within 5 MB bucket limit)
    IF p_byte_size IS NULL OR p_byte_size <= 0 THEN
        RETURN jsonb_build_object('success', false, 'error', 'INVALID_BYTE_SIZE');
    END IF;
    IF p_byte_size > 5242880 THEN
        RETURN jsonb_build_object('success', false, 'error', 'INVALID_BYTE_SIZE_EXCEEDS_LIMIT');
    END IF;

    -- Validate strict 64-char hex SHA-256 checksum
    IF p_sha256_hash IS NULL OR p_sha256_hash !~ '^[0-9a-fA-F]{64}$' THEN
        RETURN jsonb_build_object('success', false, 'error', 'INVALID_SHA256_HASH');
    END IF;

    -- Locate immutable attendance event
    SELECT * INTO v_event FROM public.attendance_events WHERE event_id = p_event_id;
    IF v_event.event_id IS NULL THEN
        RETURN jsonb_build_object('success', false, 'error', 'EVENT_NOT_FOUND');
    END IF;

    -- Enforce strict event ownership
    IF v_event.personnel_id <> v_personnel_id OR v_event.auth_user_id <> v_uid THEN
        RETURN jsonb_build_object('success', false, 'error', 'EVENT_OWNERSHIP_MISMATCH');
    END IF;

    -- Locate parent shift and enforce ownership
    SELECT * INTO v_shift FROM public.attendance_shifts WHERE shift_id = v_event.shift_id;
    IF v_shift.shift_id IS NULL THEN
        RETURN jsonb_build_object('success', false, 'error', 'SHIFT_NOT_FOUND');
    END IF;
    IF v_shift.personnel_id <> v_personnel_id THEN
        RETURN jsonb_build_object('success', false, 'error', 'SHIFT_OWNERSHIP_MISMATCH');
    END IF;

    -- Validate path strictly against deterministic server path
    v_expected_path := 'selfies/' || v_shift.subsidiary || '/' || v_personnel_id || '/' || v_shift.shift_id::text || '/' || p_event_id::text || '.jpg';
    IF p_storage_path IS NULL OR p_storage_path <> v_expected_path THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', 'INVALID_STORAGE_PATH',
            'expected_path', v_expected_path,
            'received_path', p_storage_path
        );
    END IF;

    -- Verify the binary object actually exists in private Storage before confirming
    SELECT EXISTS (
        SELECT 1
        FROM storage.objects o
        WHERE o.bucket_id = v_bucket
          AND o.name = v_expected_path
    ) INTO v_object_exists;

    IF NOT v_object_exists THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', 'STORAGE_OBJECT_NOT_FOUND',
            'storage_path', v_expected_path
        );
    END IF;

    -- Idempotent return if media was already confirmed for this event
    SELECT * INTO v_existing_media
    FROM public.attendance_event_media
    WHERE event_id = p_event_id AND media_type = 'SELFIE';

    IF v_existing_media.media_id IS NOT NULL THEN
        RETURN jsonb_build_object(
            'success', true,
            'status', 'ALREADY_CONFIRMED',
            'media_id', v_existing_media.media_id,
            'event_id', p_event_id,
            'storage_path', v_expected_path
        );
    END IF;

    v_media_id := gen_random_uuid();
    INSERT INTO public.attendance_event_media (
        media_id, event_id, media_type, storage_bucket, storage_path,
        mime_type, file_size_bytes, sha256_hash, captured_at, uploaded_at
    ) VALUES (
        v_media_id, p_event_id, 'SELFIE', v_bucket, v_expected_path,
        'image/jpeg', p_byte_size, lower(p_sha256_hash), now(), now()
    );

    RETURN jsonb_build_object(
        'success', true,
        'status', 'CONFIRMED',
        'media_id', v_media_id,
        'event_id', p_event_id,
        'storage_path', v_expected_path
    );
END;
$$;

REVOKE ALL ON FUNCTION public.confirm_attendance_selfie_upload(UUID, TEXT, INT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.confirm_attendance_selfie_upload(UUID, TEXT, INT, TEXT) TO authenticated;

-- 4. Event-Bound Private Storage RLS Policies on storage.objects
-- Replaces mismatched foldername[1]=auth.uid() staging policies with deterministic
-- selfies/{subsidiary}/{personnel_id}/{shift_id}/{event_id}.jpg enforcement.
-- No UPDATE or DELETE policies are granted to authenticated (prevents overwrites/tampering).
DROP POLICY IF EXISTS "stg_att_media_insert_own" ON storage.objects;
DROP POLICY IF EXISTS "stg_att_media_insert_own_event" ON storage.objects;
DROP POLICY IF EXISTS "stg_att_media_select_own_or_admin" ON storage.objects;

CREATE POLICY "stg_att_media_insert_own_event"
ON storage.objects
FOR INSERT
TO authenticated
WITH CHECK (
    bucket_id = 'attendance-v2-media-private'
    AND (storage.foldername(name))[1] = 'selfies'
    AND (storage.foldername(name))[3] = public.get_authoritative_personnel_id()
    AND EXISTS (
        SELECT 1
        FROM public.attendance_events e
        JOIN public.attendance_shifts s ON s.shift_id = e.shift_id
        WHERE e.personnel_id = public.get_authoritative_personnel_id()
          AND e.auth_user_id = auth.uid()
          AND s.personnel_id = e.personnel_id
          AND name = 'selfies/' || s.subsidiary || '/' || e.personnel_id || '/' || s.shift_id::text || '/' || e.event_id::text || '.jpg'
    )
);

CREATE POLICY "stg_att_media_select_own_or_admin"
ON storage.objects
FOR SELECT
TO authenticated
USING (
    bucket_id = 'attendance-v2-media-private'
    AND (
        (
            (storage.foldername(name))[1] = 'selfies'
            AND (storage.foldername(name))[3] = public.get_authoritative_personnel_id()
        )
        OR public.get_caller_role() IN ('Manager', 'HR')
    )
);

COMMIT;

-- ==============================================================================
-- SECURE RECOVERY PROCEDURE (DO NOT REOPEN PUBLIC ACCESS):
-- To safely suspend selfie uploads without weakening bucket privacy:
--   REVOKE EXECUTE ON FUNCTION public.request_attendance_selfie_upload(UUID) FROM authenticated;
--   REVOKE EXECUTE ON FUNCTION public.confirm_attendance_selfie_upload(UUID, TEXT, INT, TEXT) FROM authenticated;
--   DROP POLICY IF EXISTS "stg_att_media_insert_own_event" ON storage.objects;
-- ==============================================================================
