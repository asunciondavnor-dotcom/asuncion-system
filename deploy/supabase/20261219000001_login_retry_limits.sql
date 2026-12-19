-- Change: Add transaction-locked, backend-only password retry buckets.
-- Before applying: Verify psms_accounts exists, the runtime uses psms_vercel_backend,
-- and it can insert audit records and execute psms_session_gate.change_password.
-- Automatic password rehash uses that gate without a direct users.password grant.
-- Rollback: Revert the application first, then drop psms_accounts.login_limits.
-- Dropping the table discards only retry counters.

BEGIN;

CREATE TABLE psms_accounts.login_limits (
    bucket text PRIMARY KEY,
    failures integer NOT NULL DEFAULT 0 CHECK (failures BETWEEN 0 AND 50),
    expires_at timestamptz NOT NULL DEFAULT clock_timestamp()
);

ALTER TABLE psms_accounts.login_limits ENABLE ROW LEVEL SECURITY;
ALTER TABLE psms_accounts.login_limits FORCE ROW LEVEL SECURITY;
REVOKE ALL ON psms_accounts.login_limits FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT, INSERT, UPDATE ON psms_accounts.login_limits TO psms_vercel_backend;
CREATE POLICY backend_login_limits ON psms_accounts.login_limits
    FOR ALL TO psms_vercel_backend USING (true) WITH CHECK (true);

COMMIT;
