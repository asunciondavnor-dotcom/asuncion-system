BEGIN;

ALTER TABLE psms_accounts.temporary_passwords
    ADD COLUMN setup_code_digest text,
    ADD COLUMN setup_email text,
    ADD COLUMN setup_issued_at timestamptz;

GRANT CREATE ON SCHEMA psms_accounts TO psms_recovery_owner;

CREATE FUNCTION psms_accounts.prepare_employee_setup_v1(
    target bigint, temporary_hash text, code_digest text, resend boolean
)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO pg_catalog, pg_temp SET row_security TO on
AS $function$
DECLARE
    actor_id bigint := psms_accounts.recovery_actor_v1();
    employee record;
    address text;
    previous record;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM public.users WHERE id=actor_id AND role='Admin' AND status='Active')
       OR code_digest IS NULL OR code_digest !~ '^[0-9a-f]{64}$' OR resend IS NULL THEN
        RAISE EXCEPTION 'Administrator and valid setup required' USING ERRCODE='42501';
    END IF;

    PERFORM set_config('psms.temporary_password_target', target::text, true);
    SELECT username, role, status INTO employee FROM public.users WHERE id=target FOR UPDATE;
    PERFORM set_config('psms.temporary_password_target', '', true);
    IF employee.status IS DISTINCT FROM 'Inactive' OR employee.role NOT IN ('Staff', 'Inspector')
       OR NOT EXISTS (SELECT 1 FROM psms_accounts.otp_enrollments WHERE user_id=target AND pending) THEN
        RETURN NULL;
    END IF;
    SELECT email INTO address FROM psms_accounts.recovery_emails WHERE user_id=target FOR SHARE;
    SELECT setup_code_digest, setup_issued_at INTO previous
    FROM psms_accounts.temporary_passwords WHERE user_id=target FOR UPDATE;
    IF address IS NULL OR (NOT resend AND previous.setup_code_digest IS NOT NULL) THEN RETURN NULL; END IF;
    IF previous.setup_issued_at > clock_timestamp() - interval '60 seconds' THEN
        RETURN jsonb_build_object('outcome', 'recent');
    END IF;
    IF NOT psms_accounts.temporary_password_set_v1(target, temporary_hash) THEN RETURN NULL; END IF;
    UPDATE psms_accounts.temporary_passwords
    SET setup_code_digest=code_digest, setup_email=address, setup_issued_at=clock_timestamp()
    WHERE user_id=target;
    RETURN jsonb_build_object('outcome', 'ready', 'email', address, 'username', employee.username);
END;
$function$;

CREATE OR REPLACE FUNCTION psms_accounts.temporary_password_probe_v1(account_name text)
RETURNS jsonb LANGUAGE sql SECURITY DEFINER
SET search_path TO pg_catalog, pg_temp SET row_security TO on
AS $function$
    SELECT jsonb_build_object('user_id',u.id,'revision',t.revision,'password_hash',t.password_hash,
                              'requires_email_proof',t.setup_code_digest IS NOT NULL)
    FROM public.users u JOIN psms_accounts.temporary_passwords t ON t.user_id=u.id
    WHERE u.username=account_name AND u.role IN ('Staff','Inspector')
      AND (u.status='Active' OR (u.status='Inactive' AND EXISTS (
          SELECT 1 FROM psms_accounts.otp_enrollments p WHERE p.user_id=u.id AND p.pending)))
      AND t.expires_at>statement_timestamp()
      AND t.credential_tag=encode(sha256(convert_to(u.password,'UTF8')),'hex');
$function$;

CREATE FUNCTION psms_accounts.temporary_password_finish_v3(
    target bigint, expected_revision uuid, new_hash text, registered_gmail text, code_digest text
)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO pg_catalog, pg_temp SET row_security TO on
AS $function$
DECLARE
    address text;
    ticket record;
BEGIN
    PERFORM set_config('psms.temporary_password_target',target::text,true);
    PERFORM 1 FROM public.users WHERE id=target AND role IN ('Staff','Inspector') FOR UPDATE;
    IF NOT FOUND THEN
        PERFORM set_config('psms.temporary_password_target','',true);
        RETURN 'expired';
    END IF;
    PERFORM set_config('psms.temporary_password_target','',true);
    SELECT email INTO address FROM psms_accounts.recovery_emails WHERE user_id=target FOR UPDATE;
    IF address IS NULL OR address IS DISTINCT FROM registered_gmail THEN RETURN 'gmail_mismatch'; END IF;
    SELECT setup_code_digest, setup_email INTO ticket
    FROM psms_accounts.temporary_passwords
    WHERE user_id=target AND revision=expected_revision AND expires_at>clock_timestamp() FOR UPDATE;
    IF NOT FOUND THEN RETURN 'expired'; END IF;
    IF ticket.setup_code_digest IS NOT NULL AND
       (ticket.setup_email IS DISTINCT FROM address OR ticket.setup_code_digest IS DISTINCT FROM code_digest) THEN
        RETURN 'invalid_code';
    END IF;
    IF NOT psms_accounts.temporary_password_finish_v1(target,expected_revision,new_hash) THEN RETURN 'expired'; END IF;
    IF ticket.setup_code_digest IS NOT NULL THEN
        UPDATE psms_accounts.recovery_emails SET verified_at=clock_timestamp() WHERE user_id=target;
        INSERT INTO public.audit_trail (dt,"user",action,module,ref,details)
        SELECT clock_timestamp()::text, username, 'Verified Gmail at First Sign-in', 'Account', target::text,
               'Mailbox proof accepted during temporary password replacement'
        FROM public.users WHERE id=target;
    END IF;
    RETURN 'saved';
