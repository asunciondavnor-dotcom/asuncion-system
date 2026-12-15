BEGIN;

CREATE SCHEMA IF NOT EXISTS psms_catalog;
REVOKE ALL ON SCHEMA psms_catalog FROM PUBLIC, anon, authenticated, service_role;
GRANT USAGE ON SCHEMA psms_catalog TO psms_vercel_backend;

CREATE TABLE IF NOT EXISTS psms_catalog.items (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    identity_key text NOT NULL UNIQUE,
    item_name text NOT NULL CHECK (char_length(item_name) BETWEEN 1 AND 500),
    description text NOT NULL CHECK (char_length(description) <= 5000),
    unit text NOT NULL CHECK (char_length(unit) BETWEEN 1 AND 80),
    reference_unit_cost numeric(20,2) CHECK (reference_unit_cost >= 0)
);

CREATE TABLE IF NOT EXISTS psms_catalog.suppliers (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    name_key text NOT NULL UNIQUE,
    name text NOT NULL CHECK (char_length(name) BETWEEN 1 AND 200),
    contact text NOT NULL CHECK (char_length(contact) BETWEEN 1 AND 500),
    accredited_since date NOT NULL
);

-- Independent quotations keep their original winning offer. Record a
-- separately confirmed, immutable reference to the approved request.
CREATE TABLE IF NOT EXISTS psms_catalog.aoq_references (
    aoq_id bigint PRIMARY KEY REFERENCES public.aoq(id),
    pr_id bigint REFERENCES public.pr(id),
    supplier_id bigint REFERENCES psms_catalog.suppliers(id),
    allocations jsonb NOT NULL CHECK (jsonb_typeof(allocations) = 'array'),
    recorded_by bigint NOT NULL REFERENCES public.users(id),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    CHECK (pr_id IS NOT NULL OR supplier_id IS NOT NULL)
);

CREATE OR REPLACE FUNCTION psms_catalog.lock_aoq_reference()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
    current_status text;
BEGIN
    SELECT status INTO current_status FROM public.aoq WHERE id = NEW.aoq_id FOR SHARE;
    IF current_status IS DISTINCT FROM 'For Review' THEN
        RAISE EXCEPTION USING ERRCODE = '23514', MESSAGE = 'Quotation references must be saved before approval';
    END IF;
    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION psms_catalog.lock_aoq_reference() FROM PUBLIC, anon, authenticated, service_role;
DROP TRIGGER IF EXISTS lock_aoq_reference ON psms_catalog.aoq_references;
CREATE TRIGGER lock_aoq_reference BEFORE INSERT ON psms_catalog.aoq_references
FOR EACH ROW EXECUTE FUNCTION psms_catalog.lock_aoq_reference();

REVOKE ALL ON ALL TABLES IN SCHEMA psms_catalog FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA psms_catalog FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT, INSERT ON psms_catalog.items, psms_catalog.suppliers, psms_catalog.aoq_references TO psms_vercel_backend;
GRANT UPDATE (contact, accredited_since) ON psms_catalog.suppliers TO psms_vercel_backend;
GRANT USAGE ON ALL SEQUENCES IN SCHEMA psms_catalog TO psms_vercel_backend;

COMMIT;
