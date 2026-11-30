-- ==============================================================================
-- STAGING-ONLY REMEDIATION: V6-PEND-029 (PASS 15J-P6B)
-- Authoritative Inactive-Personnel Guard on issue_attendance_offline_lease
-- ==============================================================================
-- Target: Isolated Staging Project ONLY (pxgvqszeqvoldhiozvko)
-- Prohibited Target: Production (dvkkxwtqonjgrvloisid) — DO NOT APPLY TO PRODUCTION
-- Fixes:
--   1. Enforces mx_personnel.status = 'Active' inside issue_attendance_offline_lease
--   2. Fails closed on Inactive, Terminated, NULL, missing, or ambiguous personnel rows
--   3. Rejects empty/whitespace p_device_id
--   4. Ensures BOTH callable overloads (4-param & 5-param) cannot bypass the guard
--   5. Enforces REVOKE ALL FROM PUBLIC, anon + GRANT EXECUTE TO authenticated
-- ==============================================================================

BEGIN;

CREATE OR REPLACE FUNCTION public.issue_attendance_offline_lease(
    p_device_id TEXT,
    p_duration_hours INTEGER DEFAULT 72,
    p_client_release_id INTEGER DEFAULT 48,
    p_client_app_version TEXT DEFAULT 'v5.0.8'::text
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_uid UUID := auth.uid();
    v_personnel_id TEXT;
    v_personnel_count INT := 0;
    v_personnel_status TEXT;
    v_subsidiary TEXT;
    v_lease_id UUID;
    v_valid_from TIMESTAMPTZ := now();
    v_valid_until TIMESTAMPTZ;
    v_max_duration INT := 72;
    v_protocol_version INT := 2;
    v_system_state TEXT;
    v_project RECORD;
    v_geofence RECORD;
    v_scopes JSONB := '[]'::jsonb;
    v_assigned_count INT := 0;
BEGIN
    IF v_uid IS NULL THEN
        RETURN jsonb_build_object('success', false, 'error', 'NOT_AUTHENTICATED');
    END IF;

    IF p_device_id IS NULL OR length(trim(p_device_id)) = 0 THEN
        RETURN jsonb_build_object('success', false, 'error', 'INVALID_DEVICE_ID');
    END IF;

    -- Validate control state
    SELECT system_state, max_offline_lease_duration_hours, protocol_version
    INTO v_system_state, v_max_duration, v_protocol_version
    FROM public.attendance_v2_control WHERE control_id = 1;

    IF v_system_state IS NULL OR v_system_state = 'LEGACY_ACTIVE' THEN
        RETURN jsonb_build_object('success', false, 'error', 'V2_DISABLED', 'reason', 'LEGACY_ACTIVE');
    END IF;

    -- Resolve authoritative personnel ID
    v_personnel_id := public.get_authoritative_personnel_id();
    IF v_personnel_id IS NULL THEN
        RETURN jsonb_build_object('success', false, 'error', 'IDENTITY_RESOLUTION_FAILED');
    END IF;

    -- Verify exact single personnel record and authoritative Active status (fail closed)
    SELECT count(*) INTO v_personnel_count
    FROM public.mx_personnel
    WHERE id = v_personnel_id;

    IF v_personnel_count = 0 THEN
        RETURN jsonb_build_object('success', false, 'error', 'PERSONNEL_RECORD_NOT_FOUND');
    END IF;
    IF v_personnel_count > 1 THEN
        RETURN jsonb_build_object('success', false, 'error', 'AMBIGUOUS_PERSONNEL_MAPPING');
    END IF;

    SELECT status, subsidiary
    INTO v_personnel_status, v_subsidiary
    FROM public.mx_personnel
    WHERE id = v_personnel_id;

    IF v_personnel_status IS NULL OR trim(v_personnel_status) <> 'Active' THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', 'PERSONNEL_INACTIVE',
            'status', COALESCE(v_personnel_status, 'NULL')
        );
    END IF;

    IF v_subsidiary IS NULL THEN
        SELECT subsidiary INTO v_subsidiary FROM public.profiles WHERE id = v_uid;
    END IF;
    IF v_subsidiary IS NULL THEN
        RETURN jsonb_build_object('success', false, 'error', 'SUBSIDIARY_UNRESOLVED');
    END IF;

    -- Bound duration
    IF p_duration_hours IS NULL OR p_duration_hours <= 0 OR p_duration_hours > v_max_duration THEN
        p_duration_hours := v_max_duration;
    END IF;
    v_valid_until := v_valid_from + (p_duration_hours || ' hours')::interval;

    v_lease_id := gen_random_uuid();

    -- Insert lease header
    INSERT INTO public.attendance_offline_leases (
        lease_id, auth_user_id, personnel_id, valid_from, valid_until,
        attendance_protocol_version, client_release_id, client_app_version, device_id,
        is_revoked, issued_at
    ) VALUES (
        v_lease_id, v_uid, v_personnel_id, v_valid_from, v_valid_until,
        v_protocol_version, p_client_release_id, p_client_app_version, trim(p_device_id),
        FALSE, v_valid_from
    );

    -- Find all projects assigned to this personnel
    FOR v_project IN
        SELECT id, name FROM public.projects
        WHERE (v_uid)::text = ANY(assigned_personnel) OR v_personnel_id = ANY(assigned_personnel)
    LOOP
        SELECT * INTO v_geofence
        FROM public.project_geofence_versions
        WHERE project_id = v_project.id
        ORDER BY effective_from DESC LIMIT 1;

        IF v_geofence.version_id IS NOT NULL THEN
            INSERT INTO public.attendance_offline_lease_scopes (
                scope_id, lease_id, project_id, geofence_version_id,
                warehouse_bypass_allowed, home_office_allowed
            ) VALUES (
                gen_random_uuid(), v_lease_id, v_project.id, v_geofence.version_id,
                v_geofence.warehouse_bypass_allowed, v_geofence.home_office_allowed
            );

            v_scopes := v_scopes || jsonb_build_object(
                'project_id', v_project.id,
                'project_name', v_project.name,
                'geofence_version_id', v_geofence.version_id,
                'latitude', v_geofence.latitude,
                'longitude', v_geofence.longitude,
                'radius_meters', v_geofence.radius_meters,
                'accuracy_threshold_meters', v_geofence.accuracy_threshold_meters,
                'warehouse_bypass_allowed', v_geofence.warehouse_bypass_allowed,
                'home_office_allowed', v_geofence.home_office_allowed
            );
            v_assigned_count := v_assigned_count + 1;
        END IF;
    END LOOP;

    RETURN jsonb_build_object(
        'success', true,
        'lease_id', v_lease_id,
        'auth_user_id', v_uid,
        'personnel_id', v_personnel_id,
        'subsidiary', v_subsidiary,
        'valid_from', v_valid_from,
        'valid_until', v_valid_until,
        'attendance_protocol_version', v_protocol_version,
        'assigned_scopes_count', v_assigned_count,
        'scopes', v_scopes
    );
