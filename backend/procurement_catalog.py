"""Procurement catalog and confirmed references for independent quotations."""
from datetime import date
from hashlib import sha256
import json
import re
import unicodedata

from flask import abort, flash, redirect, render_template, request, session, url_for
from psycopg.errors import CheckViolation, UniqueViolation
import revised_workflow_preview

from procurement_item_contract import decimal_number, normalized_unit


def enabled(query):
    return query(
        "select to_regclass('psms_catalog.aoq_references') is not null as ready"
    )['ready']


def key(text):
    return ' '.join(unicodedata.normalize('NFKC', str(text or '')).casefold().split())


def item_specification(item):
    description = str(item.get('Description / Specification') or '')
    interpretation = item.get('_Item Interpretation') or {}
    quantity_text = (interpretation.get('evidence') or {}).get('quantity_unit', '') if isinstance(interpretation, dict) else ''
    if quantity_text:
        description = ' '.join(description.split()).replace(quantity_text, '', 1).strip(' ,;–—-')
    return description


def item_identity(item):
    name = key(item.get('Item Name'))
    unit = key(normalized_unit(item.get('Unit')))
    if not name or not unit:
        return ''
    identity = json.dumps([name, unit, key(item_specification(item))], ensure_ascii=False, separators=(',', ':'))
    return sha256(identity.encode('utf-8')).hexdigest()


def budget_code(value):
    value = str(value or '').strip()
    if len(value) > 80 or any(unicodedata.category(char).startswith('C') for char in value):
        raise ValueError('Enter a valid budget code of at most 80 characters.')
    return value


def candidate(query, item):
    identity = item_identity(item)
    if not identity:
        return None
    return query(
        'select id, item_name, description, unit, reference_unit_cost from psms_catalog.items where identity_key=?',
        (identity,),
    )


def confirm_item(con, item, reuse):
    def lookup(sql, params=()):
        return con.execute(sql, params).fetchone()

    identity = item_identity(item)
    if not identity:
        abort(422, description='Confirm the item name and unit before adding it to the catalog.')
    name = str(item['Item Name']).strip()
    unit = normalized_unit(item['Unit'])
    if len(name) > 500 or len(unit) > 80:
        abort(422, description='The item name or unit exceeds the catalog limit.')
    match = candidate(lookup, item)
    if match:
        if str(match['id']) != reuse:
            abort(409, description='A matching item already exists. Reopen the review and confirm reuse of the existing item.')
        return match['id']
    if reuse:
        abort(409, description='The selected catalog item no longer matches. Reopen the review.')
    description = item_specification(item)
    cost = decimal_number(item.get('Estimated Unit Cost'), money=True)
    result = lookup(
        '''insert into psms_catalog.items(identity_key,item_name,description,unit,reference_unit_cost)
           values(?,?,?,?,?) on conflict(identity_key) do nothing returning id''',
        (identity, name, description, unit, cost),
    )
    if not result:
        abort(409, description='Another reviewer registered this item. Reopen the review and confirm reuse.')
    return result['id']


def supplier_directory(api):
    if not enabled(lambda sql: api['q'](sql, one=True)):
        abort(503, description='The supplier directory migration has not been installed.')
    admin = api['is_admin']()
    if request.method == 'POST':
        if not admin or revised_workflow_preview.active():
            abort(403)
        name = request.form.get('name', '').strip()
        contact = request.form.get('contact', '').strip()
        try:
            accredited = date.fromisoformat(request.form.get('accredited_since', ''))
        except ValueError:
            abort(422, description='Enter a valid accreditation date.')
        supplier_id = request.form.get('supplier_id', '')
        if not 1 <= len(contact) <= 500 or (not supplier_id and not 1 <= len(name) <= 200):
            abort(422, description='Enter the supplier name and contact details within the form limits.')
        try:
            with api['conn']() as con:
                if supplier_id:
                    row = con.execute(
                        'update psms_catalog.suppliers set contact=?, accredited_since=? where id=? returning id',
                        (contact, accredited, identifier(supplier_id)),
                    ).fetchone()
                    if not row:
                        abort(404)
                else:
                    row = con.execute(
                        'insert into psms_catalog.suppliers(name,name_key,contact,accredited_since) values(?,?,?,?) returning id',
                        (name, key(name), contact, accredited),
                    ).fetchone()
                api['log']('Saved supplier', 'AOQ', str(row['id']), 'Updated supplier directory', connection=con)
                con.commit()
        except UniqueViolation:
            abort(409, description='A supplier with this name already exists.')
        flash('Supplier saved.')
        return redirect(url_for('supplier_directory'))
    search = request.args.get('q', '').strip()[:200]
    suppliers = api['q'](
        '''select id,name,contact,accredited_since from psms_catalog.suppliers
           where strpos(name_key,?)>0 or ?='' order by name_key limit 100''',
        (key(search), search),
    )
    return render_template('supplier_directory.html', active='suppliers', title='Supplier Directory',
                           suppliers=suppliers, admin=admin, search=search)


