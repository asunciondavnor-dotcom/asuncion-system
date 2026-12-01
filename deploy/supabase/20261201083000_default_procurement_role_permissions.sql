-- Staff approvals follow the account role for both existing and new accounts.
-- Keep the old per-account grants for rollback. Current approval checks use the role.

CREATE OR REPLACE FUNCTION psms_workflow.role_approver_v1(p_permission text)
 RETURNS TABLE(id bigint, username text)
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE v_claim jsonb := current_setting('psms.workbook_actor',true)::jsonb;
BEGIN
    RETURN QUERY SELECT a.id,a.username
      FROM psms_session_gate.actor((v_claim->>'uid')::bigint,v_claim->>'sid') a
      WHERE a.role IN ('Admin','Staff')
        AND p_permission IN ('ppmp','app','pr','aoq','po','verification','iar_accept');
    IF NOT FOUND THEN RAISE EXCEPTION 'Workflow approver denied' USING ERRCODE='PA003'; END IF;
END
$function$;

CREATE OR REPLACE FUNCTION psms_aoq_api.approve_tolerated_pr_po_v4(p_nlp_id bigint, p_mapping jsonb, p_checks jsonb, p_reason text, p_evidence_reference text, p_confirm boolean)
 RETURNS TABLE(nlp_id bigint, po_id bigint)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
 SET row_security TO 'on'
 SET "TimeZone" TO 'UTC'
 SET lc_time TO 'C'
 SET lock_timeout TO '5s'
AS $function$
DECLARE v_actor record;v_role text;v_preview record;v_aoq record;v_pr record;v_po record;v_nlp record;
 v_policy text;v_nlp_hash text;v_stamp timestamptz:=clock_timestamp();v_pr_count integer;v_po_count integer;v_percentage numeric;
