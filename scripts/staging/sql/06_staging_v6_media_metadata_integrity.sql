-- ==============================================================================
-- STAGING-ONLY ADDITIVE REMEDIATION: V6-PEND-034 (PASS 15J-P6B FINAL CLOSURE)
-- Authoritative Storage Metadata Verification for confirm_attendance_selfie_upload
-- ==============================================================================
-- Target: Isolated Staging Project ONLY (pxgvqszeqvoldhiozvko)
-- Prohibited Target: Production (dvkkxwtqonjgrvloisid) — DO NOT APPLY TO PRODUCTION
-- Owner Policy: MEDIA INTEGRITY OPTION A APPROVED
--   1. Verifies actual uploaded object size from trusted storage.objects.metadata->>'size'
--      and requires submitted p_byte_size to match exactly (within 5 MB limit).
--   2. Rejects missing, malformed, non-positive, or > 5 MB size metadata.
--   3. Verifies available storage.objects.metadata->>'mimetype' against approved MIME types
--      ('image/jpeg', 'image/png', 'image/webp'). Note: Storage content-type metadata is NOT
--      proof of binary format or live camera capture.
--   4. Retains p_sha256_hash as UNVERIFIED CLIENT-REPORTED METADATA (format-validated 64-hex);
--      explicitly returns checksum_verification = 'CLIENT_REPORTED_UNVERIFIED'.
--   5. Preserves historical confirmed records via idempotency-first return (never retroactively
--      invalidates or mutates existing attendance_event_media rows).
-- ==============================================================================

BEGIN;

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
    v_obj RECORD;
    v_raw_size TEXT;
    v_actual_size BIGINT;
    v_actual_mime TEXT;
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

    -- Locate immutable attendance event & enforce strict event ownership
    SELECT * INTO v_event FROM public.attendance_events WHERE event_id = p_event_id;
    IF v_event.event_id IS NULL THEN
        RETURN jsonb_build_object('success', false, 'error', 'EVENT_NOT_FOUND');
    END IF;

    IF v_event.personnel_id <> v_personnel_id OR v_event.auth_user_id <> v_uid THEN
        RETURN jsonb_build_object('success', false, 'error', 'EVENT_OWNERSHIP_MISMATCH');
    END IF;

    -- Locate parent shift & enforce shift ownership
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

    -- Idempotency-first check: preserve historical confirmed records without retroactive mutation
    SELECT * INTO v_existing_media
    FROM public.attendance_event_media
    WHERE event_id = p_event_id AND media_type = 'SELFIE';

    IF v_existing_media.media_id IS NOT NULL THEN
        RETURN jsonb_build_object(
            'success', true,
            'status', 'ALREADY_CONFIRMED',
            'media_id', v_existing_media.media_id,
            'event_id', p_event_id,
            'storage_path', v_existing_media.storage_path,
            'file_size_bytes', v_existing_media.file_size_bytes,
            'mime_type', v_existing_media.mime_type,
            'checksum_verification', 'CLIENT_REPORTED_UNVERIFIED'
        );
    END IF;

    -- Validate submitted byte size bounds (1 byte .. 5 MB)
    IF p_byte_size IS NULL OR p_byte_size <= 0 THEN
        RETURN jsonb_build_object('success', false, 'error', 'INVALID_BYTE_SIZE');
    END IF;
    IF p_byte_size > 5242880 THEN
        RETURN jsonb_build_object('success', false, 'error', 'INVALID_BYTE_SIZE_EXCEEDS_LIMIT');
    END IF;

    -- Validate client-reported SHA-256 format (64-char hex; NOT server-verified against object bytes)
    IF p_sha256_hash IS NULL OR p_sha256_hash !~ '^[0-9a-fA-F]{64}$' THEN
        RETURN jsonb_build_object('success', false, 'error', 'INVALID_SHA256_HASH');
    END IF;

    -- Verify physical object exists in exact private bucket and inspect authoritative Storage metadata
    SELECT o.id, o.metadata
    INTO v_obj
    FROM storage.objects o
    WHERE o.bucket_id = v_bucket
      AND o.name = v_expected_path
    LIMIT 1;

    IF v_obj.id IS NULL THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', 'STORAGE_OBJECT_NOT_FOUND',
            'storage_path', v_expected_path
        );
    END IF;

    -- Verify authoritative Storage size metadata (must exist, be integer, 1..5242880, and match declared p_byte_size)
    v_raw_size := NULLIF(trim(COALESCE(v_obj.metadata->>'size', '')), '');
    IF v_raw_size IS NULL OR v_raw_size !~ '^[0-9]+$' THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', 'INVALID_STORAGE_SIZE_METADATA'
        );
    END IF;

    v_actual_size := v_raw_size::bigint;
    IF v_actual_size <= 0 THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', 'INVALID_STORAGE_SIZE_METADATA'
        );
    END IF;
    IF v_actual_size > 5242880 THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', 'STORAGE_OBJECT_EXCEEDS_LIMIT',
            'actual_size', v_actual_size
        );
    END IF;
    IF p_byte_size::bigint <> v_actual_size THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', 'BYTE_SIZE_MISMATCH',
            'declared_size', p_byte_size,
            'actual_size', v_actual_size
        );
    END IF;

    -- Verify authoritative Storage content-type metadata against approved image MIME types
    v_actual_mime := lower(NULLIF(trim(COALESCE(v_obj.metadata->>'mimetype', '')), ''));
    IF v_actual_mime IS NULL OR v_actual_mime NOT IN ('image/jpeg', 'image/png', 'image/webp') THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', 'UNSUPPORTED_STORAGE_CONTENT_TYPE',
            'actual_content_type', v_actual_mime
        );
    END IF;

    v_media_id := gen_random_uuid();
    INSERT INTO public.attendance_event_media (
        media_id, event_id, media_type, storage_bucket, storage_path,
        mime_type, file_size_bytes, sha256_hash, captured_at, uploaded_at
    ) VALUES (
        v_media_id, p_event_id, 'SELFIE', v_bucket, v_expected_path,
        v_actual_mime, v_actual_size, lower(p_sha256_hash), now(), now()
    );

    RETURN jsonb_build_object(
        'success', true,
        'status', 'CONFIRMED',
        'media_id', v_media_id,
        'event_id', p_event_id,
        'storage_path', v_expected_path,
        'file_size_bytes', v_actual_size,
        'mime_type', v_actual_mime,
        'checksum_verification', 'CLIENT_REPORTED_UNVERIFIED'
    );
END;
$$;

REVOKE ALL ON FUNCTION public.confirm_attendance_selfie_upload(UUID, TEXT, INT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.confirm_attendance_selfie_upload(UUID, TEXT, INT, TEXT) TO authenticated;

COMMIT;

-- ==============================================================================
-- SECURE RECOVERY PROCEDURE (DO NOT REOPEN PUBLIC ACCESS):
-- To safely suspend selfie confirmations without weakening bucket privacy:
--   REVOKE EXECUTE ON FUNCTION public.confirm_attendance_selfie_upload(UUID, TEXT, INT, TEXT) FROM authenticated;
-- ==============================================================================
