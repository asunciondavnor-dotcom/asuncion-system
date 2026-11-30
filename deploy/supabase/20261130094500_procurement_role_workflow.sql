-- Additive role assignments and a separate IAR inspection record.
-- Existing approved IARs, inventory entries and source approvals are retained.
CREATE TABLE psms_workflow.staff_permissions (
    user_id bigint NOT NULL REFERENCES public.users(id),
    permission text NOT NULL CHECK (permission IN ('ppmp','app','pr','aoq','po','verification','iar_accept')),
    PRIMARY KEY (user_id, permission)
);
CREATE TABLE psms_workflow.iar_inspections (
    iar_id bigint PRIMARY KEY REFERENCES public.iar(id),
    revision uuid NOT NULL DEFAULT gen_random_uuid(),
    iar_hash text NOT NULL,
    po_hash text NOT NULL,
    findings jsonb NOT NULL,
    display_items jsonb NOT NULL,
    inspector_id bigint NOT NULL REFERENCES public.users(id),
    inspector_name text NOT NULL,
    inspected_at text NOT NULL
);
ALTER TABLE psms_workflow.staff_permissions OWNER TO psms_workflow_owner;
ALTER TABLE psms_workflow.iar_inspections OWNER TO psms_workflow_owner;
ALTER TABLE psms_workflow.staff_permissions ENABLE ROW LEVEL SECURITY;
ALTER TABLE psms_workflow.iar_inspections ENABLE ROW LEVEL SECURITY;
CREATE POLICY staff_permissions_backend_read ON psms_workflow.staff_permissions FOR SELECT TO psms_vercel_backend USING (true);
CREATE POLICY iar_inspections_backend_read ON psms_workflow.iar_inspections FOR SELECT TO psms_vercel_backend USING (true);
REVOKE ALL ON psms_workflow.staff_permissions,psms_workflow.iar_inspections FROM PUBLIC,anon,authenticated,service_role,psms_vercel_backend;
GRANT SELECT ON psms_workflow.staff_permissions,psms_workflow.iar_inspections TO psms_vercel_backend;

CREATE FUNCTION psms_workflow.role_approver_v1(p_permission text)
RETURNS TABLE(id bigint, username text)
LANGUAGE plpgsql SET search_path TO pg_catalog, pg_temp AS $function$
DECLARE v_claim jsonb := current_setting('psms.workbook_actor',true)::jsonb;
BEGIN
    RETURN QUERY SELECT a.id,a.username
      FROM psms_session_gate.actor((v_claim->>'uid')::bigint,v_claim->>'sid') a
      WHERE a.role='Admin' OR (a.role='Staff' AND EXISTS (
          SELECT 1 FROM psms_workflow.staff_permissions p WHERE p.user_id=a.id AND p.permission=p_permission));
    IF NOT FOUND THEN RAISE EXCEPTION 'Workflow approver denied' USING ERRCODE='PA003'; END IF;
END
$function$;
ALTER FUNCTION psms_workflow.role_approver_v1(text) OWNER TO psms_workflow_owner;
REVOKE ALL ON FUNCTION psms_workflow.role_approver_v1(text) FROM PUBLIC,anon,authenticated,service_role,psms_vercel_backend;

CREATE FUNCTION psms_workflow.set_staff_permissions_v1(p_user bigint, p_permissions text[])
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path TO pg_catalog, pg_temp AS $function$
DECLARE v_actor record;
BEGIN
    SELECT * INTO v_actor FROM psms_workflow.actor(ARRAY['Admin']);
    PERFORM 1 FROM public.users u WHERE u.id=p_user AND u.role='Staff' AND u.status='Active' FOR SHARE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Select an active Staff account' USING ERRCODE='PA004'; END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended('staff-workflow-permissions:'||p_user,0));
    DELETE FROM psms_workflow.staff_permissions WHERE user_id=p_user;
    INSERT INTO psms_workflow.staff_permissions(user_id,permission)
        SELECT p_user, unnest(p_permissions);
    INSERT INTO public.audit_trail(dt,"user",action,module,ref,details)
    VALUES(psms_workflow.stamp(),v_actor.username,'Updated workflow permissions','User Management',p_user::text,
           coalesce(array_to_string(p_permissions,', '),''));
