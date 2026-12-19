import os
import sqlite3
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest

from flask import Flask, Response, abort, send_from_directory, session
from werkzeug.utils import secure_filename

from route_fixture import load_handler


class AoQOriginalAccessTests(unittest.TestCase):
    def setUp(self):
        db = sqlite3.connect(':memory:')
        self.addCleanup(db.close)
        db.row_factory = sqlite3.Row
        db.executescript("""
            attach database ':memory:' as psms_documents;
            create table psms_documents.sources(id, owner_id, kind, extension, content);
            create table psms_documents.aoq_drafts(source_id, owner_id, official_aoq_id, status);
            create table aoq(id, ocr_filename, stored_filename);
            insert into psms_documents.sources values(11,1,'aoq','.pdf','%PDF fixture');
            insert into psms_documents.aoq_drafts values(11,1,101,'CONFIRMED');
            insert into psms_documents.aoq_drafts values(11,2,103,'CONFIRMED');
            insert into aoq values(102,'../unsafe name.pdf','legacy.pdf');
        """)
        db.execute("update psms_documents.sources set content=cast(content as blob)")
        directory = self.enterContext(TemporaryDirectory())
        (Path(directory) / 'legacy.pdf').write_bytes(b'%PDF legacy fixture')
        app = Flask(__name__)
        app.secret_key = 'test'
        namespace = dict(q=lambda sql, params, one: db.execute(sql, params).fetchone(),
                         is_admin=lambda: session['role'] == 'Admin',
                         _uid=lambda: session['user_id'], Response=Response, abort=abort,
                         os=os, secure_filename=secure_filename, send_from_directory=send_from_directory,
                         AOQ_UPLOAD_DIR=directory)
        source = load_handler('durable_ocr_v0_1_0.py', 'aoq_source', namespace)
        namespace['durable_ocr'] = SimpleNamespace(aoq_source=source)
        app.add_url_rule('/aoq/<int:id>/source', view_func=load_handler('app.py', 'aoq_source_file', namespace))
        self.client = app.test_client()

    def fetch(self, document, uid, role):
        with self.client.session_transaction() as cookie:
            cookie.update(user_id=uid, role=role)
        response = self.client.get(f'/aoq/{document}/source')
        self.addCleanup(response.close)
        return response

    def test_only_uploader_and_admin_can_download_durable_original(self):
        for uid, role, allowed in ((1, 'Staff', True), (2, 'Staff', False),
                                   (3, 'Inspector', False), (4, 'Admin', True)):
            with self.subTest(role=role, uid=uid):
                response = self.fetch(101, uid, role)
                if allowed:
                    self.assertEqual(response.status_code, 200)
                    self.assertTrue(response.headers['Content-Disposition'].startswith('attachment;'))
                else:
                    missing = self.fetch(999, uid, role)
                    self.assertEqual((response.status_code, response.data), (404, missing.data))

    def test_mismatched_source_and_draft_is_not_downloadable(self):
        self.assertEqual(self.fetch(103, 4, 'Admin').status_code, 404)

    def test_legacy_without_owner_requires_admin_and_uses_attachment(self):
        for uid, role in ((1, 'Staff'), (2, 'Staff'), (3, 'Inspector')):
            response = self.fetch(102, uid, role)
            self.assertEqual((response.status_code, response.data), (404, self.fetch(999, uid, role).data))
        response = self.fetch(102, 4, 'Admin')
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.headers['Content-Disposition'], 'attachment; filename=unsafe_name.pdf')
        self.assertEqual(response.headers['X-Content-Type-Options'], 'nosniff')