END;
$$;

-- Re-verify 5-param overload strictly delegates to the hardened 4-param overload
CREATE OR REPLACE FUNCTION public.issue_attendance_offline_lease(
    p_device_id TEXT,
    p_device_platform TEXT,
    p_client_release_id INTEGER,
    p_client_app_version TEXT,
    p_duration_hours INTEGER DEFAULT 24
)
RETURNS JSONB
LANGUAGE sql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
    SELECT public.issue_attendance_offline_lease(
        p_device_id := p_device_id,
        p_duration_hours := p_duration_hours,
        p_client_release_id := p_client_release_id,
        p_client_app_version := p_client_app_version
    );
$$;

REVOKE ALL ON FUNCTION public.issue_attendance_offline_lease(TEXT, INTEGER, INTEGER, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.issue_attendance_offline_lease(TEXT, INTEGER, INTEGER, TEXT) TO authenticated;

REVOKE ALL ON FUNCTION public.issue_attendance_offline_lease(TEXT, TEXT, INTEGER, TEXT, INTEGER) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.issue_attendance_offline_lease(TEXT, TEXT, INTEGER, TEXT, INTEGER) TO authenticated;

COMMIT;

-- ==============================================================================
-- SECURE RECOVERY PROCEDURE (DO NOT RESTORE UNAUTHORIZED INACTIVE LEASE ACCESS):
-- To safely halt offline lease issuance during an incident without reopening V6-PEND-029:
--   REVOKE EXECUTE ON FUNCTION public.issue_attendance_offline_lease(TEXT, INTEGER, INTEGER, TEXT) FROM authenticated;
--   REVOKE EXECUTE ON FUNCTION public.issue_attendance_offline_lease(TEXT, TEXT, INTEGER, TEXT, INTEGER) FROM authenticated;
-- ==============================================================================