END;
$function$;

-- Keep old app instances and outstanding legacy temporary passwords compatible.
CREATE OR REPLACE FUNCTION psms_accounts.temporary_password_finish_v2(
    target bigint, expected_revision uuid, new_hash text, registered_gmail text
)
RETURNS text LANGUAGE sql SECURITY DEFINER
SET search_path TO pg_catalog, pg_temp SET row_security TO on
AS $function$
    SELECT psms_accounts.temporary_password_finish_v3(target,expected_revision,new_hash,registered_gmail,NULL);
$function$;
REVOKE EXECUTE ON FUNCTION psms_accounts.temporary_password_finish_v1(bigint,uuid,text)
FROM PUBLIC, anon, authenticated, service_role, psms_vercel_backend;

-- Existing recovery and account-change OTP behavior delegates unchanged. Only
-- the separate legacy activation path is closed for accounts with a setup code.
ALTER FUNCTION psms_accounts.otp_issue_v1(text,text,text,text,text,text,text,text)
    RENAME TO otp_issue_before_employee_setup;
ALTER FUNCTION psms_accounts.otp_consume_v1(text,text,text,text,text)
    RENAME TO otp_consume_before_employee_setup;
REVOKE EXECUTE ON FUNCTION psms_accounts.otp_issue_before_employee_setup(text,text,text,text,text,text,text,text),
    psms_accounts.otp_consume_before_employee_setup(text,text,text,text,text)
FROM PUBLIC, anon, authenticated, service_role, psms_vercel_backend;

CREATE FUNCTION psms_accounts.otp_issue_v1(
    username_input text, email_input text, purpose text, challenge text,
    proof text, peer text, identity_key text, expected_hash text
)
RETURNS jsonb LANGUAGE sql SECURITY DEFINER SET search_path TO pg_catalog, pg_temp
AS $function$
    SELECT CASE WHEN purpose='activate' AND EXISTS (
        SELECT 1 FROM public.users u JOIN psms_accounts.temporary_passwords t ON t.user_id=u.id
        JOIN psms_accounts.recovery_emails e ON e.user_id=u.id
        WHERE u.username=username_input AND e.email=email_input AND t.setup_code_digest IS NOT NULL
    ) THEN NULL ELSE psms_accounts.otp_issue_before_employee_setup(
        username_input,email_input,purpose,challenge,proof,peer,identity_key,expected_hash
    ) END;
$function$;

CREATE FUNCTION psms_accounts.otp_consume_v1(challenge text, purpose text, proof text, new_hash text, peer text)
RETURNS jsonb LANGUAGE sql SECURITY DEFINER SET search_path TO pg_catalog, pg_temp
AS $function$
    SELECT CASE WHEN purpose='activate' AND EXISTS (
        SELECT 1 FROM psms_accounts.otp_challenges c
        JOIN psms_accounts.temporary_passwords t ON t.user_id=c.user_id
        WHERE c.challenge_id=challenge AND t.setup_code_digest IS NOT NULL
    ) THEN NULL ELSE psms_accounts.otp_consume_before_employee_setup(challenge,purpose,proof,new_hash,peer) END;
$function$;

ALTER FUNCTION psms_accounts.prepare_employee_setup_v1(bigint,text,text,boolean) OWNER TO psms_recovery_owner;
ALTER FUNCTION psms_accounts.temporary_password_finish_v3(bigint,uuid,text,text,text) OWNER TO psms_recovery_owner;
ALTER FUNCTION psms_accounts.otp_issue_v1(text,text,text,text,text,text,text,text) OWNER TO psms_recovery_owner;
ALTER FUNCTION psms_accounts.otp_consume_v1(text,text,text,text,text) OWNER TO psms_recovery_owner;
REVOKE CREATE ON SCHEMA psms_accounts FROM psms_recovery_owner;
REVOKE ALL ON FUNCTION psms_accounts.prepare_employee_setup_v1(bigint,text,text,boolean),
    psms_accounts.temporary_password_finish_v3(bigint,uuid,text,text,text),
    psms_accounts.otp_issue_v1(text,text,text,text,text,text,text,text),
    psms_accounts.otp_consume_v1(text,text,text,text,text) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION psms_accounts.prepare_employee_setup_v1(bigint,text,text,boolean),
    psms_accounts.temporary_password_finish_v3(bigint,uuid,text,text,text),
    psms_accounts.otp_issue_v1(text,text,text,text,text,text,text,text),
    psms_accounts.otp_consume_v1(text,text,text,text,text) TO psms_vercel_backend;

COMMIT;
