-- Change: Require an exact For Review predecessor for APP and PR approval.
-- Before applying: Verify current APP/PR creation stores For Review and that
-- any intended legacy import bypass is handled separately by an operator.
-- Rollback: Drop approval_predecessor on public.app_plan and public.pr,
-- then drop psms_documents.enforce_approval_predecessor(). No rows are changed.

BEGIN;

CREATE FUNCTION psms_documents.enforce_approval_predecessor()
RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER
SET search_path TO pg_catalog, pg_temp
AS $function$
BEGIN
    IF NEW.status = 'Approved' AND OLD.status IS DISTINCT FROM 'Approved'
        AND OLD.status IS DISTINCT FROM 'For Review' THEN
        RAISE EXCEPTION 'Approval requires the For Review state' USING ERRCODE='23514';
    END IF;
    RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION psms_documents.enforce_approval_predecessor()
    FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER approval_predecessor BEFORE UPDATE OF status ON public.app_plan
    FOR EACH ROW EXECUTE FUNCTION psms_documents.enforce_approval_predecessor();
CREATE TRIGGER approval_predecessor BEFORE UPDATE OF status ON public.pr
    FOR EACH ROW EXECUTE FUNCTION psms_documents.enforce_approval_predecessor();

COMMIT;
