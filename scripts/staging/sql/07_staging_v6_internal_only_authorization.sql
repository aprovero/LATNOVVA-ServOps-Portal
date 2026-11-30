-- ==============================================================================
-- STAGING-ONLY ADDITIVE AUTHORIZATION OVERLAY: V6-PEND-032 (PASS 15J-P6D)
-- Permanent Retirement of External Customer Access (Five-Role Internal Portal)
-- ==============================================================================
-- Target: Isolated Staging Project ONLY (pxgvqszeqvoldhiozvko)
-- Prohibited Target: Production (dvkkxwtqonjgrvloisid) — DO NOT APPLY TO PRODUCTION
-- Active Internal Roles (ONLY): Manager, HR, Supervisor, Office, Tech
-- Retired Role: Customer (historical rows preserved non-destructively; ALL access denied)
--
-- Guarantees:
--   1. Fail-closed 5-role active internal authorization boundary (is_internal_staff)
--      denies Customer, NULL, empty, unknown, malformed, or missing profiles.
--   2. get_authoritative_personnel_id() returns NULL immediately for non-internal roles.
--   3. Removes Customer SELECT/WRITE branches across ALL protected public tables and
--      replaces permissive authenticated USING(true) policies with is_internal_staff().
--   4. Blocks creating new Customer accounts, changing any user to Customer, or
--      unrestricted conversion of historical Customer identities into internal staff
--      across admin_create_user, admin_update_user, guard_profiles_sensitive_fields,
--      and guard_mx_personnel_self_update.
--   5. Enforces is_internal_staff() on private Storage policies (attendance-v2-media-private)
--      while preserving all P6B media metadata integrity and inactive-personnel guards.
--   6. Preserves clients master data, projects.client_id, historical Customer rows,
--      and all authorized 5-role internal workflows without broadening internal access.
-- ==============================================================================

BEGIN;

-- ------------------------------------------------------------------------------
-- 1. Core Five-Role Authorization Helpers (SECURITY DEFINER, fixed search_path)
-- ------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_caller_role()
RETURNS text
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
    SELECT trim(COALESCE(role, ''))
    FROM public.profiles
    WHERE id = auth.uid()
    LIMIT 1;
$$;

CREATE OR REPLACE FUNCTION public.is_internal_staff()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
    SELECT COALESCE(
        auth.uid() IS NOT NULL
        AND public.get_caller_role() IN ('Manager', 'HR', 'Supervisor', 'Office', 'Tech'),
        false
    );
$$;

CREATE OR REPLACE FUNCTION public.get_authoritative_personnel_id()
RETURNS text
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_uid UUID := auth.uid();
    v_user_email TEXT;
    v_personnel_ids TEXT[];
BEGIN
    IF v_uid IS NULL THEN
        RETURN NULL;
    END IF;

    -- Fail closed for retired Customer, NULL, unknown, malformed, or missing profiles
    IF NOT public.is_internal_staff() THEN
        RETURN NULL;
    END IF;

    -- Branch 1: Direct UUID-string primary key match
    SELECT ARRAY_AGG(id) INTO v_personnel_ids
    FROM public.mx_personnel
    WHERE id = v_uid::TEXT;

    IF array_length(v_personnel_ids, 1) = 1 THEN
        RETURN v_personnel_ids[1];
    END IF;

    -- Branch 2: Authoritative auth.users.email ONLY (never mutable profiles.email or JWT email)
    SELECT lower(trim(email)) INTO v_user_email
    FROM auth.users
    WHERE id = v_uid;

    IF v_user_email IS NULL OR v_user_email = '' THEN
        RETURN NULL;
    END IF;

    SELECT ARRAY_AGG(id) INTO v_personnel_ids
    FROM public.mx_personnel
    WHERE lower(trim(email)) = v_user_email;

    -- Fail closed if 0 or >1 (ambiguous) matches
    IF array_length(v_personnel_ids, 1) = 1 THEN
        RETURN v_personnel_ids[1];
    END IF;

    RETURN NULL;
END;
$$;

REVOKE ALL ON FUNCTION public.get_caller_role() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_caller_role() TO authenticated;

REVOKE ALL ON FUNCTION public.is_internal_staff() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_internal_staff() TO authenticated;

REVOKE ALL ON FUNCTION public.get_authoritative_personnel_id() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_authoritative_personnel_id() TO authenticated;

-- 1d. public.can_read_attendance_shift — remove retired Customer client_id branch
CREATE OR REPLACE FUNCTION public.can_read_attendance_shift(
    p_shift_personnel_id text,
    p_shift_project_id uuid,
    p_shift_subsidiary text
)
RETURNS boolean
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_uid UUID := auth.uid();
    v_caller_personnel_id TEXT;
    v_caller_role TEXT;
    v_caller_subsidiary TEXT;
    v_is_supervisor_of BOOLEAN := FALSE;
    v_is_assigned_project BOOLEAN := FALSE;
