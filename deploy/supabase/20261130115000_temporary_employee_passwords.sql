-- Temporary passwords are separate from sign-in credentials and expire after 24 hours.
GRANT CREATE ON SCHEMA psms_accounts TO psms_recovery_owner;
CREATE TABLE psms_accounts.temporary_passwords (
    user_id bigint PRIMARY KEY REFERENCES public.users(id),
    revision uuid NOT NULL DEFAULT gen_random_uuid(),
    password_hash text NOT NULL,
    credential_tag text NOT NULL,
    expires_at timestamptz NOT NULL
);
ALTER TABLE psms_accounts.temporary_passwords OWNER TO psms_recovery_owner;
ALTER TABLE psms_accounts.temporary_passwords ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON psms_accounts.temporary_passwords FROM PUBLIC,anon,authenticated,service_role,psms_vercel_backend;

-- The only inactive employees eligible for activation are those still in initial enrollment.
CREATE POLICY temporary_pending_employee_activation ON public.users
    FOR UPDATE TO psms_recovery_owner USING (
        status='Inactive' AND role IN ('Staff','Inspector')
        AND id::text=current_setting('psms.temporary_password_target',true)
        AND EXISTS(SELECT 1 FROM psms_accounts.otp_enrollments p WHERE p.user_id=users.id AND p.pending))
    WITH CHECK (status='Active' AND role IN ('Staff','Inspector')
        AND id::text=current_setting('psms.temporary_password_target',true));

