"""Archive signed PPMP evidence outside the item-intake workflow."""
from hashlib import sha256
from io import BytesIO
from pathlib import Path
import time

from flask import abort, flash, redirect, render_template, request, send_file, session, url_for
from psycopg.errors import UniqueViolation
from psycopg.types.json import Jsonb

import document_processing
import revised_workflow_preview
from private_document_uploads import extraction_path, validate


def ready(query):
    return query(
        "select to_regclass('psms_documents.signed_ppmp_scans') is not null as ready", one=True
    )['ready']


def access(api):
    if not ready(api['q']):
        abort(503, description='The signed PPMP archive migration is required.')
    return (session['user_id'], api['is_admin'](), api['current_role']() == 'Inspector')


def can_edit(api):
    return api['current_role']() in ('Admin', 'Staff') and not revised_workflow_preview.active()


def archive(api):
    uid, admin, inspector = access(api)
    q = api['q']
    if request.method == 'POST':
        if not can_edit(api):
            abort(403)
        if request.form.get('signed_confirmation') != 'yes':
            abort(422, description='Confirm that the original PPMP was signed before scanning.')
        name, extension, content = validate(request.files.get('signed_file'))
        if extension not in {'.pdf', '.png', '.jpg', '.jpeg'}:
            abort(422, description='Choose a PDF, PNG or JPEG scan.')
        digest = sha256(content).hexdigest()
        previous = q('select id from psms_documents.signed_ppmp_scans where owner_id=? and sha256=?',
                     (uid, digest), one=True)
        if previous:
            flash('This original is already saved.')
            return redirect(url_for('signed_ppmp_detail', id=previous['id']))
        evidence = read_scan(api, content, extension)
        with document_processing.transaction(api) as (con, uid):
            actor = con.execute('select role from public.users where id=?', (uid,)).fetchone()
            if not actor or actor['role'] not in ('Admin', 'Staff'):
                abort(403)
            row = con.execute(
                '''insert into psms_documents.signed_ppmp_scans
                   (owner_id,filename,extension,sha256,content,extraction)
                   values(?,?,?,?,?,?) on conflict(owner_id,sha256) do nothing returning id''',
                (uid, name, extension, digest, content, Jsonb(evidence)),
            ).fetchone()
            if row:
                api['log']('Archived signed scan', 'PPMP', str(row['id']), 'Signed PPMP original saved', connection=con)
            else:
                row = con.execute(
                    'select id from psms_documents.signed_ppmp_scans where owner_id=? and sha256=?',
                    (uid, digest),
                ).fetchone()
        flash('Signed PPMP saved. Compare the OCR reading with the original.')
        return redirect(url_for('signed_ppmp_detail', id=row['id']))
    ppmp_no = request.args.get('ppmp_no', '').strip()[:120]
    rows = q(
        '''select s.id,s.filename,p.no as ppmp_no
           from psms_documents.signed_ppmp_scans s left join public.ppmp p on p.id=s.ppmp_id
           where (s.owner_id=? or ? or (? and s.ppmp_id is not null)) and (?='' or p.no=?)
           order by s.id desc limit 100''',
        (uid, admin, inspector, ppmp_no, ppmp_no),
    )
    return render_template('signed_ppmp.html', active='ppmp', title='Signed PPMP Archive',
                           rows=rows, ppmp_no=ppmp_no, can_edit=can_edit(api))


