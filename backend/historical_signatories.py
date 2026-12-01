"""Read retained signatory archives and handle missing historical identities."""
from flask import abort, redirect, render_template, url_for, Response
from werkzeug.exceptions import Conflict
import signatory_management_v0_1_0 as signatories


class LegacyHistoryUnavailable(Conflict):
    def __init__(self,kind,row):
        super().__init__('Historical signatory snapshot is unavailable. Consult the archived official record; no current identity or signature was substituted.')
        self.kind=kind;self.document_no=row.get('no','');self.document_id=row['id']


def register(app,factory):
    @app.errorhandler(signatories.Invalid)
    def invalid(error):
        return Response(str(error),status=400,mimetype='text/plain')

    @app.errorhandler(LegacyHistoryUnavailable)
    def unresolved(error):
        return render_template('legacy_signatory_unresolved.html',error=error,title='Historical identity unresolved'),409

    @app.get('/admin/signatories/legacy')
    def historical_evidence():
        return redirect(url_for('signatories.index'))

    @app.get('/admin/signatories/legacy/<uuid:evidence_id>/archive')
    def historical_archive(evidence_id):
        con=factory()
        try:
            con.execute('SET TRANSACTION READ ONLY')
            row=con.execute('select original_pdf from psms_signatories.legacy_evidence where id=?',(evidence_id,)).fetchone()
            if not row:abort(404)
            response=Response(bytes(row['original_pdf']),mimetype='application/octet-stream')
            response.headers['Content-Disposition']='attachment; filename="retained-archived-original.pdf"'
            response.headers['Content-Security-Policy']="default-src 'none'; sandbox"
            return response
        finally:con.rollback();con.close()
