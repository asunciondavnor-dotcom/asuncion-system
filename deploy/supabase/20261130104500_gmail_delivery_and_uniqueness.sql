-- Claim each Gmail mailbox when it is first registered, before verification.
-- The existing generated key strips Gmail dots and plus aliases.
CREATE UNIQUE INDEX recovery_registered_mailbox ON psms_accounts.recovery_emails (mailbox_key);

CREATE TABLE psms_accounts.gmail_delivery_checks (
    user_id bigint PRIMARY KEY REFERENCES psms_accounts.recovery_emails(user_id),
    email_revision bigint NOT NULL,
    provider_id text NOT NULL,
    status text NOT NULL CHECK (status IN ('delivered','not_found','failed')),
    checked_at timestamptz NOT NULL DEFAULT clock_timestamp()
);
GRANT CREATE ON SCHEMA psms_accounts TO psms_recovery_owner;
ALTER TABLE psms_accounts.gmail_delivery_checks OWNER TO psms_recovery_owner;
ALTER TABLE psms_accounts.gmail_delivery_checks ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON psms_accounts.gmail_delivery_checks FROM PUBLIC, anon, authenticated, service_role, psms_vercel_backend;

CREATE FUNCTION psms_accounts.gmail_latest_attempt_v1(target bigint)
RETURNS TABLE(email text, revision bigint, provider_id text, delivery_status text)
LANGUAGE sql STABLE SET search_path TO pg_catalog, pg_temp AS $function$
    SELECT e.email, e.revision, a.provider_id, a.delivery_status
    FROM psms_accounts.recovery_emails e
    LEFT JOIN LATERAL (
        SELECT attempts.provider_id, attempts.delivery_status
        FROM (
            SELECT c.provider_id, c.delivery_status, c.issued_at
            FROM psms_accounts.otp_challenges c
            WHERE c.user_id=e.user_id AND c.email_revision=e.revision AND c.email=e.email
            UNION ALL
            SELECT t.provider_id, t.delivery_status, t.issued_at
            FROM psms_accounts.recovery_tokens t
            WHERE t.user_id=e.user_id AND t.email_revision=e.revision AND t.email=e.email
        ) attempts
        ORDER BY attempts.issued_at DESC, attempts.provider_id DESC NULLS LAST LIMIT 1
    ) a ON true
    WHERE e.user_id=target
$function$;
CREATE FUNCTION psms_accounts.gmail_delivery_probe_v1(target bigint)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO pg_catalog, pg_temp SET row_security TO on AS $function$
DECLARE actor bigint := psms_accounts.recovery_actor_v1(false);
BEGIN
    IF NOT EXISTS(SELECT 1 FROM public.users WHERE id=actor AND role='Admin') THEN
        RAISE EXCEPTION 'Administrator required' USING ERRCODE='42501';
    END IF;
    RETURN (SELECT to_jsonb(a) FROM psms_accounts.gmail_latest_attempt_v1(target) a);
END
$function$;
CREATE FUNCTION psms_accounts.gmail_delivery_save_v1(target bigint, revision bigint, message text, outcome text)
RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO pg_catalog, pg_temp SET row_security TO on AS $function$
DECLARE actor bigint := psms_accounts.recovery_actor_v1();
BEGIN
    IF NOT EXISTS(SELECT 1 FROM public.users WHERE id=actor AND role='Admin') THEN
        RAISE EXCEPTION 'Administrator required' USING ERRCODE='42501';
    END IF;
    IF outcome IS NULL OR outcome NOT IN ('delivered','not_found','failed') OR coalesce(length(message),0) NOT BETWEEN 1 AND 512 THEN
        RAISE EXCEPTION 'Invalid delivery result' USING ERRCODE='22023';
    END IF;
    PERFORM 1 FROM psms_accounts.recovery_emails e WHERE e.user_id=target FOR SHARE;
    IF NOT EXISTS(SELECT 1 FROM psms_accounts.gmail_latest_attempt_v1(target) a
                  WHERE a.revision=gmail_delivery_save_v1.revision AND a.provider_id=message AND a.delivery_status='accepted') THEN
        RETURN false;
    END IF;
    INSERT INTO psms_accounts.gmail_delivery_checks(user_id,email_revision,provider_id,status)
        VALUES(target,revision,message,outcome)
    ON CONFLICT(user_id) DO UPDATE SET email_revision=EXCLUDED.email_revision, provider_id=EXCLUDED.provider_id,
        status=EXCLUDED.status, checked_at=clock_timestamp();
    RETURN true;
END
$function$;
CREATE FUNCTION psms_accounts.gmail_delivery_state_v1(ids bigint[])
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO pg_catalog, pg_temp SET row_security TO on AS $function$
DECLARE actor bigint := psms_accounts.recovery_actor_v1(false);
BEGIN
    IF NOT EXISTS(SELECT 1 FROM public.users WHERE id=actor AND role='Admin') THEN
        RAISE EXCEPTION 'Administrator required' USING ERRCODE='42501';
    END IF;
    IF cardinality(ids)>50 THEN RAISE EXCEPTION 'Too many accounts' USING ERRCODE='22023'; END IF;
    RETURN (SELECT coalesce(jsonb_object_agg(u.id::text, jsonb_build_object(
        'checkable', a.provider_id IS NOT NULL AND a.delivery_status='accepted',
        'status', coalesce(d.status, CASE WHEN a.delivery_status='failed' THEN 'failed' END))),
        '{}'::jsonb)
        FROM (SELECT DISTINCT id FROM unnest(ids) id) u
        CROSS JOIN LATERAL psms_accounts.gmail_latest_attempt_v1(u.id) a
        LEFT JOIN psms_accounts.gmail_delivery_checks d ON d.user_id=u.id
            AND d.email_revision=a.revision AND d.provider_id=a.provider_id);
END
$function$;

ALTER FUNCTION psms_accounts.gmail_latest_attempt_v1(bigint) OWNER TO psms_recovery_owner;
ALTER FUNCTION psms_accounts.gmail_delivery_probe_v1(bigint) OWNER TO psms_recovery_owner;
ALTER FUNCTION psms_accounts.gmail_delivery_save_v1(bigint,bigint,text,text) OWNER TO psms_recovery_owner;
ALTER FUNCTION psms_accounts.gmail_delivery_state_v1(bigint[]) OWNER TO psms_recovery_owner;
REVOKE CREATE ON SCHEMA psms_accounts FROM psms_recovery_owner;
REVOKE ALL ON FUNCTION psms_accounts.gmail_latest_attempt_v1(bigint), psms_accounts.gmail_delivery_probe_v1(bigint),
    psms_accounts.gmail_delivery_save_v1(bigint,bigint,text,text), psms_accounts.gmail_delivery_state_v1(bigint[])
    FROM PUBLIC, anon, authenticated, service_role, psms_vercel_backend;
GRANT EXECUTE ON FUNCTION psms_accounts.gmail_delivery_probe_v1(bigint),
    psms_accounts.gmail_delivery_save_v1(bigint,bigint,text,text), psms_accounts.gmail_delivery_state_v1(bigint[]) TO psms_vercel_backend;