END
$function$;
ALTER FUNCTION psms_workflow.set_staff_permissions_v1(bigint,text[]) OWNER TO psms_workflow_owner;
REVOKE ALL ON FUNCTION psms_workflow.set_staff_permissions_v1(bigint,text[]) FROM PUBLIC,anon,authenticated,service_role,psms_vercel_backend;
GRANT EXECUTE ON FUNCTION psms_workflow.set_staff_permissions_v1(bigint,text[]) TO psms_vercel_backend;

CREATE OR REPLACE FUNCTION psms_workflow.process_iar_roles_v1(p_id bigint, p_iar_hash text, p_po_hash text, p_inspection jsonb, p_accept boolean, p_revision uuid)
 RETURNS TABLE(no text, changed boolean)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
 SET row_security TO 'on'
 SET lock_timeout TO '5s'
AS $function$
DECLARE
    v_actor record; v_po record; v_iar public.iar%ROWTYPE; v_po_id bigint;
    v_count integer; v_index integer; v_item jsonb; v_source jsonb; v_check jsonb;
    v_ordered numeric; v_delivered numeric; v_accepted numeric; v_rejected numeric; v_damaged numeric;
    v_category text; v_findings text; v_name text; v_unit text; v_cost numeric;
    v_property_class text; v_acquired date;
    v_dataset bigint; v_stock bigint; v_posted integer := 0; v_items jsonb := '[]';
    v_stamp text := psms_workflow.stamp(); v_saved psms_workflow.iar_inspections%ROWTYPE;
