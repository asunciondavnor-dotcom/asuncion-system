-- Record Admin registration separately from proof of mailbox ownership.
ALTER TABLE psms_accounts.recovery_emails
    ADD COLUMN admin_registered boolean NOT NULL DEFAULT false;

-- Enrollment was Admin-only. Later address changes take precedence over enrollment.
UPDATE psms_accounts.recovery_emails AS email
SET admin_registered=coalesce(
    (SELECT a.action='Registered Gmail Replaced' OR EXISTS (
         SELECT 1 FROM public.users AS actor WHERE actor.username=a."user" AND actor.role='Admin')
     FROM public.audit_trail AS a
     WHERE a.module='Account' AND a.ref=email.user_id::text
       AND a.action IN ('Registered Gmail Replaced','Recovery Email Updated')
     ORDER BY a.id DESC LIMIT 1),
    EXISTS (SELECT 1 FROM psms_accounts.otp_enrollments AS enrollment WHERE enrollment.user_id=email.user_id));

CREATE OR REPLACE FUNCTION psms_accounts.otp_consume_v1(challenge text, purpose text, proof text, new_hash text, peer text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE target bigint; actor bigint; employee record; address record; ticket record; stamp timestamptz; key text;
BEGIN
 IF challenge IS NULL OR challenge !~ '^[0-9a-f]{64}$' OR peer IS NULL OR peer !~ '^[0-9a-f]{64}$'
  OR proof IS NULL OR proof !~ '^[0-9a-f]{64}$' OR purpose IS NULL OR purpose NOT IN ('activate','verify','forgot','change') THEN RETURN NULL; END IF;
 IF NOT psms_accounts.otp_budget_v1('consume-peer:'||peer,30,900) THEN RETURN NULL; END IF;
 SELECT user_id INTO target FROM psms_accounts.otp_challenges WHERE challenge_id=challenge;
 IF NOT FOUND THEN RETURN NULL; END IF;
 IF purpose='change' THEN actor:=psms_accounts.recovery_actor_v1();IF actor<>target THEN RAISE EXCEPTION 'Own account only' USING ERRCODE='42501';END IF;END IF;
 SELECT id,username,password,role,status INTO employee FROM public.users WHERE id=target FOR UPDATE;
 SELECT * INTO address FROM psms_accounts.recovery_emails WHERE user_id=target FOR UPDATE;
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO ticket FROM psms_accounts.otp_challenges WHERE challenge_id=challenge FOR UPDATE;
 IF NOT FOUND OR ticket.kind<>purpose OR ticket.consumed_at IS NOT NULL OR ticket.wrong_attempts>=2
  OR ticket.expires_at<=clock_timestamp() OR ticket.delivery_status<>'accepted'
  OR ticket.email IS DISTINCT FROM address.email OR ticket.email_revision IS DISTINCT FROM address.revision
  OR ticket.credential_tag IS DISTINCT FROM encode(sha256(convert_to(employee.password,'UTF8')),'hex') THEN RETURN NULL; END IF;
 IF purpose='activate' THEN
  IF employee.status<>'Inactive' OR NOT EXISTS(SELECT 1 FROM psms_accounts.otp_enrollments WHERE user_id=target AND pending) THEN RETURN NULL; END IF;
 ELSIF employee.status<>'Active' OR (purpose IN ('forgot','change') AND address.verified_at IS NULL AND NOT address.admin_registered) THEN RETURN NULL; END IF;
 IF purpose<>'verify' AND (new_hash IS NULL OR length(new_hash)>1024 OR new_hash !~ '^(scrypt:32768:8:1\$[A-Za-z0-9]{8,64}\$[0-9a-f]{128}|pbkdf2:sha256:(600000|1000000)\$[A-Za-z0-9]{8,64}\$[0-9a-f]{64})$') THEN RETURN NULL; END IF;
 stamp:=clock_timestamp();
 IF ticket.code_mac IS DISTINCT FROM proof THEN
  UPDATE psms_accounts.otp_challenges SET wrong_attempts=wrong_attempts+1,
   consumed_at=CASE WHEN wrong_attempts+1>=2 THEN stamp ELSE NULL END WHERE challenge_id=challenge;
  RETURN NULL; -- Persist this result: do NOT raise/roll back the attempt count.
 END IF;
 key:=address.mailbox_key;PERFORM pg_advisory_xact_lock(hashtextextended(key,0));
 IF EXISTS(SELECT 1 FROM psms_accounts.recovery_emails WHERE mailbox_key=key AND user_id<>target AND verified_at IS NOT NULL) THEN RETURN NULL; END IF;
 IF purpose IN ('activate','verify') THEN UPDATE psms_accounts.recovery_emails SET verified_at=stamp WHERE user_id=target;END IF;
 IF purpose<>'verify' THEN
  IF public.psms_auth_session_permissions_ready() IS DISTINCT FROM true THEN RAISE EXCEPTION 'Session readiness unavailable'; END IF;
  UPDATE public.users SET password=new_hash,status=CASE WHEN purpose='activate' THEN 'Active' ELSE status END WHERE id=target;
  IF EXISTS(SELECT 1 FROM public.auth_sessions WHERE user_id=target AND revoked_at IS NULL) THEN RAISE EXCEPTION 'Session revocation failed'; END IF;
  IF purpose='activate' THEN UPDATE psms_accounts.otp_enrollments SET pending=false WHERE user_id=target;END IF;
 END IF;
 UPDATE psms_accounts.otp_challenges SET consumed_at=stamp,success=(challenge_id=challenge) WHERE user_id=target AND consumed_at IS NULL;
 UPDATE psms_accounts.recovery_tokens SET consumed_at=stamp WHERE user_id=target AND consumed_at IS NULL;
 INSERT INTO public.audit_trail(dt,"user",action,module,ref,details)
 VALUES(stamp::text,employee.username,CASE WHEN purpose='verify' THEN 'Gmail OTP Verified' ELSE 'OTP Password Changed' END,'Account',target::text,purpose||'; single-use code; no automatic login');
 RETURN jsonb_build_object('success',true,'email',address.email);
END;$function$;

CREATE OR REPLACE FUNCTION psms_accounts.otp_email_replace_v1(target bigint, address text, reason text, expected_hash text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE actor bigint; key text;
BEGIN
 actor:=psms_accounts.recovery_actor_v1();
 IF NOT EXISTS(SELECT 1 FROM public.users WHERE id=actor AND role='Admin' AND password=expected_hash)
  OR reason IS NULL OR length(btrim(reason)) NOT BETWEEN 10 AND 500
  OR address IS NULL OR address !~ '^[a-z0-9][a-z0-9.+_-]{0,63}@gmail[.]com$' THEN
  RAISE EXCEPTION 'Admin credential and documented reason required' USING ERRCODE='42501'; END IF;
 PERFORM 1 FROM public.users WHERE id=target AND role IN ('Admin','Staff','Inspector') FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Account unavailable'; END IF;
 key:=replace(split_part(split_part(address,'@',1),'+',1),'.','')||'@gmail.com';
 PERFORM pg_advisory_xact_lock(hashtextextended(key,0));
 IF EXISTS(SELECT 1 FROM psms_accounts.recovery_emails WHERE mailbox_key=key AND user_id<>target) THEN RAISE EXCEPTION 'Mailbox already registered' USING ERRCODE='23505'; END IF;
 INSERT INTO psms_accounts.recovery_emails(user_id,email,admin_registered) VALUES(target,address,true)
 ON CONFLICT(user_id) DO UPDATE SET email=EXCLUDED.email,admin_registered=true,revision=recovery_emails.revision+1,verified_at=NULL,updated_at=clock_timestamp();
 UPDATE psms_accounts.otp_challenges SET consumed_at=clock_timestamp() WHERE user_id=target AND consumed_at IS NULL;
 UPDATE psms_accounts.recovery_tokens SET consumed_at=clock_timestamp() WHERE user_id=target AND consumed_at IS NULL;
 INSERT INTO public.audit_trail(dt,"user",action,module,ref,details)
 SELECT clock_timestamp()::text,username,'Registered Gmail Replaced','Account',target::text,btrim(reason) FROM public.users WHERE id=actor;
END;$function$;

CREATE OR REPLACE FUNCTION psms_accounts.otp_enroll_v1(target bigint, address text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE actor bigint; key text;
BEGIN
 actor:=psms_accounts.recovery_actor_v1();
 IF (SELECT role FROM public.users WHERE id=actor) IS DISTINCT FROM 'Admin'
  OR NOT EXISTS(SELECT 1 FROM public.users WHERE id=target AND role IN ('Staff','Inspector') AND status='Inactive')
  OR address IS NULL OR address !~ '^[a-z0-9][a-z0-9.+_-]{0,63}@gmail[.]com$' THEN RAISE EXCEPTION 'Invalid enrollment' USING ERRCODE='42501'; END IF;
 key:=replace(split_part(split_part(address,'@',1),'+',1),'.','')||'@gmail.com';
 PERFORM pg_advisory_xact_lock(hashtextextended(key,0));
 IF EXISTS(SELECT 1 FROM psms_accounts.recovery_emails WHERE mailbox_key=key) THEN RAISE EXCEPTION 'Mailbox already registered' USING ERRCODE='23505'; END IF;
 INSERT INTO psms_accounts.otp_enrollments(user_id) VALUES(target);
 INSERT INTO psms_accounts.recovery_emails(user_id,email,admin_registered) VALUES(target,address,true);
END;$function$;

CREATE OR REPLACE FUNCTION psms_accounts.otp_issue_v1(username_input text, email_input text, purpose text, challenge text, proof text, peer text, identity_key text, expected_hash text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE actor bigint; employee record; address record; stamp timestamptz;
BEGIN
 IF challenge IS NULL OR challenge !~ '^[0-9a-f]{64}$' OR proof IS NULL OR proof !~ '^[0-9a-f]{64}$'
  OR peer IS NULL OR peer !~ '^[0-9a-f]{64}$' OR identity_key IS NULL OR identity_key !~ '^[0-9a-f]{64}$'
  OR purpose IS NULL OR purpose NOT IN ('activate','verify','forgot','change') THEN RETURN NULL; END IF;
 -- Budgets precede every actor/user lock in BOTH public and authenticated paths.
 IF NOT psms_accounts.otp_budget_v1('request-peer:'||peer,10,900) THEN RETURN NULL; END IF;
 IF NOT psms_accounts.otp_budget_v1('request-identity:'||identity_key,3,900) THEN RETURN NULL; END IF;
 IF purpose='change' THEN
  actor:=psms_accounts.recovery_actor_v1();
  SELECT id,username,password,role,status INTO employee FROM public.users WHERE id=actor FOR UPDATE;
  IF expected_hash IS NULL OR employee.password IS DISTINCT FROM expected_hash THEN RAISE EXCEPTION 'Current credential required' USING ERRCODE='42501'; END IF;
 ELSE
  SELECT id,username,password,role,status INTO employee FROM public.users WHERE username=username_input AND role IN ('Admin','Staff','Inspector') FOR UPDATE;
 END IF;
 IF NOT FOUND THEN RETURN NULL; END IF;
 SELECT * INTO address FROM psms_accounts.recovery_emails WHERE user_id=employee.id FOR UPDATE;
 IF NOT FOUND OR (purpose<>'change' AND address.email IS DISTINCT FROM email_input) THEN RETURN NULL; END IF;
 IF purpose='activate' THEN
  IF employee.status<>'Inactive' OR NOT EXISTS(SELECT 1 FROM psms_accounts.otp_enrollments WHERE user_id=employee.id AND pending) THEN RETURN NULL; END IF;
 ELSE
  IF employee.status<>'Active' OR (purpose IN ('forgot','change') AND address.verified_at IS NULL AND NOT address.admin_registered) THEN RETURN NULL; END IF;
 END IF;
 stamp:=clock_timestamp();
 IF EXISTS(SELECT 1 FROM psms_accounts.otp_challenges WHERE user_id=employee.id AND issued_at>stamp-interval '60 seconds') THEN RETURN NULL; END IF;
 -- Unknown identities cannot exhaust the shared sending quota. Every issuer
 -- takes this global budget only after its actor/user/email locks, consistently.
 IF NOT psms_accounts.otp_budget_v1('request-global',250,86400) THEN RETURN NULL; END IF;
 stamp:=clock_timestamp(); -- Start the exact 180-second lifetime after lock/budget waits.
 UPDATE psms_accounts.otp_challenges SET consumed_at=stamp WHERE user_id=employee.id AND consumed_at IS NULL;
 INSERT INTO psms_accounts.otp_challenges(challenge_id,user_id,kind,code_mac,credential_tag,email,email_revision,issued_by,issued_at,expires_at)
 VALUES(challenge,employee.id,purpose,proof,encode(sha256(convert_to(employee.password,'UTF8')),'hex'),address.email,address.revision,actor,stamp,stamp+interval '180 seconds');
 INSERT INTO public.audit_trail(dt,"user",action,module,ref,details)
 VALUES(stamp::text,'OTP service','OTP Issued','Account',employee.id::text,purpose||'; 180-second lifetime; two incorrect attempts maximum');
 RETURN jsonb_build_object('email',address.email);
END;$function$;

CREATE OR REPLACE FUNCTION psms_accounts.otp_state_v1(ids bigint[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE actor bigint; result jsonb;
BEGIN
 actor:=psms_accounts.recovery_actor_v1(false);
 IF (SELECT role FROM public.users WHERE id=actor)<>'Admin' AND (ids IS NULL OR ids<>ARRAY[actor]) THEN
  RAISE EXCEPTION 'Own account only' USING ERRCODE='42501'; END IF;
 SELECT coalesce(jsonb_object_agg(e.user_id::text,jsonb_build_object('email',e.email,'admin_registered',e.admin_registered,'verified',e.verified_at IS NOT NULL,
  'pending_activation',coalesce(n.pending,false),'last_status',c.delivery_status)),'{}'::jsonb) INTO result
 FROM psms_accounts.recovery_emails e LEFT JOIN psms_accounts.otp_enrollments n ON n.user_id=e.user_id
 LEFT JOIN LATERAL(SELECT delivery_status FROM psms_accounts.otp_challenges WHERE user_id=e.user_id ORDER BY issued_at DESC LIMIT 1)c ON true
 WHERE e.user_id=ANY(ids);
 RETURN result;
END;$function$;

CREATE OR REPLACE FUNCTION psms_accounts.recovery_email_set_v1(target bigint, address text, expected_hash text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE actor bigint; actor_role text; employee record;
BEGIN
 actor:=psms_accounts.recovery_actor_v1();SELECT role INTO actor_role FROM public.users WHERE id=actor;
 IF actor<>target AND actor_role<>'Admin' THEN RAISE EXCEPTION 'Admin or self required' USING ERRCODE='42501'; END IF;
 SELECT id,password,role,status INTO employee FROM public.users WHERE id=target FOR UPDATE;
 IF NOT FOUND OR employee.status IS DISTINCT FROM 'Active' OR employee.role IS NULL OR employee.role NOT IN ('Admin','Staff','Inspector')
  OR (actor<>target AND employee.role='Admin')
  OR (actor=target AND (expected_hash IS NULL OR expected_hash IS DISTINCT FROM employee.password)) THEN
  RAISE EXCEPTION 'Account authorization changed' USING ERRCODE='42501'; END IF;
 IF EXISTS(SELECT 1 FROM psms_accounts.recovery_emails WHERE user_id=target AND email=address) THEN RETURN; END IF;
 INSERT INTO psms_accounts.recovery_emails(user_id,email,admin_registered) VALUES(target,address,actor_role='Admin')
 ON CONFLICT(user_id) DO UPDATE SET email=EXCLUDED.email,admin_registered=EXCLUDED.admin_registered,revision=psms_accounts.recovery_emails.revision+1,
  verified_at=NULL,updated_at=clock_timestamp();
 UPDATE psms_accounts.recovery_tokens SET consumed_at=clock_timestamp() WHERE user_id=target AND consumed_at IS NULL;
 INSERT INTO public.audit_trail(dt,"user",action,module,ref,details)
 SELECT to_char(clock_timestamp() AT TIME ZONE 'Asia/Manila','Mon DD, YYYY HH12:MI AM'),username,
  'Recovery Email Updated','Account',target::text,'Old recovery links invalidated' FROM public.users WHERE id=actor;
END;$function$;
