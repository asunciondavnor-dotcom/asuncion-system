-- Match the registered Gmail without requiring or recording mailbox verification.
GRANT CREATE ON SCHEMA psms_accounts TO psms_recovery_owner;

CREATE FUNCTION psms_accounts.temporary_password_finish_v2(
    target bigint, expected_revision uuid, new_hash text, registered_gmail text
)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO pg_catalog, pg_temp SET row_security TO on AS $function$
BEGIN
    -- Match the lock order used by Admin Gmail updates and password changes.
    PERFORM set_config('psms.temporary_password_target',target::text,true);
    PERFORM 1 FROM public.users
    WHERE id=target AND role IN ('Staff','Inspector') FOR UPDATE;
    IF NOT FOUND THEN
        PERFORM set_config('psms.temporary_password_target','',true);
        RETURN 'expired';
    END IF;
    PERFORM set_config('psms.temporary_password_target','',true);

    PERFORM 1 FROM psms_accounts.recovery_emails
    WHERE user_id=target AND email=registered_gmail FOR SHARE;
    IF NOT FOUND THEN RETURN 'gmail_mismatch'; END IF;

    IF psms_accounts.temporary_password_finish_v1(target,expected_revision,new_hash) THEN
        RETURN 'saved';
    END IF;
    RETURN 'expired';
END
$function$;

ALTER FUNCTION psms_accounts.temporary_password_finish_v2(bigint,uuid,text,text) OWNER TO psms_recovery_owner;
REVOKE CREATE ON SCHEMA psms_accounts FROM psms_recovery_owner;
REVOKE ALL ON FUNCTION psms_accounts.temporary_password_finish_v2(bigint,uuid,text,text)
    FROM PUBLIC,anon,authenticated,service_role,psms_vercel_backend;
GRANT EXECUTE ON FUNCTION psms_accounts.temporary_password_finish_v2(bigint,uuid,text,text) TO psms_vercel_backend;
