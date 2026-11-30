-- Apply after the application routes IAR requests through process_iar_roles_v1.
REVOKE EXECUTE ON FUNCTION psms_workflow.approve_iar(bigint,text,text,jsonb) FROM psms_vercel_backend;
