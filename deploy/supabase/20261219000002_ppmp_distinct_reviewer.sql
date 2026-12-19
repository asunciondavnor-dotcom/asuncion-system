-- Change: Record the PPMP reviewer account ID and require a distinct approval actor.
-- Before applying: Verify psms_session_gate.actor is provisioned for the backend.
-- Check Reviewed rows for missing or unmatched reviewed_by values. Those rows
-- require a fresh review after editing. Existing approvals remain unchanged.
-- Rollback: Drop ppmp_distinct_reviewer on public.ppmp, drop
-- psms_documents.enforce_ppmp_distinct_reviewer(), then drop reviewed_by_user_id.
-- Deploy the corresponding application rollback together with the database rollback.

BEGIN;

ALTER TABLE public.ppmp ADD COLUMN reviewed_by_user_id bigint;

UPDATE public.ppmp AS p
SET reviewed_by_user_id = u.id
FROM public.users AS u
WHERE p.status = 'Reviewed' AND p.reviewed_by = u.username;

CREATE FUNCTION psms_documents.enforce_ppmp_distinct_reviewer()
RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER
SET search_path TO pg_catalog, pg_temp
AS $function$
DECLARE
    claim jsonb;
    actor record;
BEGIN
    IF TG_OP = 'INSERT' THEN
        IF NEW.status IN ('Reviewed', 'Approved') OR NEW.reviewed_by_user_id IS NOT NULL
            OR NEW.reviewed_by IS NOT NULL OR NEW.reviewed_at IS NOT NULL THEN
            RAISE EXCEPTION 'New PPMPs must complete the review workflow' USING ERRCODE='23514';
        END IF;
        RETURN NEW;
    END IF;

    IF NEW.status = 'Draft' AND OLD.status IS DISTINCT FROM 'Approved' THEN
        NEW.reviewed_by_user_id := NULL;
        NEW.reviewed_by := NULL;
        NEW.reviewed_at := NULL;
        RETURN NEW;
    END IF;

    IF NEW.status IN ('Reviewed', 'Approved') AND NEW.status IS DISTINCT FROM OLD.status THEN
        claim := nullif(current_setting('psms.workbook_actor', true), '')::jsonb;
        SELECT a.id, a.username INTO actor
        FROM psms_session_gate.actor((claim->>'uid')::bigint, claim->>'sid') AS a
        WHERE a.role IN ('Admin', 'Staff');
        IF NOT FOUND THEN
            RAISE EXCEPTION 'Active PPMP workflow actor required' USING ERRCODE='42501';
        END IF;
        IF NEW.status = 'Reviewed' THEN
            IF coalesce(nullif(OLD.status, ''), 'Draft') <> 'Draft' THEN
                RAISE EXCEPTION 'Only a draft PPMP can be reviewed' USING ERRCODE='23514';
            END IF;
            NEW.reviewed_by_user_id := actor.id;
            NEW.reviewed_by := actor.username;
            RETURN NEW;
        END IF;
        IF OLD.status IS DISTINCT FROM 'Reviewed' OR OLD.reviewed_by_user_id IS NULL
            OR OLD.reviewed_by_user_id = actor.id OR NEW.items IS DISTINCT FROM OLD.items THEN
            RAISE EXCEPTION 'A different account must approve the reviewed PPMP' USING ERRCODE='23514';
        END IF;
        NEW.approved_by := actor.username;
    END IF;

    IF (NEW.reviewed_by_user_id, NEW.reviewed_by, NEW.reviewed_at)
        IS DISTINCT FROM (OLD.reviewed_by_user_id, OLD.reviewed_by, OLD.reviewed_at) THEN
        RAISE EXCEPTION 'PPMP reviewer can change only through the review workflow' USING ERRCODE='23514';
    END IF;
    RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION psms_documents.enforce_ppmp_distinct_reviewer()
    FROM PUBLIC, anon, authenticated, service_role;
CREATE TRIGGER ppmp_distinct_reviewer
    BEFORE INSERT OR UPDATE OF status, reviewed_by_user_id, reviewed_by, reviewed_at
    ON public.ppmp FOR EACH ROW
    EXECUTE FUNCTION psms_documents.enforce_ppmp_distinct_reviewer();

COMMIT;