BEGIN
 IF current_setting('transaction_isolation')<>'read committed' THEN RAISE EXCEPTION 'Read committed required' USING ERRCODE='PA002';END IF;
 SELECT * INTO STRICT v_actor FROM psms_aoq_api.approval_actor_v1();
 SELECT role INTO v_role FROM public.users WHERE id=v_actor.actor_id;
 SELECT n.po_id,n.pr_id,p.aoq_id INTO v_preview FROM public.nlp n JOIN public.po p ON p.id=n.po_id WHERE n.id=p_nlp_id;
 IF NOT FOUND THEN RAISE EXCEPTION 'Verification unavailable' USING ERRCODE='PA004';END IF;
 SELECT id,pr_id,status INTO v_aoq FROM public.aoq WHERE id=v_preview.aoq_id FOR SHARE;
 SELECT id,no,status,items,app_id,ppmp_id,office INTO v_pr FROM public.pr WHERE id=v_preview.pr_id FOR UPDATE;
 SELECT id,no,aoq_id,pr_id,status,items INTO v_po FROM public.po WHERE id=v_preview.po_id FOR UPDATE;
 SELECT verification.id,verification.no,verification.po_id,verification.pr_id,verification.workflow_version,verification.status,
  verification.result,verification.confidence,verification.details,verification.technical_status,verification.model_version,
  verification.pr_items_hash,verification.po_items_hash INTO v_nlp FROM public.nlp AS verification WHERE verification.id=p_nlp_id FOR UPDATE;
 IF v_nlp.workflow_version IS DISTINCT FROM 2 OR v_nlp.status IS DISTINCT FROM 'For Review'
  OR v_nlp.po_id IS DISTINCT FROM v_po.id OR v_nlp.pr_id IS DISTINCT FROM v_pr.id
  OR v_po.aoq_id IS DISTINCT FROM v_aoq.id OR v_po.status IS DISTINCT FROM 'Approved'
  OR v_pr.status IS DISTINCT FROM 'Approved' OR v_aoq.status IS DISTINCT FROM 'Approved'
  OR (v_aoq.pr_id IS NOT NULL AND v_aoq.pr_id IS DISTINCT FROM v_pr.id)
  OR (v_po.pr_id IS NOT NULL AND v_po.pr_id IS DISTINCT FROM v_pr.id) THEN
  RAISE EXCEPTION 'Sources or verification changed' USING ERRCODE='PA002';END IF;
 IF v_nlp.pr_items_hash IS DISTINCT FROM encode(sha256(convert_to(coalesce(v_pr.items,''),'UTF8')),'hex')
  OR v_nlp.po_items_hash IS DISTINCT FROM encode(sha256(convert_to(coalesce(v_po.items,''),'UTF8')),'hex') THEN
  RAISE EXCEPTION 'Sources or verification changed' USING ERRCODE='PA002';END IF;

 -- A replacement may be reviewed only while its immutable lineage still matches.
 IF v_nlp.details::jsonb ? 'verification_lineage' OR EXISTS(
  SELECT 1 FROM psms_documents.nlp_legacy_replacements l WHERE l.replacement_nlp_id=v_nlp.id) THEN
  PERFORM 1 FROM psms_documents.nlp_legacy_replacements l JOIN public.nlp old ON old.id=l.legacy_nlp_id
   WHERE l.replacement_nlp_id=v_nlp.id AND l.po_id=v_po.id AND l.pr_id=v_pr.id
    AND v_nlp.details::jsonb->'verification_lineage'->>'legacy_nlp_id'=l.legacy_nlp_id::text
    AND v_nlp.details::jsonb->'verification_lineage'->>'legacy_record_sha256'=l.legacy_record_sha256
    AND encode(sha256(convert_to(to_jsonb(old)::text,'UTF8')),'hex')=l.legacy_record_sha256
   FOR SHARE OF old;
  IF NOT FOUND THEN RAISE EXCEPTION 'Saved legacy lineage changed' USING ERRCODE='PA002';END IF;
 END IF;

 IF v_aoq.pr_id IS NULL THEN
  SELECT policy->>'link_authority' INTO v_policy FROM psms_documents.procurement_policy WHERE singleton;
  IF v_policy IS NULL OR v_policy='PENDING' THEN RAISE EXCEPTION 'Independent PR-PO authorization policy pending' USING ERRCODE='PA005';END IF;
  IF v_policy NOT IN ('ADMIN_DOCUMENTED','EXISTING_REVIEWERS_DOCUMENTED')
     OR coalesce(v_role,'') NOT IN ('Admin','Staff') THEN
   RAISE EXCEPTION 'Authorized procurement relationship reviewer required' USING ERRCODE='PA003';END IF;
  PERFORM 1 FROM public.app_plan a JOIN public.ppmp m ON m.id=a.ppmp_id
      WHERE a.id=v_pr.app_id AND a.status='Approved' AND m.status='Approved'
       AND (v_pr.ppmp_id IS NULL OR v_pr.ppmp_id=m.id) FOR SHARE OF a,m;
  IF NOT FOUND THEN
   RAISE EXCEPTION 'Approved planning evidence required for independent relationship' USING ERRCODE='PA006';END IF;
 END IF;
 IF p_confirm IS DISTINCT FROM true OR p_reason IS NULL OR length(btrim(p_reason)) NOT BETWEEN 10 AND 2000
  OR p_evidence_reference IS NULL OR length(btrim(p_evidence_reference)) NOT BETWEEN 3 AND 500 THEN
  RAISE EXCEPTION 'Documented relationship confirmation required' USING ERRCODE='PA001';END IF;
 IF v_nlp.result IS NULL OR v_nlp.result NOT IN ('Acceptable','Needs Review','Needs Recanvass','Reject') THEN
  RAISE EXCEPTION 'Saved original model output required' USING ERRCODE='PA001';END IF;
 v_percentage:=psms_aoq_api.require_ten_percent_review_v4(v_nlp.technical_status,
  v_nlp.details::jsonb->'technical_comparison',p_mapping,p_checks);
 IF EXISTS(SELECT 1 FROM psms_documents.pr_po_reviews AS proof WHERE proof.po_id=v_po.id) THEN
  RAISE EXCEPTION 'Official relationship already reviewed' USING ERRCODE='PA002';END IF;
 IF EXISTS(SELECT 1 FROM psms_documents.pr_po_reviews WHERE pr_id=v_pr.id)
  OR EXISTS(SELECT 1 FROM public.po other_po JOIN public.aoq other_aoq ON other_aoq.id=other_po.aoq_id
     WHERE other_po.id<>v_po.id AND coalesce(other_po.pr_id,other_aoq.pr_id)=v_pr.id
       AND other_po.status IN ('For Review','Approved')) THEN
  RAISE EXCEPTION 'PR already has an active purchase order' USING ERRCODE='PA002';END IF;
 UPDATE public.nlp SET status='Approved',staff_decision=result,reviewed_by=v_actor.actor_id,reviewed_at=v_stamp,
  review_mapping=p_mapping,relationship_reason=btrim(p_reason),evidence_reference=btrim(p_evidence_reference),
  details=(details::jsonb||jsonb_build_object('threshold_approval_v4',jsonb_build_object(
    'version',1,'percentage',v_percentage,'technical_comparison',v_nlp.details::jsonb->'technical_comparison',
    'pr_items_hash',v_nlp.pr_items_hash,'po_items_hash',v_nlp.po_items_hash),
    'reviewed_technical_checks',p_checks,'reviewed_procurement_context',
    jsonb_build_object('pr_app_id',v_pr.app_id,'pr_ppmp_id',v_pr.ppmp_id,'pr_office',v_pr.office)))::text WHERE id=p_nlp_id;
 UPDATE public.po SET pr_id=v_pr.id WHERE id=v_po.id;
 SELECT encode(sha256(convert_to(jsonb_build_array(n.pr_id,n.po_id,n.result,n.confidence,n.details,n.technical_status,n.model_version,n.pr_items_hash,n.po_items_hash)::text,'UTF8')),'hex')
  INTO v_nlp_hash FROM public.nlp n WHERE n.id=p_nlp_id;
 INSERT INTO psms_documents.pr_po_reviews(po_id,pr_id,nlp_id,pr_items_hash,po_items_hash,nlp_hash,
  reviewer_id,reviewed_at,item_mapping,justification,evidence_reference)
 VALUES(v_po.id,v_pr.id,p_nlp_id,v_nlp.pr_items_hash,v_nlp.po_items_hash,v_nlp_hash,v_actor.actor_id,v_stamp,
  p_mapping,btrim(p_reason),btrim(p_evidence_reference));
 INSERT INTO public.audit_trail(dt,"user",action,module,ref,details)
 VALUES(to_char(v_stamp AT TIME ZONE 'Asia/Manila','Mon DD, YYYY HH12:MI AM'),v_actor.actor_username,
  'Authorized PR-PO Relationship','NLP',v_nlp.no,'PR '||v_pr.no||'; PO '||v_po.no||'; final affected-item discrepancy '||v_percentage::text||'%; manual <=10% policy; evidence: '||btrim(p_evidence_reference));
 RETURN QUERY SELECT p_nlp_id,v_po.id;
