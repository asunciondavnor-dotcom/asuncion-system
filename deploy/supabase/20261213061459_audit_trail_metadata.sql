BEGIN;

-- Existing events have no recorded actor role or status. Keep them intact.
ALTER TABLE public.audit_trail
    ADD COLUMN user_role text,
    ADD COLUMN status text;

-- Snapshot the actor's role when either Flask or a database workflow records
-- an event. Use existing caller privileges and leave service events unattributed.
CREATE FUNCTION psms_accounts.capture_audit_metadata()
RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER
SET search_path TO pg_catalog, pg_temp
AS $function$
DECLARE
    actor_claim jsonb;
BEGIN
    IF (NEW.module, NEW.action) NOT IN (('Account', 'OTP Issued'), ('PPMP', 'Repaired OCR PPMP from Reviewed Draft'))
       AND has_column_privilege('public.users', 'username', 'SELECT')
       AND has_column_privilege('public.users', 'role', 'SELECT') THEN
        SELECT actor.role INTO NEW.user_role
        FROM public.users actor
        WHERE actor.username = NEW."user" AND actor.role IN ('Admin', 'Staff', 'Inspector');
    ELSIF current_user = 'psms_workflow_owner' THEN
        -- Receiving and workflow routines already bind a validated session.
        -- This owner cannot read the username column directly.
        actor_claim := nullif(current_setting('psms.workbook_actor', true), '')::jsonb;
        IF actor_claim IS NOT NULL THEN
            SELECT actor.role INTO NEW.user_role
            FROM psms_session_gate.actor((actor_claim->>'uid')::bigint, actor_claim->>'sid') actor
            WHERE actor.username = NEW."user" AND actor.role IN ('Admin', 'Staff', 'Inspector');
        END IF;
    END IF;

    -- Only actions with a known resulting status supply that status. Routine
    -- account and maintenance events may legitimately have no workflow status.
    NEW.status := CASE
        WHEN (NEW.module, NEW.action) IN (('PPMP', 'Approved PPMP'), ('APP', 'Approved APP'),
                                         ('PR', 'Approved PR'), ('AOQ', 'Approved AOQ'), ('PO', 'Approved PO'),
                                         ('NLP', 'Authorized PR-PO Relationship'),
                                         ('IAR', 'Confirmed IAR acceptance')) THEN 'Approved'
        WHEN (NEW.module, NEW.action) IN (('APP', 'Generated APP'), ('PR', 'Created PR'), ('PO', 'Generated PO')) THEN 'For Review'
        WHEN (NEW.module, NEW.action) IN (('PPMP', 'Reviewed PPMP'), ('NLP', 'Reviewed PR-PO Verification')) THEN 'Reviewed'
        WHEN (NEW.module, NEW.action) = ('IAR', 'Confirmed IAR inspection') THEN 'Inspected'
        WHEN (NEW.module, NEW.action) = ('User Management', 'Deactivated User') THEN 'Inactive'
    END;
    RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION psms_accounts.capture_audit_metadata() FROM PUBLIC, anon, authenticated, service_role;

CREATE TRIGGER audit_event_metadata
    BEFORE INSERT ON public.audit_trail
    FOR EACH ROW EXECUTE FUNCTION psms_accounts.capture_audit_metadata();

COMMIT;