BEGIN
    IF p_accept IS NULL THEN RAISE EXCEPTION 'Choose an IAR action' USING ERRCODE='PA001'; END IF;
    IF p_accept THEN
        SELECT * INTO v_actor FROM psms_workflow.role_approver_v1('iar_accept');
    ELSE
        SELECT * INTO v_actor FROM psms_workflow.actor(ARRAY['Admin','Inspector']);
    END IF;
    PERFORM psms_workflow.require_receiving_policy();
    SELECT i.po_id,i.no,i.status INTO v_iar.po_id,no,v_iar.status FROM public.iar i WHERE i.id=p_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'IAR unavailable' USING ERRCODE='PA004'; END IF;
    IF v_iar.status='Approved' THEN changed:=false; RETURN NEXT; RETURN; END IF;
    v_po_id := v_iar.po_id;
    SELECT * INTO STRICT v_po FROM psms_aoq_api.lock_po_for_workflow_v4(v_po_id,'iar');
    SELECT * INTO v_iar FROM public.iar i WHERE i.id=p_id FOR UPDATE;
    IF NOT FOUND OR v_iar.po_id IS DISTINCT FROM v_po_id THEN
        RAISE EXCEPTION 'IAR source changed' USING ERRCODE='PA002';
    END IF;
    no := v_iar.no;
    IF v_iar.status='Approved' THEN changed:=false; RETURN NEXT; RETURN; END IF;
    SELECT * INTO v_saved FROM psms_workflow.iar_inspections s WHERE s.iar_id=p_id;
    IF p_accept THEN
        IF v_saved.iar_id IS NULL OR v_saved.revision IS DISTINCT FROM p_revision THEN
            RAISE EXCEPTION 'Reopen the current saved inspection before accepting' USING ERRCODE='PA002';
        END IF;
        IF v_saved.inspector_id=v_actor.id THEN
            RAISE EXCEPTION 'A different user must confirm acceptance' USING ERRCODE='PA003';
        END IF;
        p_iar_hash:=v_saved.iar_hash; p_po_hash:=v_saved.po_hash; p_inspection:=v_saved.findings;
    ELSIF v_saved.iar_id IS NOT NULL THEN
        RAISE EXCEPTION 'Inspection is already confirmed' USING ERRCODE='PA002';
    END IF;
    IF v_iar.status IS DISTINCT FROM 'For Review'
       OR p_iar_hash IS DISTINCT FROM encode(sha256(convert_to(v_iar.items,'UTF8')),'hex')
       OR p_po_hash IS DISTINCT FROM encode(sha256(convert_to(v_po.items,'UTF8')),'hex') THEN
        RAISE EXCEPTION 'IAR and approved PO must match the reviewed versions' USING ERRCODE='PA002';
    END IF;
    v_count := psms_workflow.schedule(v_po.items::jsonb);
    IF psms_workflow.schedule(v_iar.items::jsonb)<>v_count OR psms_workflow.schedule(p_inspection)<>v_count THEN
        RAISE EXCEPTION 'Every approved PO line must be inspected' USING ERRCODE='PA001';
    END IF;
    FOR v_index IN 0..v_count-1 LOOP
        v_source := v_po.items::jsonb->v_index;
        v_item := v_iar.items::jsonb->v_index;
        v_check := p_inspection->v_index;
        IF NOT v_item @> v_source OR v_check->>'_IAR Item ID' IS NULL
            OR v_check->>'_IAR Item ID' IS DISTINCT FROM v_item->>'_IAR Item ID' THEN
            RAISE EXCEPTION 'IAR line does not match the approved PO line' USING ERRCODE='PA002';
        END IF;
        v_ordered := psms_workflow.source_number(v_source,
            ARRAY['qty','Quantity','quantity','QTY','Awarded Quantity','Requested Quantity'],4);
        v_delivered := psms_workflow.number(v_check->>'delivered_qty',4);
        v_accepted := psms_workflow.number(v_check->>'received_qty',4);
        v_rejected := psms_workflow.number(v_check->>'rejected_qty',4);
        v_damaged := psms_workflow.number(v_check->>'damaged_qty',4);
        v_findings := btrim(v_check->>'inspection_findings');
        v_category := v_check->>'_Inventory Category';
        v_property_class := nullif(v_check->>'property_class','');
        v_acquired := NULL;
        IF v_ordered<=0 OR v_accepted>v_ordered OR v_accepted+v_rejected<>v_delivered
            OR v_damaged>v_rejected OR coalesce(length(v_findings),0) NOT BETWEEN 1 AND 1000 THEN
            RAISE EXCEPTION 'Invalid IAR inspection findings or quantities' USING ERRCODE='PA001';
        END IF;
        IF v_accepted>0 THEN
            IF v_category IS NULL OR v_category NOT IN ('Equipment','Consumable') OR EXISTS (
                SELECT 1 FROM unnest(ARRAY['category','Category','Source Category','_Procurement Category']) k
                WHERE upper(btrim(v_source->>k))='LIB') THEN
                RAISE EXCEPTION 'Accepted stock needs a valid physical inventory classification' USING ERRCODE='PA001';
            END IF;
            v_name := coalesce(nullif(v_source->>'item',''),v_source->>'Item Name');
            v_unit := coalesce(nullif(v_source->>'unit',''),v_source->>'Unit');
            IF coalesce(btrim(v_name),'')='' OR coalesce(btrim(v_unit),'')='' THEN
                RAISE EXCEPTION 'Source item name and unit are required' USING ERRCODE='PA001';
            END IF;
            v_cost := psms_workflow.source_number(v_source,
                ARRAY['unit_cost','Unit Cost','Estimated Unit Cost','unit_price','Unit Price'],4);
            IF v_category='Equipment' AND v_property_class IS NULL THEN
                RAISE EXCEPTION 'Classify accepted equipment before finalizing the inspection' USING ERRCODE='PA001';
            END IF;
            IF v_property_class IS NOT NULL AND (v_category<>'Equipment'
                OR v_property_class NOT IN ('Semi-expendable','PPE')
                OR (v_property_class='PPE')<>(v_cost>=50000)) THEN
                RAISE EXCEPTION 'Property classification conflicts with the inspection or capitalization threshold' USING ERRCODE='PA001';
            END IF;
            IF v_property_class='PPE' THEN
                IF coalesce(v_check->>'acquisition_date','') !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN
                    RAISE EXCEPTION 'PPE acquisition date is required' USING ERRCODE='PA001';
                END IF;
                v_acquired := (v_check->>'acquisition_date')::date;
                IF v_acquired>(statement_timestamp() AT TIME ZONE 'Asia/Manila')::date THEN
                    RAISE EXCEPTION 'PPE acquisition date cannot be in the future' USING ERRCODE='PA001';
                END IF;
            END IF;
            v_dataset := coalesce(nullif(v_source->>'_Dataset Record ID',''),nullif(v_source->>'_dataset_record_id',''))::bigint;
            IF p_accept THEN
            INSERT INTO public.inventory AS i(item_code,item,description,category,qty,unit,source_po,status,
                created_at,unit_cost,source_dataset_record_id,source_iar_id,source_iar_line,property_class,acquisition_date)
            VALUES(psms_workflow.next_no('INVENTORY'),v_name,
                coalesce(nullif(v_source->>'description',''),nullif(v_source->>'Description / Specification',''),v_source->>'Description',''),
                v_category,v_accepted,v_unit,v_po.no,'Available',v_stamp,v_cost,v_dataset,p_id,v_index+1,
                v_property_class,v_acquired)
            RETURNING i.id INTO v_stock;
            INSERT INTO public.inventory_transactions(inventory_id,document_no,transaction_type,qty,unit,office,created_at,created_by)
                VALUES(v_stock,no,'IAR',v_accepted,v_unit,NULL,v_stamp,v_actor.username);
            v_posted := v_posted+1;
            END IF;
        END IF;
        v_items := v_items || (v_source || jsonb_build_object(
            '_IAR Item ID',v_item->>'_IAR Item ID','_Receiving Contract Version',2,
            '_Inventory Category',CASE WHEN v_accepted>0 THEN v_category END,
            'property_class',CASE WHEN v_accepted>0 THEN v_property_class END,'acquisition_date',v_acquired,
            '_Inspected By',CASE WHEN p_accept THEN v_saved.inspector_name ELSE v_actor.username END,
            '_Inspection Recorded At',CASE WHEN p_accept THEN v_saved.inspected_at ELSE v_stamp END,
            'ordered_qty',v_ordered,'delivered_qty',v_delivered,'received_qty',v_accepted,
            'rejected_qty',v_rejected,'damaged_qty',v_damaged,'missing_qty',greatest(v_ordered-v_delivered,0),
            '_Receiving Quantity Difference',v_accepted-v_ordered,'_Delivery Quantity Difference',v_delivered-v_ordered,
            'inspection_findings',v_findings,'inspection_outcome',CASE
                WHEN v_delivered=0 THEN 'Not delivered' WHEN v_accepted=0 THEN 'Rejected'
                WHEN v_accepted=v_ordered AND v_rejected=0 THEN 'Accepted' ELSE 'Partially accepted' END));
    END LOOP;
    IF NOT p_accept THEN
        INSERT INTO psms_workflow.iar_inspections(iar_id, iar_hash, po_hash, findings, display_items, inspector_id, inspector_name, inspected_at)
        VALUES(p_id,p_iar_hash,p_po_hash,p_inspection,v_items,v_actor.id,v_actor.username,v_stamp);
        INSERT INTO public.audit_trail(dt,"user",action,module,ref,details)
        VALUES(v_stamp,v_actor.username,'Confirmed IAR inspection','IAR',no,'Inspection findings saved for acceptance');
        changed:=true; RETURN NEXT; RETURN;
    END IF;
    PERFORM set_config('psms.signatory_actor',jsonb_build_object('user_id',v_actor.id,
        'sid',current_setting('psms.workbook_actor')::jsonb->>'sid')::text,true);
    UPDATE public.iar SET status='Approved',items=v_items::text WHERE public.iar.id=p_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'IAR approval did not update the document'; END IF;
    INSERT INTO public.audit_trail(dt,"user",action,module,ref,details)
        VALUES(v_stamp,v_actor.username,'Confirmed IAR acceptance','IAR',no,format('%s accepted stock line(s) posted',v_posted));
    changed:=true; RETURN NEXT;