def item_catalog(api):
    if not enabled(lambda sql: api['q'](sql, one=True)):
        abort(503, description='The item catalog migration has not been installed.')
    search = request.args.get('q', '').strip()[:200]
    rows = api['q'](
        '''select id,item_name,description,unit,reference_unit_cost from psms_catalog.items
           where strpos(lower(item_name),?)>0 or ?=''
           order by item_name,id limit 100''',
        (search.lower(), search),
    )
    return render_template('item_catalog.html', active='ppmp', title='Item Catalog', items=rows, search=search)


def identifier(value):
    if not re.fullmatch(r'[1-9][0-9]{0,17}', str(value or '')):
        abort(400, description='Select a valid reference.')
    return int(value)


def quotation_reference(api, aoq_id, items):
    if not aoq_id or not enabled(lambda sql: api['q'](sql, one=True)):
        return None
    row = api['q'](
        '''select r.allocations, pr.no as pr_no, s.name as supplier_name,
                  s.contact, s.accredited_since
           from psms_catalog.aoq_references r
           left join public.pr on pr.id=r.pr_id
           left join psms_catalog.suppliers s on s.id=r.supplier_id where r.aoq_id=?''',
        (aoq_id,), one=True,
    )
    if row and row['allocations']:
        allocation = row['allocations']
        if len(allocation) != len(items):
            row['allocations'] = []
        else:
            row['allocations'] = [
                {**saved, 'quotation_item': line.get('item') or line.get('Item Name', '')}
                for saved, line in zip(allocation, items)
            ]
    return row


def quotation_budget_request(query, aoq_id):
    if not enabled(query):
        return None
    row = query('select pr_id from psms_catalog.aoq_references where aoq_id=?', (aoq_id,))
    return row['pr_id'] if row else None


def save_quotation_reference(api, aoq_id):
    from psycopg.types.json import Jsonb
    if not enabled(lambda sql: api['q'](sql, one=True)):
        abort(503, description='The procurement references migration has not been installed.')
    if not api['can_authorize']('aoq') or revised_workflow_preview.active():
        abort(403)
    quote = api['q']('select id,no,status,winner,winning_offer from public.aoq where id=?', (aoq_id,), one=True)
    if not quote:
        abort(404)
    if quote['status'] != 'For Review':
        abort(409, description='Link quotation references before AOQ approval.')
    items = api['parse_items'](quote['winning_offer'])
    if not items:
        abort(422, description='The quotation has no saved items.')
    if quotation_reference(api, aoq_id, items):
        abort(409, description='These quotation references were already confirmed.')
    fields = request.form if request.method == 'POST' else request.args
    pr_id = fields.get('pr_id', '')
    pr = None
    if pr_id:
        pr = api['q']("select id,no,items from public.pr where id=? and status='Approved'",
                      (identifier(pr_id),), one=True)
        if not pr:
            abort(422, description='Choose an approved purchase request.')
    lines = api['parse_items'](pr['items']) if pr else []
    supplier = api['q']('select id,name from psms_catalog.suppliers where name_key=?',
                        (key(quote['winner']),), one=True)
    if request.method == 'POST':
        if request.form.get('confirm') != 'yes':
            abort(400, description='Confirm the source references before saving.')
        selected_supplier = supplier if request.form.get('link_supplier') == 'yes' else None
        allocations = []
        if pr:
            if len(lines) < len(items):
                abort(422, description='The request has too few lines for this quotation.')
            indices = [identifier(request.form.get(f'line_{index}') or '') - 1 for index in range(len(items))]
            if len(set(indices)) != len(indices) or max(indices) >= len(lines):
                abort(422, description='Select a distinct approved request line for each quoted item.')
            for index in indices:
                source = lines[index]
                try:
                    code = budget_code(source.get('Budget Code'))
                except ValueError as error:
                    abort(422, description=str(error))
                if not code:
                    abort(422, description='Each selected request line must have a recorded budget code.')
                allocations.append({'pr_line': index + 1, 'budget_code': code})
        if not pr and not selected_supplier:
            abort(422, description='Choose an approved request or link the registered supplier.')
        try:
            with api['conn']() as con:
                con.execute(
                    'insert into psms_catalog.aoq_references(aoq_id,pr_id,supplier_id,allocations,recorded_by) values(?,?,?,?,?)',
                    (aoq_id, pr['id'] if pr else None, selected_supplier['id'] if selected_supplier else None,
                     Jsonb(allocations), session['user_id']),
                )
                api['log']('Confirmed quotation references', 'AOQ', quote['no'],
                           'Linked approved request budget codes and/or registered supplier', connection=con)
                con.commit()
        except (UniqueViolation, CheckViolation):
            abort(409, description='The quotation status or references changed. Reopen the quotation.')
        flash('Quotation references confirmed.')
        return redirect(url_for('aoq', aoq_id=aoq_id))
    requests = api['q']("select id,no from public.pr where status='Approved' order by id desc limit 100")
    return render_template('quotation_references.html', active='aoq', title='Quotation References',
                           quote=quote, items=items, requests=requests, pr=pr, lines=lines, supplier=supplier)