CREATE FUNCTION psms_accounts.temporary_password_set_v1(target bigint, temporary_hash text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path TO pg_catalog, pg_temp SET row_security TO on AS $function$
DECLARE actor bigint := psms_accounts.recovery_actor_v1(); employee record;
BEGIN
    IF NOT EXISTS(SELECT 1 FROM public.users WHERE id=actor AND role='Admin') THEN
        RAISE EXCEPTION 'Administrator required' USING ERRCODE='42501';
    END IF;
    IF temporary_hash IS NULL OR temporary_hash !~ '^scrypt:' OR length(temporary_hash)>512 THEN
        RAISE EXCEPTION 'Invalid temporary credential' USING ERRCODE='22023';
    END IF;
    PERFORM set_config('psms.temporary_password_target',target::text,true);
    SELECT id,username,password,role,status INTO employee FROM public.users WHERE id=target FOR UPDATE;
    PERFORM set_config('psms.temporary_password_target','',true);
    IF employee.id IS NULL OR employee.role NOT IN ('Staff','Inspector') OR NOT (
        employee.status='Active' OR (employee.status='Inactive' AND EXISTS(
        SELECT 1 FROM psms_accounts.otp_enrollments WHERE user_id=target AND pending))) THEN
        RETURN false;
    END IF;
    INSERT INTO psms_accounts.temporary_passwords(user_id,password_hash,credential_tag,expires_at)
    VALUES(target,temporary_hash,encode(sha256(convert_to(employee.password,'UTF8')),'hex'),clock_timestamp()+interval '24 hours')
    ON CONFLICT(user_id) DO UPDATE SET revision=gen_random_uuid(),password_hash=EXCLUDED.password_hash,
        credential_tag=EXCLUDED.credential_tag,expires_at=EXCLUDED.expires_at;
    INSERT INTO public.audit_trail(dt,"user",action,module,ref,details)
    SELECT clock_timestamp()::text,username,'Issued Temporary Password','Account',employee.username,
        'Expires after 24 hours or when used' FROM public.users WHERE id=actor;
    RETURN true;
END
$function$;

CREATE FUNCTION psms_accounts.temporary_password_probe_v1(account_name text)
RETURNS jsonb LANGUAGE sql SECURITY DEFINER SET search_path TO pg_catalog, pg_temp SET row_security TO on AS $function$
    SELECT jsonb_build_object('user_id',u.id,'revision',t.revision,'password_hash',t.password_hash)
    FROM public.users u JOIN psms_accounts.temporary_passwords t ON t.user_id=u.id
    WHERE u.username=account_name AND u.role IN ('Staff','Inspector')
      AND (u.status='Active' OR (u.status='Inactive' AND EXISTS(
          SELECT 1 FROM psms_accounts.otp_enrollments p WHERE p.user_id=u.id AND p.pending)))
      AND t.expires_at>statement_timestamp()
      AND t.credential_tag=encode(sha256(convert_to(u.password,'UTF8')),'hex')
$function$;

CREATE FUNCTION psms_accounts.temporary_password_finish_v1(target bigint, expected_revision uuid, new_hash text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path TO pg_catalog, pg_temp SET row_security TO on AS $function$
DECLARE employee record; ticket record; stamp timestamptz;
BEGIN
    IF new_hash IS NULL OR new_hash !~ '^scrypt:' OR length(new_hash)>512 THEN
        RAISE EXCEPTION 'Invalid replacement credential' USING ERRCODE='22023';
    END IF;
    PERFORM set_config('psms.temporary_password_target',target::text,true);
    SELECT id,username,password,role,status INTO employee FROM public.users WHERE id=target FOR UPDATE;
    IF NOT FOUND OR employee.role NOT IN ('Staff','Inspector') OR NOT (
        employee.status='Active' OR (employee.status='Inactive' AND EXISTS(
        SELECT 1 FROM psms_accounts.otp_enrollments WHERE user_id=target AND pending))) THEN
        PERFORM set_config('psms.temporary_password_target','',true);
        RETURN false;
    END IF;
    SELECT revision,credential_tag,expires_at INTO ticket FROM psms_accounts.temporary_passwords WHERE user_id=target FOR UPDATE;
    stamp:=clock_timestamp();
    IF NOT FOUND OR ticket.revision IS DISTINCT FROM expected_revision OR ticket.expires_at<=stamp
       OR ticket.credential_tag IS DISTINCT FROM encode(sha256(convert_to(employee.password,'UTF8')),'hex') THEN
        PERFORM set_config('psms.temporary_password_target','',true);
        RETURN false;
    END IF;
    UPDATE public.users SET password=new_hash,status='Active' WHERE id=target;
    IF NOT FOUND THEN RAISE EXCEPTION 'Password update unavailable' USING ERRCODE='42501'; END IF;
    PERFORM set_config('psms.temporary_password_target','',true);
    UPDATE psms_accounts.otp_enrollments SET pending=false WHERE user_id=target AND pending;
    UPDATE psms_accounts.otp_challenges SET consumed_at=stamp WHERE user_id=target AND consumed_at IS NULL;
    UPDATE psms_accounts.recovery_tokens SET consumed_at=stamp WHERE user_id=target AND consumed_at IS NULL;
    UPDATE public.auth_sessions SET revoked_at=stamp WHERE user_id=target AND revoked_at IS NULL;
    IF EXISTS(SELECT 1 FROM public.auth_sessions WHERE user_id=target AND revoked_at IS NULL) THEN
        RAISE EXCEPTION 'Session revocation could not be confirmed';
    END IF;
    DELETE FROM psms_accounts.temporary_passwords WHERE user_id=target;
    INSERT INTO public.audit_trail(dt,"user",action,module,ref,details)
    VALUES(stamp::text,employee.username,'Replaced Temporary Password','Account',employee.username,'Previous sessions revoked');
    RETURN true;
END
$function$;

ALTER FUNCTION psms_accounts.temporary_password_set_v1(bigint,text) OWNER TO psms_recovery_owner;
ALTER FUNCTION psms_accounts.temporary_password_probe_v1(text) OWNER TO psms_recovery_owner;
ALTER FUNCTION psms_accounts.temporary_password_finish_v1(bigint,uuid,text) OWNER TO psms_recovery_owner;
REVOKE CREATE ON SCHEMA psms_accounts FROM psms_recovery_owner;
REVOKE ALL ON FUNCTION psms_accounts.temporary_password_set_v1(bigint,text),
    psms_accounts.temporary_password_probe_v1(text),psms_accounts.temporary_password_finish_v1(bigint,uuid,text)
    FROM PUBLIC,anon,authenticated,service_role,psms_vercel_backend;
GRANT EXECUTE ON FUNCTION psms_accounts.temporary_password_set_v1(bigint,text),
    psms_accounts.temporary_password_probe_v1(text),psms_accounts.temporary_password_finish_v1(bigint,uuid,text)
    TO psms_vercel_backend;