END
$function$;
ALTER FUNCTION psms_workflow.process_iar_roles_v1(bigint,text,text,jsonb,boolean,uuid) OWNER TO psms_workflow_owner;
REVOKE ALL ON FUNCTION psms_workflow.process_iar_roles_v1(bigint,text,text,jsonb,boolean,uuid) FROM PUBLIC,anon,authenticated,service_role,psms_vercel_backend;
GRANT EXECUTE ON FUNCTION psms_workflow.process_iar_roles_v1(bigint,text,text,jsonb,boolean,uuid) TO psms_vercel_backend;

CREATE OR REPLACE FUNCTION psms_aoq_api.mark_pr_po_reviewed_roles_v1(p_nlp_id bigint, p_mapping jsonb, p_checks jsonb, p_reason text, p_evidence_reference text, p_confirm boolean)
 RETURNS TABLE(nlp_id bigint, po_id bigint, new_status text)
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
  IF NOT ((v_policy='ADMIN_DOCUMENTED' AND v_role IN ('Admin','Staff')) OR
          (v_policy='EXISTING_REVIEWERS_DOCUMENTED' AND v_role IN ('Admin','Staff'))) THEN
   RAISE EXCEPTION 'Authorized procurement relationship reviewer required' USING ERRCODE='PA003';END IF;
  PERFORM 1 FROM public.app_plan a JOIN public.ppmp m ON m.id=a.ppmp_id
      WHERE a.id=v_pr.app_id AND a.status='Approved' AND m.status='Approved'
       AND (v_pr.ppmp_id IS NULL OR v_pr.ppmp_id=m.id) FOR SHARE OF a,m;
  IF NOT FOUND THEN
   RAISE EXCEPTION 'Approved planning evidence required for independent relationship' USING ERRCODE='PA006';END IF;
 END IF;

 IF p_confirm IS DISTINCT FROM true OR p_reason IS NULL OR length(btrim(p_reason)) NOT BETWEEN 10 AND 2000
  OR p_evidence_reference IS NULL OR length(btrim(p_evidence_reference)) NOT BETWEEN 3 AND 500 THEN
  RAISE EXCEPTION 'Documented review confirmation required' USING ERRCODE='PA001';END IF;
 IF EXISTS(SELECT 1 FROM public.nlp n WHERE n.id=p_nlp_id AND
   (n.reviewed_by IS NOT NULL OR n.reviewed_at IS NOT NULL OR n.review_mapping IS NOT NULL
    OR nullif(btrim(n.relationship_reason),'') IS NOT NULL OR nullif(btrim(n.evidence_reference),'') IS NOT NULL)) THEN
  RAISE EXCEPTION 'Existing human review evidence requires preserved history' USING ERRCODE='PA002';END IF;
 v_pr_count:=jsonb_array_length(v_pr.items::jsonb);v_po_count:=jsonb_array_length(v_po.items::jsonb);
 IF v_pr_count<1 OR v_po_count<1 OR v_nlp.details::jsonb ? 'workflow_review_v3'
  OR v_nlp.result IS NULL OR v_nlp.result NOT IN ('Acceptable','Needs Review','Needs Recanvass','Reject')
  OR jsonb_typeof(p_mapping) IS DISTINCT FROM 'array' OR jsonb_array_length(p_mapping)<>v_pr_count
  OR jsonb_typeof(p_checks) IS DISTINCT FROM 'object'
  OR p_checks IS DISTINCT FROM v_nlp.details::jsonb->'technical_comparison'
  OR p_checks->>'version' IS DISTINCT FROM 'PR_PO_REVIEW_V1'
  OR p_checks->'automatic_approval' IS DISTINCT FROM 'false'::jsonb
  OR p_checks->'human_review_required' IS DISTINCT FROM 'true'::jsonb
  OR p_checks->>'technical_status' IS DISTINCT FROM v_nlp.technical_status
  OR v_nlp.technical_status IS NULL OR v_nlp.technical_status NOT IN ('MATCH','NEEDS_REVIEW')
  OR jsonb_typeof(p_checks->'rows') IS DISTINCT FROM 'array'
  OR jsonb_array_length(p_checks->'rows')<>v_pr_count
  OR jsonb_typeof(p_checks->'source_fields'->'PR') IS DISTINCT FROM 'array'
  OR jsonb_typeof(p_checks->'source_fields'->'PO') IS DISTINCT FROM 'array'
  OR jsonb_array_length(p_checks->'source_fields'->'PR')<>v_pr_count
  OR jsonb_array_length(p_checks->'source_fields'->'PO')<>v_po_count
  OR EXISTS(SELECT 1 FROM jsonb_array_elements(p_checks->'rows') WITH ORDINALITY row_entry(value,position)
     WHERE row_entry.value->>'pr_position' IS DISTINCT FROM row_entry.position::text
      OR row_entry.value->'po_position' IS DISTINCT FROM p_mapping->(row_entry.position::integer-1))
  OR EXISTS(SELECT 1 FROM jsonb_array_elements(p_mapping) mapping(value)
     WHERE mapping.value<>'null'::jsonb AND (jsonb_typeof(mapping.value)<>'number'
       OR mapping.value::text !~ '^[1-9][0-9]*$' OR mapping.value::text::numeric>v_po_count)) THEN
  RAISE EXCEPTION 'Saved source-bound review evidence changed' USING ERRCODE='PA001';END IF;
 IF EXISTS(SELECT 1 FROM psms_documents.pr_po_reviews proof WHERE proof.po_id=v_po.id) THEN
  RAISE EXCEPTION 'Official relationship already authorized' USING ERRCODE='PA002';END IF;
 SELECT encode(sha256(convert_to(jsonb_build_array(n.pr_id,n.po_id,n.result,n.confidence,
  n.details::jsonb-'workflow_review_v3',n.technical_status,n.model_version,n.pr_items_hash,n.po_items_hash)::text,'UTF8')),'hex') INTO v_nlp_hash FROM public.nlp n WHERE n.id=p_nlp_id;
 UPDATE public.nlp SET status='Reviewed',reviewed_by=v_actor.actor_id,reviewed_at=v_stamp,
  review_mapping=p_mapping,relationship_reason=btrim(p_reason),evidence_reference=btrim(p_evidence_reference),
  details=(details::jsonb||jsonb_build_object('workflow_review_v3',jsonb_build_object(
    'version',1,'actor_id',v_actor.actor_id,'reviewed_at',v_stamp,'mapping',p_mapping,'checks',p_checks,
    'reason',btrim(p_reason),'evidence_reference',btrim(p_evidence_reference),'verification_sha256',v_nlp_hash)))::text
  WHERE id=p_nlp_id AND status='For Review';
 IF NOT FOUND THEN RAISE EXCEPTION 'Review status changed' USING ERRCODE='PA002';END IF;
 INSERT INTO public.audit_trail(dt,"user",action,module,ref,details)
 VALUES(to_char(v_stamp AT TIME ZONE 'Asia/Manila','Mon DD, YYYY HH12:MI AM'),v_actor.actor_username,
  'Reviewed PR-PO Verification','NLP',v_nlp.no,
  'PR '||v_pr.no||'; PO '||v_po.no||'; technical '||v_nlp.technical_status||'; evidence: '||btrim(p_evidence_reference));
 -- Review creates neither an official relationship proof nor an IAR permission.
 RETURN QUERY SELECT p_nlp_id,v_po.id,'Reviewed'::text;
