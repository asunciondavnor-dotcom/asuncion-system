BEGIN;

CREATE TABLE IF NOT EXISTS psms_documents.signed_ppmp_scans (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    owner_id bigint NOT NULL REFERENCES public.users(id),
    ppmp_id bigint REFERENCES public.ppmp(id),
    filename text NOT NULL CHECK (char_length(filename) BETWEEN 1 AND 120),
    extension text NOT NULL CHECK (extension IN ('.pdf', '.png', '.jpg', '.jpeg')),
    sha256 text NOT NULL CHECK (sha256 ~ '^[0-9a-f]{64}$'),
    content bytea NOT NULL CHECK (octet_length(content) BETWEEN 1 AND 8388608),
    extraction jsonb NOT NULL CHECK (jsonb_typeof(extraction) = 'object'),
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    UNIQUE (owner_id, sha256)
);

CREATE UNIQUE INDEX IF NOT EXISTS signed_ppmp_scans_attached_file
    ON psms_documents.signed_ppmp_scans (ppmp_id, sha256) WHERE ppmp_id IS NOT NULL;

REVOKE ALL ON psms_documents.signed_ppmp_scans FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON SEQUENCE psms_documents.signed_ppmp_scans_id_seq FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT, INSERT ON psms_documents.signed_ppmp_scans TO psms_vercel_backend;
GRANT UPDATE (ppmp_id) ON psms_documents.signed_ppmp_scans TO psms_vercel_backend;
GRANT USAGE ON SEQUENCE psms_documents.signed_ppmp_scans_id_seq TO psms_vercel_backend;

COMMIT;