BEGIN
    IF v_uid IS NULL THEN
        RETURN FALSE;
    END IF;

    -- Fail closed for retired Customer, NULL, unknown, malformed, or missing profiles
    IF NOT public.is_internal_staff() THEN
        RETURN FALSE;
    END IF;

    -- Worker / Tech / Internal staff: Own attendance
    v_caller_personnel_id := public.get_authoritative_personnel_id();
    IF v_caller_personnel_id IS NOT NULL AND v_caller_personnel_id = p_shift_personnel_id THEN
        RETURN TRUE;
    END IF;

    SELECT trim(COALESCE(role, '')), subsidiary
    INTO v_caller_role, v_caller_subsidiary
    FROM public.profiles
    WHERE id = v_uid;

    IF v_caller_role NOT IN ('Manager', 'HR', 'Supervisor', 'Office', 'Tech') THEN
        RETURN FALSE;
    END IF;

    -- Fail-closed cross-subsidiary boundary
    IF v_caller_subsidiary IS DISTINCT FROM p_shift_subsidiary THEN
        RETURN FALSE;
    END IF;

    -- Manager / HR: Full visibility within their own subsidiary
    IF v_caller_role IN ('Manager', 'HR') THEN
        RETURN TRUE;
    END IF;

    -- Supervisor: Direct reports + assigned site leads within subsidiary
    IF v_caller_role = 'Supervisor' THEN
        SELECT EXISTS (
            SELECT 1 FROM public.mx_personnel
            WHERE id = p_shift_personnel_id AND supervisor_id = v_caller_personnel_id
        ) INTO v_is_supervisor_of;

        IF v_is_supervisor_of THEN
            RETURN TRUE;
        END IF;

        SELECT EXISTS (
            SELECT 1 FROM public.projects
            WHERE id = p_shift_project_id
              AND (
                  (v_uid)::text = ANY(assigned_personnel)
                  OR (v_caller_personnel_id IS NOT NULL AND v_caller_personnel_id = ANY(assigned_personnel))
                  OR v_uid = ANY(site_lead_ids)
              )
        ) INTO v_is_assigned_project;

        IF v_is_assigned_project THEN
            RETURN TRUE;
        END IF;
    END IF;

    -- Office: Assigned projects within subsidiary
    IF v_caller_role = 'Office' THEN
        SELECT EXISTS (
            SELECT 1 FROM public.projects
            WHERE id = p_shift_project_id
              AND (
                  (v_uid)::text = ANY(assigned_personnel)
                  OR (v_caller_personnel_id IS NOT NULL AND v_caller_personnel_id = ANY(assigned_personnel))
              )
        ) INTO v_is_assigned_project;

        IF v_is_assigned_project THEN
            RETURN TRUE;
        END IF;
    END IF;

    RETURN FALSE;
END;
$$;

