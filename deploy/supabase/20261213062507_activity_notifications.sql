BEGIN;

CREATE SCHEMA psms_notifications;
CREATE ROLE psms_notification_writer NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOINHERIT NOBYPASSRLS;
GRANT psms_notification_writer TO CURRENT_USER WITH SET TRUE;
REVOKE ALL ON SCHEMA psms_notifications FROM PUBLIC, anon, authenticated, service_role;
GRANT USAGE ON SCHEMA psms_notifications TO psms_vercel_backend, psms_notification_writer;
GRANT CREATE ON SCHEMA psms_notifications TO psms_notification_writer;

CREATE TABLE psms_notifications.inbox (
    recipient_id bigint NOT NULL REFERENCES public.users(id),
    event_id bigint NOT NULL REFERENCES public.audit_trail(id),
    title text NOT NULL,
    module text NOT NULL,
    reference text NOT NULL,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    read_at timestamptz,
    PRIMARY KEY (recipient_id, event_id)
);
ALTER TABLE psms_notifications.inbox ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON psms_notifications.inbox FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT, UPDATE (read_at) ON psms_notifications.inbox TO psms_vercel_backend;
GRANT INSERT ON psms_notifications.inbox TO psms_notification_writer;
CREATE INDEX inbox_unread ON psms_notifications.inbox (recipient_id, event_id DESC) WHERE read_at IS NULL;

-- The notifier may read only the columns needed to route activity to employees.
GRANT SELECT (id, username, role, status) ON public.users TO psms_notification_writer;
GRANT USAGE ON SCHEMA public TO psms_notification_writer;
CREATE POLICY notification_recipients ON public.users FOR SELECT TO psms_notification_writer
USING (status = 'Active' AND role IN ('Admin', 'Staff', 'Inspector'));
CREATE POLICY notifications_write ON psms_notifications.inbox FOR INSERT TO psms_notification_writer
WITH CHECK (true);

CREATE FUNCTION psms_notifications.viewer_id()
RETURNS bigint LANGUAGE sql STABLE SECURITY INVOKER
SET search_path TO pg_catalog, pg_temp
AS $function$
    WITH claim AS (SELECT nullif(current_setting('psms.workbook_actor', true), '')::jsonb AS data)
    SELECT actor.id
    FROM claim, psms_session_gate.account((data->>'uid')::bigint, data->>'sid') actor;
$function$;
REVOKE ALL ON FUNCTION psms_notifications.viewer_id() FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION psms_notifications.viewer_id() TO psms_vercel_backend;
CREATE POLICY notifications_read ON psms_notifications.inbox FOR SELECT TO psms_vercel_backend
USING (recipient_id = (SELECT psms_notifications.viewer_id()));
CREATE POLICY notifications_update ON psms_notifications.inbox FOR UPDATE TO psms_vercel_backend
USING (recipient_id = (SELECT psms_notifications.viewer_id()))
WITH CHECK (recipient_id = (SELECT psms_notifications.viewer_id()));

-- The audit transaction and its notifications commit together. Only selected
-- procurement events are routed, and private audit descriptions stay in the log.
CREATE FUNCTION psms_notifications.route_activity()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path TO pg_catalog, pg_temp SET row_security TO on
AS $function$
DECLARE
    message text;
    recipients text[] := ARRAY['Admin', 'Staff'];
BEGIN
    message := CASE
        WHEN (NEW.module, NEW.action) = ('PPMP', 'Reviewed PPMP') THEN 'PPMP ready for approval'
        WHEN (NEW.module, NEW.action) = ('PPMP', 'Approved PPMP') THEN 'Approved PPMP available for APP preparation'
        WHEN (NEW.module, NEW.action) = ('APP', 'Generated APP') THEN 'APP ready for review'
        WHEN (NEW.module, NEW.action) = ('APP', 'Approved APP') THEN 'Approved APP available for purchase requests'
        WHEN (NEW.module, NEW.action) = ('PR', 'Created PR') THEN 'Purchase request ready for review'
        WHEN (NEW.module, NEW.action) = ('AOQ', 'Created AOQ from Confirmed OCR') THEN 'Quotation evaluation ready for review'
        WHEN (NEW.module, NEW.action) = ('AOQ', 'Approved AOQ') THEN 'Approved quotation evaluation available for purchase order creation'
        WHEN (NEW.module, NEW.action) = ('PO', 'Generated PO') THEN 'Purchase order ready for PR–PO verification'
        WHEN (NEW.module, NEW.action) = ('NLP', 'Recorded PR-PO Verification') THEN 'PR–PO verification ready for human review'
        WHEN (NEW.module, NEW.action) = ('NLP', 'Reviewed PR-PO Verification') THEN 'Reviewed PR–PO verification ready for authorization'
        WHEN (NEW.module, NEW.action) = ('NLP', 'Authorized PR-PO Relationship') THEN 'Authorized PR–PO relationship ready for final PO approval'
        WHEN (NEW.module, NEW.action) = ('PO', 'Approved PO') THEN 'Approved purchase order ready for inspection'
        WHEN (NEW.module, NEW.action) = ('IAR', 'Confirmed IAR inspection') THEN 'Inspected delivery ready for acceptance'
        WHEN (NEW.module, NEW.action) = ('IAR', 'Confirmed IAR acceptance') THEN 'Delivery acceptance recorded'
    END;
    IF message IS NULL OR nullif(btrim(NEW.ref), '') IS NULL THEN RETURN NULL; END IF;

    IF (NEW.module, NEW.action) IN (('PO', 'Approved PO'), ('IAR', 'Confirmed IAR acceptance')) THEN
        recipients := ARRAY['Admin', 'Inspector'];
    END IF;
    INSERT INTO psms_notifications.inbox (recipient_id, event_id, title, module, reference)
    SELECT id, NEW.id, message, NEW.module, left(NEW.ref, 240)
    FROM public.users
    WHERE status = 'Active' AND role = ANY(recipients) AND username IS DISTINCT FROM NEW."user"
    ON CONFLICT DO NOTHING;
    RETURN NULL;
END;
$function$;
ALTER FUNCTION psms_notifications.route_activity() OWNER TO psms_notification_writer;
REVOKE CREATE ON SCHEMA psms_notifications FROM psms_notification_writer;
CREATE TRIGGER audit_activity_notifications
    AFTER INSERT ON public.audit_trail
    FOR EACH ROW EXECUTE FUNCTION psms_notifications.route_activity();
REVOKE ALL ON FUNCTION psms_notifications.route_activity() FROM PUBLIC, anon, authenticated, service_role;

COMMIT;
