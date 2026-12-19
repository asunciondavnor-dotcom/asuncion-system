import sqlite3
import unittest

from flask import Flask, flash, get_flashed_messages, request, session

from route_fixture import load_handler


class PpmpApprovalTests(unittest.TestCase):
    def setUp(self):
        self.app = Flask(__name__)
        self.app.secret_key = 'test'
        self.db = sqlite3.connect(':memory:')
        self.addCleanup(self.db.close)
        self.db.row_factory = sqlite3.Row
        self.db.executescript("""
            create table ppmp(id, no, status, items, reviewed_by, reviewed_at, approved_by, approved_at);
            insert into ppmp values(1,'PPMP-1','Draft','[]',null,null,null,null);
        """)
        self.audit = []
        self.namespace = dict(session=session, request=request, flash=flash,
                              q=lambda sql, args, one: self.row(),
                              audited_update=self.update, now=lambda: 'test-time',
                              parse_items=lambda value: [{'item': 'paper'}], planning_item_errors=lambda *a, **k: [],
                              require_review_confirmation=lambda *a: None, require_authority=lambda permission: None,
                              url_for=lambda endpoint, **kwargs: endpoint, redirect=lambda location: location)
        for name in ('ppmp_approval_block', 'ppmp_mark_reviewed', 'ppmp_approve', 'ppmp_update_saved_items'):
            load_handler('app.py', name, self.namespace)

    def row(self):
        return dict(self.db.execute('select * from ppmp').fetchone())

    def update(self, sql, params, action, *args):
        rowcount = self.db.execute(sql, params).rowcount
        if rowcount == 1:
            self.audit.append(action)
        return rowcount

    def act(self, name, uid, username, role='Staff'):
        with self.app.test_request_context(method='POST', data={'reviewed_by': 'Untrusted'}):
            session.update(user_id=uid, username=username, role=role)
            self.namespace[name](1)
            return get_flashed_messages()

    def test_admin_cannot_approve_own_review(self):
        self.act('ppmp_mark_reviewed', 1, 'AdminUser', 'Admin')
        self.assertEqual(self.row()['reviewed_by'], 'AdminUser')
        messages = self.act('ppmp_approve', 1, 'AdminUser', 'Admin')
        self.assertIn('A different Staff or Admin account must approve this PPMP.', messages)
        self.assertEqual(self.row()['status'], 'Reviewed')

    def test_different_user_can_approve(self):
        self.act('ppmp_mark_reviewed', 1, 'Reviewer')
        self.act('ppmp_approve', 2, 'Approver')
        self.assertEqual(self.row()['approved_by'], 'Approver')
        self.assertEqual(self.row()['status'], 'Approved')

    def test_edit_resets_reviewer_and_next_reviewer_controls_approval(self):
        self.act('ppmp_mark_reviewed', 1, 'FirstReviewer')
        dependencies = dict(ppmp_has_downstream_app=lambda id: False,
                            procurement_catalog=type('Catalog', (), {'item_identity': staticmethod(lambda item: None)}),
                            normalize_excel_row=lambda item, category: item, items_total=lambda items: 0,
                            json=__import__('json'))
        self.db.execute('alter table ppmp add column type')
        self.db.execute('alter table ppmp add column total')
        self.db.execute('create table app_plan(ppmp_id)')
        self.namespace.update(dependencies)
        self.act('ppmp_update_saved_items', 1, 'FirstReviewer')
        self.assertIsNone(self.row()['reviewed_by'])
        self.assertEqual(self.row()['status'], 'Draft')
        self.act('ppmp_mark_reviewed', 2, 'SecondReviewer')
        self.act('ppmp_approve', 2, 'SecondReviewer')
        self.assertEqual(self.row()['status'], 'Reviewed')
        self.act('ppmp_approve', 1, 'FirstReviewer')
        self.assertEqual(self.row()['status'], 'Approved')

    def test_stable_account_id_prevents_self_approval_after_username_change(self):
        self.db.execute('alter table ppmp add column reviewed_by_user_id')
        self.db.execute("update ppmp set status='Reviewed', reviewed_by='OldName', reviewed_by_user_id=1")
        self.act('ppmp_approve', 1, 'NewName')
        self.assertEqual(self.row()['status'], 'Reviewed')