END $function$;
GRANT CREATE ON SCHEMA psms_aoq_api TO psms_aoq_approval_owner;
ALTER FUNCTION psms_aoq_api.mark_pr_po_reviewed_roles_v1(bigint,jsonb,jsonb,text,text,boolean) OWNER TO psms_aoq_approval_owner;
REVOKE CREATE ON SCHEMA psms_aoq_api FROM psms_aoq_approval_owner;
REVOKE ALL ON FUNCTION psms_aoq_api.mark_pr_po_reviewed_roles_v1(bigint,jsonb,jsonb,text,text,boolean) FROM PUBLIC,anon,authenticated,service_role,psms_vercel_backend;
GRANT EXECUTE ON FUNCTION psms_aoq_api.mark_pr_po_reviewed_roles_v1(bigint,jsonb,jsonb,text,text,boolean) TO psms_vercel_backend;

-- Final verification retains the documented policy and adds explicit per-account delegation.
GRANT SELECT ON psms_workflow.staff_permissions TO psms_aoq_approval_owner;
GRANT USAGE ON SCHEMA psms_workflow TO psms_aoq_approval_owner;
CREATE POLICY delegated_verification_read ON psms_workflow.staff_permissions
    FOR SELECT TO psms_aoq_approval_owner USING (permission='verification');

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
     OR NOT (v_role='Admin' OR (v_role='Staff' AND EXISTS (
         SELECT 1 FROM psms_workflow.staff_permissions p
         WHERE p.user_id=v_actor.actor_id AND p.permission='verification'))) THEN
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
     OR NOT (v_role='Admin' OR (v_role='Staff' AND EXISTS (
         SELECT 1 FROM psms_workflow.staff_permissions p
         WHERE p.user_id=v_actor.actor_id AND p.permission='verification'))) THEN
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