END $function$;

CREATE OR REPLACE FUNCTION psms_aoq_api.review_approved_pr_po_verification_v2(p_nlp_id bigint, p_mapping jsonb, p_checks jsonb, p_reason text, p_evidence_reference text, p_confirm boolean)
 RETURNS TABLE(nlp_id bigint, po_id bigint)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
 SET row_security TO 'on'
 SET "TimeZone" TO 'UTC'
 SET lc_time TO 'C'
 SET lock_timeout TO '5s'
AS $function$
DECLARE v_actor record;v_role text;v_preview record;v_aoq record;v_pr record;v_po record;v_nlp record;
 v_policy text;v_nlp_hash text;v_stamp timestamptz:=clock_timestamp();v_pr_count integer;v_po_count integer;
BEGIN
 IF current_setting('transaction_isolation')<>'read committed' THEN RAISE EXCEPTION 'Read committed required' USING ERRCODE='PA002';END IF;
 SELECT * INTO STRICT v_actor FROM psms_aoq_api.approval_actor_v1();
 SELECT role INTO v_role FROM public.users WHERE id=v_actor.actor_id;
 SELECT n.po_id,n.pr_id,p.aoq_id INTO v_preview FROM public.nlp n JOIN public.po p ON p.id=n.po_id WHERE n.id=p_nlp_id;
 IF NOT FOUND THEN RAISE EXCEPTION 'Verification unavailable' USING ERRCODE='PA004';END IF;
 SELECT id,pr_id,status INTO v_aoq FROM public.aoq WHERE id=v_preview.aoq_id FOR SHARE;
 SELECT id,no,status,items,app_id,ppmp_id,office INTO v_pr FROM public.pr WHERE id=v_preview.pr_id FOR UPDATE;
 SELECT id,no,aoq_id,pr_id,status,items INTO v_po FROM public.po WHERE id=v_preview.po_id FOR UPDATE;
 SELECT verification.id,verification.no,verification.po_id,verification.pr_id,verification.workflow_version,verification.status,
  verification.result,verification.confidence,verification.details,verification.technical_status,verification.model_version,
  verification.pr_items_hash,verification.po_items_hash INTO v_nlp FROM public.nlp AS verification WHERE verification.id=p_nlp_id FOR UPDATE;
 IF v_nlp.workflow_version IS DISTINCT FROM 2 OR v_nlp.status IS DISTINCT FROM 'For Review'
  OR v_nlp.po_id IS DISTINCT FROM v_po.id OR v_nlp.pr_id IS DISTINCT FROM v_pr.id
  OR v_po.aoq_id IS DISTINCT FROM v_aoq.id OR v_po.status IS DISTINCT FROM 'Approved'
  OR v_pr.status IS DISTINCT FROM 'Approved' OR v_aoq.status IS DISTINCT FROM 'Approved'
  OR (v_aoq.pr_id IS NOT NULL AND v_aoq.pr_id IS DISTINCT FROM v_pr.id)
  OR (v_po.pr_id IS NOT NULL AND v_po.pr_id IS DISTINCT FROM v_pr.id) THEN
  RAISE EXCEPTION 'Sources or verification changed' USING ERRCODE='PA002';END IF;
 IF v_nlp.pr_items_hash IS DISTINCT FROM encode(sha256(convert_to(coalesce(v_pr.items,''),'UTF8')),'hex')
  OR v_nlp.po_items_hash IS DISTINCT FROM encode(sha256(convert_to(coalesce(v_po.items,''),'UTF8')),'hex') THEN
  RAISE EXCEPTION 'Sources or verification changed' USING ERRCODE='PA002';END IF;

 -- A replacement may be reviewed only while its immutable lineage still matches.
 IF v_nlp.details::jsonb ? 'verification_lineage' OR EXISTS(
  SELECT 1 FROM psms_documents.nlp_legacy_replacements l WHERE l.replacement_nlp_id=v_nlp.id) THEN
  PERFORM 1 FROM psms_documents.nlp_legacy_replacements l JOIN public.nlp old ON old.id=l.legacy_nlp_id
   WHERE l.replacement_nlp_id=v_nlp.id AND l.po_id=v_po.id AND l.pr_id=v_pr.id
    AND v_nlp.details::jsonb->'verification_lineage'->>'legacy_nlp_id'=l.legacy_nlp_id::text
    AND v_nlp.details::jsonb->'verification_lineage'->>'legacy_record_sha256'=l.legacy_record_sha256
    AND encode(sha256(convert_to(to_jsonb(old)::text,'UTF8')),'hex')=l.legacy_record_sha256
   FOR SHARE OF old;
  IF NOT FOUND THEN RAISE EXCEPTION 'Saved legacy lineage changed' USING ERRCODE='PA002';END IF;
 END IF;

 IF v_aoq.pr_id IS NULL THEN
  SELECT policy->>'link_authority' INTO v_policy FROM psms_documents.procurement_policy WHERE singleton;
  IF v_policy IS NULL OR v_policy='PENDING' THEN RAISE EXCEPTION 'Independent PR-PO authorization policy pending' USING ERRCODE='PA005';END IF;
  IF v_policy NOT IN ('ADMIN_DOCUMENTED','EXISTING_REVIEWERS_DOCUMENTED')
     OR coalesce(v_role,'') NOT IN ('Admin','Staff') THEN
   RAISE EXCEPTION 'Authorized procurement relationship reviewer required' USING ERRCODE='PA003';END IF;
  PERFORM 1 FROM public.app_plan a JOIN public.ppmp m ON m.id=a.ppmp_id
      WHERE a.id=v_pr.app_id AND a.status='Approved' AND m.status='Approved'
       AND (v_pr.ppmp_id IS NULL OR v_pr.ppmp_id=m.id) FOR SHARE OF a,m;
  IF NOT FOUND THEN
   RAISE EXCEPTION 'Approved planning evidence required for independent relationship' USING ERRCODE='PA006';END IF;
 END IF;
 IF p_confirm IS DISTINCT FROM true OR p_reason IS NULL OR length(btrim(p_reason)) NOT BETWEEN 10 AND 2000
  OR p_evidence_reference IS NULL OR length(btrim(p_evidence_reference)) NOT BETWEEN 3 AND 500 THEN
  RAISE EXCEPTION 'Documented relationship confirmation required' USING ERRCODE='PA001';END IF;
 v_pr_count:=jsonb_array_length(v_pr.items::jsonb);v_po_count:=jsonb_array_length(v_po.items::jsonb);
 IF jsonb_typeof(p_mapping) IS DISTINCT FROM 'array' OR jsonb_typeof(p_checks) IS DISTINCT FROM 'object'
  OR jsonb_array_length(p_mapping)<>v_pr_count OR v_pr_count<>v_po_count
  OR p_checks->>'technical_status' IS DISTINCT FROM 'MATCH'
  OR jsonb_typeof(p_checks->'rows') IS DISTINCT FROM 'array'
  OR jsonb_array_length(p_checks->'rows')<>v_pr_count
  OR p_checks->>'version' IS DISTINCT FROM 'PR_PO_REVIEW_V1'
  OR p_checks->'extra_or_unallocated_items' IS DISTINCT FROM '[]'::jsonb
  OR p_checks->'missing_or_unresolved_pr_items' IS DISTINCT FROM '[]'::jsonb
  OR EXISTS(SELECT 1 FROM jsonb_array_elements(p_checks->'rows') WITH ORDINALITY AS review_row(value,position)
     WHERE review_row.value->>'identity' IS NULL OR review_row.value->>'identity' NOT IN ('EXACT_NAME','HUMAN_CONFIRMED')
      OR review_row.value->>'pr_position' IS DISTINCT FROM review_row.position::text
      OR review_row.value->'po_position' IS DISTINCT FROM p_mapping->(review_row.position::integer-1)
      OR jsonb_typeof(review_row.value->'checks') IS DISTINCT FROM 'array'
      OR jsonb_array_length(review_row.value->'checks')<2
      OR EXISTS(SELECT 1 FROM jsonb_array_elements(review_row.value->'checks') AS item_check(value)
          WHERE item_check.value->>'state' IS DISTINCT FROM 'MATCH'))
  OR EXISTS(SELECT 1 FROM jsonb_array_elements(p_mapping) AS mapping_entry(value)
     WHERE jsonb_typeof(mapping_entry.value)<>'number' OR mapping_entry.value::text !~ '^[1-9][0-9]*$'
      OR (mapping_entry.value::text)::numeric>v_po_count)
  OR (SELECT count(DISTINCT mapping_entry.value) FROM jsonb_array_elements(p_mapping) AS mapping_entry(value))<>v_po_count
  OR v_nlp.result IS NULL OR v_nlp.result NOT IN ('Acceptable','Needs Review') THEN
  RAISE EXCEPTION 'Complete reviewed correspondence and technical compliance required' USING ERRCODE='PA001';END IF;
 PERFORM psms_aoq_api.require_saved_technical_match_v2(v_nlp.technical_status,
  v_nlp.details::jsonb->'technical_comparison',p_mapping,p_checks);
 IF EXISTS(SELECT 1 FROM psms_documents.pr_po_reviews AS proof WHERE proof.po_id=v_po.id) THEN
  RAISE EXCEPTION 'Official relationship already reviewed' USING ERRCODE='PA002';END IF;
 IF EXISTS(SELECT 1 FROM psms_documents.pr_po_reviews WHERE pr_id=v_pr.id)
  OR EXISTS(SELECT 1 FROM public.po other_po JOIN public.aoq other_aoq ON other_aoq.id=other_po.aoq_id
     WHERE other_po.id<>v_po.id AND coalesce(other_po.pr_id,other_aoq.pr_id)=v_pr.id
       AND other_po.status IN ('For Review','Approved')) THEN
  RAISE EXCEPTION 'PR already has an active purchase order' USING ERRCODE='PA002';END IF;
 UPDATE public.nlp SET status='Approved',staff_decision=result,reviewed_by=v_actor.actor_id,reviewed_at=v_stamp,
  technical_status='MATCH',review_mapping=p_mapping,relationship_reason=btrim(p_reason),evidence_reference=btrim(p_evidence_reference),
  details=(details::jsonb||jsonb_build_object('reviewed_technical_checks',p_checks,'reviewed_procurement_context',
    jsonb_build_object('pr_app_id',v_pr.app_id,'pr_ppmp_id',v_pr.ppmp_id,'pr_office',v_pr.office)))::text WHERE id=p_nlp_id;
 UPDATE public.po SET pr_id=v_pr.id WHERE id=v_po.id;
 SELECT encode(sha256(convert_to(jsonb_build_array(n.pr_id,n.po_id,n.result,n.confidence,n.details,n.technical_status,n.model_version,n.pr_items_hash,n.po_items_hash)::text,'UTF8')),'hex')
  INTO v_nlp_hash FROM public.nlp n WHERE n.id=p_nlp_id;
 INSERT INTO psms_documents.pr_po_reviews(po_id,pr_id,nlp_id,pr_items_hash,po_items_hash,nlp_hash,
  reviewer_id,reviewed_at,item_mapping,justification,evidence_reference)
 VALUES(v_po.id,v_pr.id,p_nlp_id,v_nlp.pr_items_hash,v_nlp.po_items_hash,v_nlp_hash,v_actor.actor_id,v_stamp,
  p_mapping,btrim(p_reason),btrim(p_evidence_reference));
 INSERT INTO public.audit_trail(dt,"user",action,module,ref,details)
 VALUES(to_char(v_stamp AT TIME ZONE 'Asia/Manila','Mon DD, YYYY HH12:MI AM'),v_actor.actor_username,
  'Authorized PR-PO Relationship','NLP',v_nlp.no,'PR '||v_pr.no||'; PO '||v_po.no||'; evidence: '||btrim(p_evidence_reference));
 RETURN QUERY SELECT p_nlp_id,v_po.id;
END $function$;