def detail(api, identifier):
    uid, admin, inspector = access(api)
    row = api['q'](
        '''select s.id,s.filename,s.owner_id,s.ppmp_id,s.extraction,p.no as ppmp_no
           from psms_documents.signed_ppmp_scans s left join public.ppmp p on p.id=s.ppmp_id
           where s.id=? and (s.owner_id=? or ? or (? and s.ppmp_id is not null))''',
        (identifier, uid, admin, inspector), one=True,
    )
    if not row:
        abort(404)
    editable = can_edit(api) and (admin or uid == row['owner_id']) and row['ppmp_id'] is None
    if request.method == 'POST':
        if not editable:
            abort(403)
        if request.form.get('matching_confirmation') != 'yes':
            abort(422, description='Confirm that the original and the selected PPMP match.')
        reference = request.form.get('ppmp_no', '').strip()
        target = api['q']('select id,no from public.ppmp where no=?', (reference,), one=True)
        if not target:
            abort(422, description='Enter the number of an existing PPMP record.')
        try:
            with document_processing.transaction(api) as (con, uid):
                actor = con.execute('select role from public.users where id=?', (uid,)).fetchone()
                if not actor or actor['role'] not in ('Admin', 'Staff'):
                    abort(403)
                changed = con.execute(
                    '''update psms_documents.signed_ppmp_scans set ppmp_id=?
                       where id=? and ppmp_id is null and (owner_id=? or ?)''',
                    (target['id'], identifier, uid, actor['role'] == 'Admin'),
                )
                if changed.rowcount != 1:
                    abort(409, description='This signed original was already attached.')
                api['log']('Attached signed scan', 'PPMP', target['no'], 'Linked signed PPMP original', connection=con)
        except UniqueViolation:
            abort(409, description='This signed file is already attached to the selected PPMP.')
        flash('Signed original attached to '+target['no']+'.')
        return redirect(url_for('signed_ppmp_detail', id=identifier))
    return render_template('signed_ppmp.html', active='ppmp', title='Signed PPMP Scan',
                           scan=row, can_edit=editable)


def original(api, identifier):
    uid, admin, inspector = access(api)
    row = api['q'](
        '''select filename,content,sha256 from psms_documents.signed_ppmp_scans
           where id=? and (owner_id=? or ? or (? and ppmp_id is not null))''',
        (identifier, uid, admin, inspector), one=True,
    )
    if not row:
        abort(404)
    content = bytes(row['content'])
    if sha256(content).hexdigest() != row['sha256']:
        abort(409, description='The original failed its integrity check.')
    response = send_file(BytesIO(content), as_attachment=True, download_name=row['filename'])
    response.headers.update({'Cache-Control': 'private, no-store', 'X-Content-Type-Options': 'nosniff',
                             'Content-Security-Policy': "sandbox; default-src 'none'"})
    return response


def pdf_photo(path):
    import fitz

    with fitz.open(path) as pdf:
        if len(pdf) != 1 or pdf[0].rect.width <= pdf[0].rect.height:
            return None
        page = pdf[0]
        photo = Path(path).with_suffix('.png')
        scale = 1200 / page.rect.width
        images = page.get_images()
        if len(images) == 1 and not page.rotation:
            xref, mask, width, height, *_ = images[0]
            placement = page.get_image_rects(xref, transform=True)
            if len(placement) == 1 and width * height <= 4_000_000:
                bounds, matrix = placement[0]
                if ((bounds & page.rect).get_area() >= page.rect.get_area() * .98
                        and matrix.a > 0 and matrix.d > 0 and matrix.b == matrix.c == 0):
                    if not mask:
                        photo.write_bytes(pdf.extract_image(xref)['image'])
                        return str(photo)
                    scale = width / page.rect.width
        page.get_pixmap(matrix=fitz.Matrix(scale, scale), alpha=False).save(str(photo))
        return str(photo)


def read_scan(api, content, extension):
    from ppmp_intake import photographed_ppmp_items

    metadata, items = {}, []
    with extraction_path(content, extension) as path:
        try:
            photo = pdf_photo(path) if extension == '.pdf' else path
            if photo:
                items = photographed_ppmp_items(photo, time.perf_counter() + 65, scan_metadata=metadata)
        except (OSError, RuntimeError, TimeoutError, ValueError):
            pass
        if items:
            return {
                'raw_text': '\n'.join(row['field_confidence']['_source_evidence']['text'] for row in items)[:30000],
                'items': [row['fields'] for row in items[:200]],
                'metadata': metadata,
                'warning': 'Compare the item names and quantities with the original. Check the project budget in the original funding column.',
            }
        try:
            document = api['extract_aoq_document'](path)
        except (OSError, RuntimeError, TimeoutError, ValueError):
            return {'warning': 'OCR could not read this original. Download the file for manual review.'}
        return {'raw_text': str(document.get('raw_text') or '')[:30000], 'metadata': metadata}
