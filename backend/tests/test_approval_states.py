from concurrent.futures import ThreadPoolExecutor
from contextlib import nullcontext
from pathlib import Path
import sqlite3
from tempfile import TemporaryDirectory
from threading import Barrier
from types import SimpleNamespace
import unittest
from unittest.mock import Mock

from flask import Flask, abort, flash, g, get_flashed_messages, request
from werkzeug.exceptions import Conflict, HTTPException

from route_fixture import load_handler


class ApprovalStateTests(unittest.TestCase):
    def setUp(self):
        self.app = Flask(__name__)
        self.app.secret_key = 'test'

    def handler(self, kind, read, update):
        namespace = dict(q=read, audited_update=update, require_authority=lambda permission: None,
                         require_review_confirmation=lambda *args: None, flash=flash,
                         revised_procurement=SimpleNamespace(enabled=lambda api: False),
                         redirect=lambda location: location, url_for=lambda endpoint, **kwargs: endpoint)
        return load_handler('app.py', kind + '_approve', namespace)

    def test_app_and_legacy_pr_reject_all_other_states(self):
        for kind in ('app', 'pr'):
            for state in ('Draft', 'Approved', 'Cancelled', 'Imported', None):
                with self.subTest(kind=kind, state=state), self.app.test_request_context(method='POST'):
                    update = Mock()
                    handler = self.handler(kind, Mock(return_value={'status': state}), update)
                    handler(1)
                    self.assertIn('marked For Review', get_flashed_messages()[0])
                    update.assert_not_called()

    def test_simultaneous_approvals_only_transition_once(self):
        with TemporaryDirectory() as directory:
            database = Path(directory) / 'approvals.db'
            for kind, table in (('app', 'app_plan'), ('pr', 'pr')):
                with self.subTest(kind=kind):
                    db = sqlite3.connect(database)
                    db.execute(f'create table {table}(id, no, status, items)')
                    db.execute(f"insert into {table} values(1,'document-1','For Review','[]')")
                    db.commit()
                    db.close()
                    barrier = Barrier(2)

                    def approve():
                        connection = sqlite3.connect(database)
                        connection.row_factory = sqlite3.Row

                        def read(sql, params, one):
                            row = dict(connection.execute(sql, params).fetchone())
                            barrier.wait(timeout=5)
                            return row

                        def update(sql, params, *audit):
                            changed = connection.execute(sql, params).rowcount
                            connection.commit()
                            return changed

                        try:
                            with self.app.test_request_context(method='POST'):
                                self.handler(kind, read, update)(1)
                                return get_flashed_messages()[0]
                        finally:
                            connection.close()

                    with ThreadPoolExecutor(max_workers=2) as workers:
                        messages = list(workers.map(lambda _: approve(), range(2)))
                    self.assertEqual(sum('changed during approval' in message for message in messages), 1)
                    self.assertEqual(sum('approved' in message for message in messages), 1)

    def test_revised_rpc_rejects_nonreviewable_state_under_row_lock(self):
        for state in ('Draft', 'Approved', 'Cancelled', 'Imported', 'For Review'):
            with self.subTest(state=state), self.app.test_request_context(method='POST'):
                connection = Mock()
                connection.execute.side_effect = [
                    None, Mock(fetchone=Mock(return_value={'status': state})),
                    Mock(fetchone=Mock(return_value={'pr_id': 1, 'new_status': 'Approved'})),
                ]
                api = {'durable_ocr': SimpleNamespace(transaction=lambda *a, **k: nullcontext((connection, 1)))}
                rpc = load_handler('revised_procurement_v1.py', 'rpc', dict(
                    request=request, g=g, abort=abort, HTTPException=HTTPException,
                    RPC={'approve_pr_v1': ('bigint', 'boolean')}, REVIEW_STAGE_RPC=(),
                    enabled=lambda api: True, api_schema=lambda: 'psms_aoq_api'))
                if state == 'For Review':
                    self.assertEqual(rpc(api, 'approve_pr_v1', (1, True))['new_status'], 'Approved')
                    self.assertEqual(connection.execute.call_count, 3)
                else:
                    with self.assertRaises(Conflict):
                        rpc(api, 'approve_pr_v1', (1, True))
                    self.assertEqual(connection.execute.call_count, 2)
                self.assertIn('for update', connection.execute.call_args_list[1].args[0])