REVOKE ALL ON FUNCTION public.can_read_attendance_shift(text, uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.can_read_attendance_shift(text, uuid, text) TO authenticated;

-- ------------------------------------------------------------------------------
-- 2. Database RLS Retirement Across ALL Protected Public Tables
-- ------------------------------------------------------------------------------

-- 2a. public.clients — internal staff SELECT only (preserve Manager/HR write)
DROP POLICY IF EXISTS "v6_clients_staff_or_own_customer_select" ON public.clients;
DROP POLICY IF EXISTS "v6_clients_internal_staff_select" ON public.clients;
CREATE POLICY "v6_clients_internal_staff_select"
ON public.clients
FOR SELECT
TO authenticated
USING (public.is_internal_staff());

-- 2b. public.projects — internal staff SELECT only (preserve Manager/HR write & Supervisor scoped update)
DROP POLICY IF EXISTS "v6_projects_staff_or_own_customer_select" ON public.projects;
DROP POLICY IF EXISTS "v6_projects_internal_staff_select" ON public.projects;
CREATE POLICY "v6_projects_internal_staff_select"
ON public.projects
FOR SELECT
TO authenticated
USING (public.is_internal_staff());

-- 2c. public.profiles — deny Customer even own-profile SELECT/UPDATE; preserve Manager/HR admin visibility
DROP POLICY IF EXISTS "v6_profiles_select_own_or_admin" ON public.profiles;
CREATE POLICY "v6_profiles_select_own_or_admin"
ON public.profiles
FOR SELECT
TO authenticated
USING (
    (id = auth.uid() AND public.is_internal_staff())
    OR public.get_caller_role() IN ('Manager', 'HR')
);

DROP POLICY IF EXISTS "v6_profiles_update_own" ON public.profiles;
CREATE POLICY "v6_profiles_update_own"
ON public.profiles
FOR UPDATE
TO authenticated
USING (id = auth.uid() AND public.is_internal_staff())
WITH CHECK (id = auth.uid() AND public.is_internal_staff());

-- 2d. public.mx_personnel — remove Customer from HR non-Manager INSERT/UPDATE policies
DROP POLICY IF EXISTS "stg_hf02_mx_personnel_hr_insert_non_manager" ON public.mx_personnel;
CREATE POLICY "stg_hf02_mx_personnel_hr_insert_non_manager"
ON public.mx_personnel
FOR INSERT
TO authenticated
WITH CHECK (
    public.get_caller_role() = 'HR'
    AND app_role IN ('HR', 'Supervisor', 'Office', 'Tech')
);

DROP POLICY IF EXISTS "stg_hf02_mx_personnel_hr_update_non_manager" ON public.mx_personnel;
CREATE POLICY "stg_hf02_mx_personnel_hr_update_non_manager"
ON public.mx_personnel
FOR UPDATE
TO authenticated
USING (
    public.get_caller_role() = 'HR'
    AND trim(COALESCE(app_role, '')) NOT IN ('Manager', 'Customer')
)
WITH CHECK (
    public.get_caller_role() = 'HR'
    AND app_role IN ('HR', 'Supervisor', 'Office', 'Tech')
);

-- 2e. Close permissive authenticated USING(true) / WITH CHECK(true) policies on operational tables
DROP POLICY IF EXISTS "stg_app_version_logs_insert" ON public.app_version_logs;
CREATE POLICY "stg_app_version_logs_insert"
ON public.app_version_logs
FOR INSERT
TO authenticated
WITH CHECK (public.is_internal_staff());

DROP POLICY IF EXISTS "stg_attendance_locations_read" ON public.attendance_locations;
CREATE POLICY "stg_attendance_locations_read"
ON public.attendance_locations
FOR SELECT
TO authenticated
USING (public.is_internal_staff());

DROP POLICY IF EXISTS "stg_attendance_project_locations_read" ON public.attendance_project_locations;
CREATE POLICY "stg_attendance_project_locations_read"
ON public.attendance_project_locations
FOR SELECT
TO authenticated
USING (public.is_internal_staff());

DROP POLICY IF EXISTS "p_select_attendance_v2_control" ON public.attendance_v2_control;
CREATE POLICY "p_select_attendance_v2_control"
ON public.attendance_v2_control
FOR SELECT
TO authenticated
USING (public.is_internal_staff());

DROP POLICY IF EXISTS "p_select_project_geofence_versions" ON public.project_geofence_versions;
CREATE POLICY "p_select_project_geofence_versions"
ON public.project_geofence_versions
FOR SELECT
TO authenticated
USING (public.is_internal_staff());

DROP POLICY IF EXISTS "p_select_attendance_offline_leases" ON public.attendance_offline_leases;
CREATE POLICY "p_select_attendance_offline_leases"
ON public.attendance_offline_leases
FOR SELECT
TO authenticated
USING (
    (auth_user_id = auth.uid() AND public.is_internal_staff())
    OR public.get_caller_role() IN ('Manager', 'HR', 'Supervisor')
);

DROP POLICY IF EXISTS "p_select_attendance_offline_lease_scopes" ON public.attendance_offline_lease_scopes;
CREATE POLICY "p_select_attendance_offline_lease_scopes"
ON public.attendance_offline_lease_scopes
FOR SELECT
TO authenticated
USING (
    EXISTS (
        SELECT 1
        FROM public.attendance_offline_leases l
        WHERE l.lease_id = attendance_offline_lease_scopes.lease_id
          AND (
              (l.auth_user_id = auth.uid() AND public.is_internal_staff())
              OR public.get_caller_role() IN ('Manager', 'HR', 'Supervisor')
          )
    )
);

DROP POLICY IF EXISTS "stg_user_feedback_self" ON public.user_feedback;
CREATE POLICY "stg_user_feedback_self"
ON public.user_feedback
FOR ALL
TO authenticated
USING (user_id = auth.uid() AND public.is_internal_staff())
WITH CHECK (user_id = auth.uid() AND public.is_internal_staff());

-- ------------------------------------------------------------------------------
-- 3. Private Storage RLS Policies — Defense-in-Depth Internal Staff Gate
-- ------------------------------------------------------------------------------
DROP POLICY IF EXISTS "stg_att_media_insert_own_event" ON storage.objects;
CREATE POLICY "stg_att_media_insert_own_event"
ON storage.objects
FOR INSERT
TO authenticated
WITH CHECK (
    public.is_internal_staff()
    AND bucket_id = 'attendance-v2-media-private'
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

DROP POLICY IF EXISTS "stg_att_media_select_own_or_admin" ON storage.objects;
CREATE POLICY "stg_att_media_select_own_or_admin"
ON storage.objects
FOR SELECT
TO authenticated
USING (
    public.is_internal_staff()
    AND bucket_id = 'attendance-v2-media-private'
    AND (
        (
            (storage.foldername(name))[1] = 'selfies'
            AND (storage.foldername(name))[3] = public.get_authoritative_personnel_id()
        )
        OR public.get_caller_role() IN ('Manager', 'HR')
    )
);

-- ------------------------------------------------------------------------------
-- 4. Administrative RPCs — Five-Role Allowlist & No Historical Customer Conversion
-- ------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.admin_create_user(
    user_email text,
    user_password text,
    user_role text,
    user_name text,
    user_client_id uuid DEFAULT NULL::uuid,
    user_subsidiary text DEFAULT 'MX'::text
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, extensions, pg_temp
AS $$
DECLARE
    caller_uid uuid;
    raw_caller_role text;
    clean_caller_role text;
    clean_requested_role text;
    clean_email text;
    clean_name text;
    clean_subsidiary text;
    effective_password text;
    new_uid uuid;
    encrypted_pw text;
    existing_uid uuid;
    existing_role text;
BEGIN
    caller_uid := auth.uid();
    IF caller_uid IS NULL THEN
        RAISE EXCEPTION 'Unauthorized: authentication required';
    END IF;

    SELECT role INTO raw_caller_role
    FROM public.profiles
    WHERE id = caller_uid;

    clean_caller_role := trim(COALESCE(raw_caller_role, ''));
    IF clean_caller_role NOT IN ('Manager', 'HR') THEN
        RAISE EXCEPTION 'Forbidden: Manager or HR role required to create users';
    END IF;

    clean_requested_role := trim(COALESCE(user_role, ''));
    IF clean_requested_role NOT IN ('Manager', 'HR', 'Supervisor', 'Office', 'Tech') THEN
        RAISE EXCEPTION 'Invalid role: % (only active internal roles Manager, HR, Supervisor, Office, Tech are permitted)', clean_requested_role;
    END IF;

    IF user_client_id IS NOT NULL THEN
        RAISE EXCEPTION 'Forbidden: internal staff accounts cannot be assigned a customer client_id';
    END IF;

    -- HR cannot create Manager accounts
    IF clean_caller_role = 'HR' AND clean_requested_role = 'Manager' THEN
        RAISE EXCEPTION 'Forbidden: HR cannot create Manager accounts';
    END IF;

    clean_email := lower(trim(COALESCE(user_email, '')));
    IF clean_email = '' OR position('@' in clean_email) = 0 THEN
        RAISE EXCEPTION 'Invalid email address';
    END IF;

    clean_name := COALESCE(NULLIF(trim(user_name), ''), split_part(clean_email, '@', 1));
    clean_subsidiary := CASE WHEN upper(trim(COALESCE(user_subsidiary, 'MX'))) = 'US' THEN 'US' ELSE 'MX' END;

    PERFORM set_config('app.trusted_admin_rpc', 'true', true);

    SELECT id INTO existing_uid
    FROM auth.users
    WHERE lower(email) = clean_email
    LIMIT 1;

    IF existing_uid IS NOT NULL THEN
        SELECT trim(COALESCE(role, '')) INTO existing_role
        FROM public.profiles
        WHERE id = existing_uid;

        -- Block unrestricted conversion of retired historical Customer identities into internal staff
        IF existing_role = 'Customer' THEN
            RAISE EXCEPTION 'Forbidden: historical Customer identities cannot be converted into active internal staff';
        END IF;

        IF clean_caller_role = 'HR' AND existing_role = 'Manager' THEN
            RAISE EXCEPTION 'Forbidden: HR cannot modify an existing Manager account';
        END IF;

        INSERT INTO public.profiles (id, email, name, role, client_id, subsidiary)
        VALUES (existing_uid, clean_email, clean_name, clean_requested_role, NULL, clean_subsidiary)
        ON CONFLICT (id) DO UPDATE SET
            email = EXCLUDED.email,
            name = EXCLUDED.name,
            role = EXCLUDED.role,
            client_id = NULL,
            subsidiary = EXCLUDED.subsidiary;

        UPDATE auth.users
        SET raw_app_meta_data = COALESCE(raw_app_meta_data, '{}'::jsonb)
              || jsonb_build_object('role', clean_requested_role, 'subsidiary', clean_subsidiary),
            raw_user_meta_data = COALESCE(raw_user_meta_data, '{}'::jsonb)
              || jsonb_build_object('full_name', clean_name, 'name', clean_name, 'role', clean_requested_role),
            updated_at = now()
        WHERE id = existing_uid;

        RETURN existing_uid;
    END IF;

    IF NULLIF(trim(COALESCE(user_password, '')), '') IS NULL THEN
        effective_password := encode(extensions.gen_random_bytes(24), 'base64');
    ELSE
        effective_password := trim(user_password);
    END IF;

    encrypted_pw := extensions.crypt(effective_password, extensions.gen_salt('bf'));
    new_uid := gen_random_uuid();

    INSERT INTO auth.users (
        instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
        raw_app_meta_data, raw_user_meta_data, created_at, updated_at,
        confirmation_token, email_change, email_change_token_new, recovery_token
    ) VALUES (
        '00000000-0000-0000-0000-000000000000',
        new_uid,
        'authenticated',
        'authenticated',
        clean_email,
        encrypted_pw,
        now(),
        jsonb_build_object(
            'provider', 'email',
            'providers', jsonb_build_array('email'),
            'role', clean_requested_role,
            'subsidiary', clean_subsidiary,
            'password_policy_version', 0
        ),
        jsonb_build_object(
            'full_name', clean_name,
            'name', clean_name,
            'role', clean_requested_role
        ),
        now(),
        now(),
        '', '', '', ''
    );

    INSERT INTO auth.identities (
        id, user_id, provider_id, identity_data, provider,
        last_sign_in_at, created_at, updated_at
    ) VALUES (
        gen_random_uuid(),
        new_uid,
        new_uid::text,
        jsonb_build_object('sub', new_uid::text, 'email', clean_email, 'email_verified', true),
        'email',
        now(), now(), now()
    )
    ON CONFLICT DO NOTHING;

    INSERT INTO public.profiles (id, email, name, role, client_id, subsidiary, password_policy_version)
    VALUES (new_uid, clean_email, clean_name, clean_requested_role, NULL, clean_subsidiary, 0)
    ON CONFLICT (id) DO UPDATE SET
        email = EXCLUDED.email,
        name = EXCLUDED.name,
        role = EXCLUDED.role,
        client_id = NULL,
        subsidiary = EXCLUDED.subsidiary;

    RETURN new_uid;
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_update_user(
    target_user_id uuid,
    new_email text DEFAULT NULL::text,
    new_password text DEFAULT NULL::text,
    new_role text DEFAULT NULL::text,
    new_client_id uuid DEFAULT NULL::uuid,
    new_name text DEFAULT NULL::text,
    new_subsidiary text DEFAULT NULL::text
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, extensions, pg_temp
AS $$
DECLARE
    caller_uid uuid;
    raw_caller_role text;
    clean_caller_role text;
    raw_target_role text;
    clean_target_role text;
    target_old_email text;
    resolved_personnel_id text;
    matched_personnel_ids text[];
    clean_new_role text;
    clean_email text;
    clean_name text;
    clean_subsidiary text;
    encrypted_pw text;
BEGIN
    caller_uid := auth.uid();
    IF caller_uid IS NULL THEN
        RAISE EXCEPTION 'Unauthorized: authentication required';
    END IF;

    SELECT role INTO raw_caller_role
    FROM public.profiles
    WHERE id = caller_uid;

    clean_caller_role := trim(COALESCE(raw_caller_role, ''));
    IF clean_caller_role NOT IN ('Manager', 'HR') THEN
        RAISE EXCEPTION 'Forbidden: Manager or HR role required to update users';
    END IF;

    SELECT role, NULLIF(lower(trim(COALESCE(email, ''))), '')
      INTO raw_target_role, target_old_email
    FROM public.profiles
    WHERE id = target_user_id;

    IF target_old_email IS NULL THEN
        SELECT NULLIF(lower(trim(COALESCE(email, ''))), '')
          INTO target_old_email
        FROM auth.users
        WHERE id = target_user_id;
    END IF;

    clean_target_role := trim(COALESCE(raw_target_role, ''));

    -- Block unrestricted conversion or reactivation of retired historical Customer accounts
    IF clean_target_role = 'Customer' THEN
        RAISE EXCEPTION 'Forbidden: historical Customer identities cannot be modified or converted into active internal staff';
    END IF;

    -- HR cannot mutate ANY field on an existing Manager account
    IF clean_caller_role = 'HR' AND clean_target_role = 'Manager' THEN
        RAISE EXCEPTION 'Forbidden: HR cannot modify existing Manager accounts';
    END IF;

    IF new_role IS NOT NULL AND trim(new_role) <> '' THEN
        clean_new_role := trim(new_role);
        IF clean_new_role NOT IN ('Manager', 'HR', 'Supervisor', 'Office', 'Tech') THEN
            RAISE EXCEPTION 'Invalid role: % (only active internal roles Manager, HR, Supervisor, Office, Tech are permitted)', clean_new_role;
        END IF;
        IF clean_caller_role = 'HR' AND clean_new_role = 'Manager' THEN
            RAISE EXCEPTION 'Forbidden: HR cannot promote users to Manager';
        END IF;
    ELSE
        clean_new_role := NULL;
    END IF;

    IF new_client_id IS NOT NULL THEN
        RAISE EXCEPTION 'Forbidden: internal staff accounts cannot be assigned a customer client_id';
    END IF;

    -- Resolve target mx_personnel row BEFORE any email mutation
    SELECT id INTO resolved_personnel_id
    FROM public.mx_personnel
    WHERE id = target_user_id::text;

    IF resolved_personnel_id IS NULL AND target_old_email IS NOT NULL THEN
        SELECT array_agg(id) INTO matched_personnel_ids
        FROM public.mx_personnel
        WHERE lower(trim(COALESCE(email, ''))) = target_old_email;

        IF COALESCE(array_length(matched_personnel_ids, 1), 0) = 1 THEN
            resolved_personnel_id := matched_personnel_ids[1];
        ELSIF COALESCE(array_length(matched_personnel_ids, 1), 0) > 1 THEN
            RAISE EXCEPTION 'Ambiguous personnel linkage: multiple mx_personnel rows share email %', target_old_email;
        END IF;
    END IF;

    clean_email := NULLIF(lower(trim(COALESCE(new_email, ''))), '');
    clean_name := NULLIF(trim(COALESCE(new_name, '')), '');
    IF new_subsidiary IS NOT NULL AND trim(new_subsidiary) <> '' THEN
        clean_subsidiary := CASE WHEN upper(trim(new_subsidiary)) = 'US' THEN 'US' ELSE 'MX' END;
    ELSE
        clean_subsidiary := NULL;
    END IF;

    PERFORM set_config('app.trusted_admin_rpc', 'true', true);

    IF clean_email IS NOT NULL THEN
        UPDATE auth.users
        SET email = clean_email,
            updated_at = now()
        WHERE id = target_user_id;

        UPDATE auth.identities
        SET identity_data = COALESCE(identity_data, '{}'::jsonb) || jsonb_build_object('email', clean_email),
            updated_at = now()
        WHERE user_id = target_user_id
          AND provider = 'email';
    END IF;

    IF new_password IS NOT NULL AND trim(new_password) <> '' THEN
        encrypted_pw := extensions.crypt(trim(new_password), extensions.gen_salt('bf'));
        UPDATE auth.users
        SET encrypted_password = encrypted_pw,
            updated_at = now()
        WHERE id = target_user_id;
    END IF;

    IF clean_new_role IS NOT NULL OR clean_subsidiary IS NOT NULL THEN
        UPDATE auth.users
        SET raw_app_meta_data = COALESCE(raw_app_meta_data, '{}'::jsonb)
              || CASE WHEN clean_new_role IS NOT NULL THEN jsonb_build_object('role', clean_new_role) ELSE '{}'::jsonb END
              || CASE WHEN clean_subsidiary IS NOT NULL THEN jsonb_build_object('subsidiary', clean_subsidiary) ELSE '{}'::jsonb END,
            raw_user_meta_data = COALESCE(raw_user_meta_data, '{}'::jsonb)
              || CASE WHEN clean_new_role IS NOT NULL THEN jsonb_build_object('role', clean_new_role) ELSE '{}'::jsonb END
              || CASE WHEN clean_name IS NOT NULL THEN jsonb_build_object('full_name', clean_name, 'name', clean_name) ELSE '{}'::jsonb END,
            updated_at = now()
        WHERE id = target_user_id;
    ELSIF clean_name IS NOT NULL THEN
        UPDATE auth.users
        SET raw_user_meta_data = COALESCE(raw_user_meta_data, '{}'::jsonb)
              || jsonb_build_object('full_name', clean_name, 'name', clean_name),
            updated_at = now()
        WHERE id = target_user_id;
    END IF;

    UPDATE public.profiles
    SET email = COALESCE(clean_email, email),
        name = COALESCE(clean_name, name),
        role = COALESCE(clean_new_role, role),
        client_id = NULL,
        subsidiary = COALESCE(clean_subsidiary, subsidiary)
    WHERE id = target_user_id;

    IF resolved_personnel_id IS NOT NULL THEN
        UPDATE public.mx_personnel
        SET email = COALESCE(clean_email, email),
            name = COALESCE(clean_name, name),
            app_role = COALESCE(clean_new_role, app_role),
            client_id = NULL,
            subsidiary = COALESCE(clean_subsidiary, subsidiary)
        WHERE id = resolved_personnel_id;
    END IF;
END;
$$;

REVOKE ALL ON FUNCTION public.admin_create_user(text, text, text, text, uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_create_user(text, text, text, text, uuid, text) TO authenticated;

REVOKE ALL ON FUNCTION public.admin_update_user(uuid, text, text, text, uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.admin_update_user(uuid, text, text, text, uuid, text, text) TO authenticated;

-- ------------------------------------------------------------------------------
-- 5. Direct-Write Role Guards — Enforce 5-Role Allowlist on All New Writes
-- ------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.guard_profiles_sensitive_fields()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    caller_role text;
    is_privileged_backend boolean;
BEGIN
    is_privileged_backend :=
        current_setting('role', true) IN ('service_role', 'postgres', 'supabase_admin')
        OR (
            session_user IN ('postgres', 'supabase_admin')
            AND COALESCE(current_setting('role', true), 'none') IN ('', 'none')
            AND auth.uid() IS NULL
        );

    IF is_privileged_backend THEN
        RETURN NEW;
    END IF;

    -- Block conversion of retired historical Customer profiles via direct writes
    IF TG_OP = 'UPDATE' AND trim(COALESCE(OLD.role, '')) = 'Customer' THEN
        RAISE EXCEPTION 'Forbidden: historical Customer profile rows cannot be modified or converted into active internal staff';
    END IF;

    -- Canonical 5-role active internal allowlist enforced for all non-privileged writes
    IF NEW.role IS NULL OR NEW.role NOT IN ('Manager', 'HR', 'Supervisor', 'Office', 'Tech') THEN
        RAISE EXCEPTION 'Forbidden: role "%" is not an active internal role (Customer access is retired)', COALESCE(NEW.role, 'NULL');
    END IF;

    -- Internal staff cannot acquire customer tenant association
    IF NEW.client_id IS NOT NULL THEN
        RAISE EXCEPTION 'Forbidden: internal staff cannot have a non-null client_id';
    END IF;

    caller_role := public.get_caller_role();

    IF caller_role = 'Manager' THEN
        RETURN NEW;
    END IF;

    IF caller_role = 'HR' THEN
        IF NEW.role = 'Manager' OR (TG_OP = 'UPDATE' AND OLD.role = 'Manager') THEN
            RAISE EXCEPTION 'Forbidden: HR cannot modify Manager profiles or promote to Manager';
        END IF;
        IF TG_OP = 'UPDATE' AND OLD.id = auth.uid() AND NEW.role IS DISTINCT FROM OLD.role THEN
            RAISE EXCEPTION 'Forbidden: HR cannot modify own role directly';
        END IF;
        IF TG_OP = 'UPDATE' AND (
            NEW.id IS DISTINCT FROM OLD.id
            OR NEW.email IS DISTINCT FROM OLD.email
            OR NEW.password_policy_version IS DISTINCT FROM OLD.password_policy_version
            OR NEW.is_service_account IS DISTINCT FROM OLD.is_service_account
        ) THEN
            RAISE EXCEPTION 'Forbidden: identity-bearing profile fields must be updated via admin_update_user or Manager';
        END IF;
        RETURN NEW;
    END IF;

    -- Ordinary self-update (non-Manager, non-HR active internal staff only)
    IF NOT public.is_internal_staff() THEN
        RAISE EXCEPTION 'Forbidden: active internal staff role required';
    END IF;

    IF TG_OP = 'INSERT' THEN
        RAISE EXCEPTION 'Forbidden: direct profile creation requires Manager role';
    END IF;

    IF NEW.id IS DISTINCT FROM OLD.id
       OR NEW.email IS DISTINCT FROM OLD.email
       OR NEW.role IS DISTINCT FROM OLD.role
       OR NEW.client_id IS DISTINCT FROM OLD.client_id
       OR NEW.subsidiary IS DISTINCT FROM OLD.subsidiary
       OR NEW.password_policy_version IS DISTINCT FROM OLD.password_policy_version
       OR NEW.is_service_account IS DISTINCT FROM OLD.is_service_account THEN
        RAISE EXCEPTION 'Forbidden: restricted profile fields cannot be modified directly';
    END IF;

    RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.guard_mx_personnel_self_update()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    caller_role text;
    is_privileged_backend boolean;
    v_manager_collision boolean;
BEGIN
    is_privileged_backend :=
        current_setting('role', true) IN ('service_role', 'postgres', 'supabase_admin')
        OR (
            session_user IN ('postgres', 'supabase_admin')
            AND COALESCE(current_setting('role', true), 'none') IN ('', 'none')
            AND auth.uid() IS NULL
        );

    IF is_privileged_backend THEN
        RETURN NEW;
    END IF;

    -- Block unrestricted conversion of any historical Customer personnel row
    IF TG_OP = 'UPDATE' AND trim(COALESCE(OLD.app_role, '')) = 'Customer' THEN
        RAISE EXCEPTION 'Forbidden: historical Customer personnel rows cannot be converted into active internal staff';
    END IF;

    -- Canonical 5-role active internal allowlist
    IF NEW.app_role IS NOT NULL AND NEW.app_role NOT IN ('Manager', 'HR', 'Supervisor', 'Office', 'Tech') THEN
        RAISE EXCEPTION 'Forbidden: app_role "%" is not an active internal role (Customer access is retired)', NEW.app_role;
    END IF;

    -- Internal staff cannot acquire customer tenant association
    IF NEW.client_id IS NOT NULL AND trim(NEW.client_id) <> '' THEN
        RAISE EXCEPTION 'Forbidden: internal staff cannot have a non-null client_id';
    END IF;

    caller_role := public.get_caller_role();

    IF caller_role = 'Manager' THEN
        RETURN NEW;
    END IF;

    IF caller_role = 'HR' THEN
        IF NEW.app_role = 'Manager' THEN
            RAISE EXCEPTION 'Forbidden: HR cannot create or promote Manager personnel records';
        END IF;
        IF TG_OP = 'UPDATE' THEN
            IF OLD.app_role = 'Manager' THEN
                RAISE EXCEPTION 'Forbidden: HR cannot modify Manager personnel records';
            END IF;
            IF NEW.id IS DISTINCT FROM OLD.id THEN
                RAISE EXCEPTION 'Forbidden: HR cannot reassign personnel id directly';
            END IF;
            IF NEW.email IS DISTINCT FROM OLD.email THEN
                RAISE EXCEPTION 'Forbidden: HR must update personnel email via admin_update_user';
            END IF;
        END IF;
        IF TG_OP = 'INSERT' THEN
            SELECT EXISTS (
                SELECT 1 FROM public.profiles p
                WHERE p.role = 'Manager'
                  AND (p.id::text = NEW.id OR (NEW.email IS NOT NULL AND lower(trim(p.email)) = lower(trim(NEW.email))))
            ) INTO v_manager_collision;
            IF v_manager_collision THEN
                RAISE EXCEPTION 'Forbidden: HR cannot insert personnel colliding with a Manager identity';
            END IF;
        END IF;
        RETURN NEW;
    END IF;

    IF NOT public.is_internal_staff() THEN
        RAISE EXCEPTION 'Forbidden: active internal staff role required';
    END IF;

    IF TG_OP = 'INSERT' THEN
        RAISE EXCEPTION 'Forbidden: direct personnel creation requires Manager or HR role';
    END IF;

    IF NEW.id IS DISTINCT FROM OLD.id
       OR NEW.email IS DISTINCT FROM OLD.email
       OR NEW.app_role IS DISTINCT FROM OLD.app_role
       OR NEW.client_id IS DISTINCT FROM OLD.client_id
       OR NEW.status IS DISTINCT FROM OLD.status
       OR NEW.subsidiary IS DISTINCT FROM OLD.subsidiary
       OR NEW.regular_rate IS DISTINCT FROM OLD.regular_rate
       OR NEW.overtime_rate IS DISTINCT FROM OLD.overtime_rate
       OR NEW.rainy_day_rate IS DISTINCT FROM OLD.rainy_day_rate
       OR NEW.per_diem IS DISTINCT FROM OLD.per_diem THEN
        RAISE EXCEPTION 'Forbidden: restricted personnel fields require Manager or HR role';
    END IF;

    RETURN NEW;
END;
$$;

COMMIT;

-- ==============================================================================
-- SECURE RECOVERY STRATEGY (FAIL-CLOSED — NEVER REOPENS CUSTOMER ACCESS):
-- Normal recovery MUST preserve retired Customer denial and MUST NOT unban
-- retired Customer accounts or restore 6-role external Customer policies.
-- If an administrative RPC regression occurs, fail closed while keeping all
-- 5-role RLS policies intact:
--   REVOKE EXECUTE ON FUNCTION public.admin_create_user(text, text, text, text, uuid, text) FROM authenticated;
--   REVOKE EXECUTE ON FUNCTION public.admin_update_user(uuid, text, text, text, uuid, text, text) FROM authenticated;
-- Any deliberate reactivation of external Customer access requires separate
-- explicit owner authorization and is prohibited by default recovery.
-- ==============================================================================
