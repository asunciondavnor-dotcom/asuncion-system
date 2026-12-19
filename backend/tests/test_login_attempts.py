import ast
import datetime
import os
from pathlib import Path
import unittest
from unittest.mock import Mock, patch

from flask import Flask, Response, flash, get_flashed_messages, request, session
from werkzeug.security import generate_password_hash

import login_attempts
import server_sessions_v0_1_0 as server_sessions


class CounterDatabase:
    def __init__(self):
        self.rows = {}
        self.now = 0
        self.audit = []

    def __enter__(self):
        return self

    def __exit__(self, *args):
        return False

    def commit(self):
        pass

    def execute(self, sql, params=()):
        if sql.startswith('insert into psms_accounts.login_limits'):
            self.rows.setdefault(params[0], [0, self.now])
        elif sql.startswith('select failures'):
            count, expires = self.rows[params[0]]
            return Mock(fetchone=Mock(return_value={'failures': count, 'expired': expires <= self.now}))
        elif 'set failures=0' in sql:
            self.rows[params[0]] = [0, self.now]
        elif 'set failures=?' in sql:
            count, extend, key = params
            self.rows[key] = [count, self.now + 900 if extend else self.rows[key][1]]
        elif 'insert into public.audit_trail' in sql:
            self.audit.append(params)


class LoginAttemptsTests(unittest.TestCase):
    def setUp(self):
        self.db = CounterDatabase()

    def attempt(self, username='Someone', mode='production'):
        return login_attempts.attempt(lambda: self.db, username, '127.0.0.1', mode)

    def test_case_insensitive_lockout_and_expiry(self):
        for failure in range(1, 6):
            with self.attempt() as attempt:
                self.assertFalse(attempt.blocked)
                self.assertEqual(attempt.fail(), failure == 5)
        with self.attempt('SOMEONE') as attempt:
            self.assertTrue(attempt.blocked)
        self.assertEqual(self.db.audit[-1][1], 'Sign-in locked')
        self.db.now = 900
        with self.attempt() as attempt:
            self.assertFalse(attempt.blocked)

    def test_success_resets_username_counter_only(self):
        with self.attempt(mode='local') as attempt:
            attempt.fail()
        with self.attempt(mode='local') as attempt:
            attempt.succeed()
        self.assertEqual(sorted(row[0] for row in self.db.rows.values()), [0, 1])

    def test_local_ip_budget_and_cloud_proxy_ignored(self):
        for i in range(50):
            with self.attempt(str(i), 'local') as attempt:
                attempt.fail()
        with self.attempt('other', 'local') as attempt:
            self.assertTrue(attempt.blocked)
        with self.attempt('other') as attempt:
            self.assertFalse(attempt.blocked)

    def test_unknown_and_scrypt_account_both_verify_one_hash(self):
        for stored in (None, 'scrypt:example'):
            with patch.object(login_attempts, 'check_password_hash', return_value=False) as verify:
                self.assertFalse(login_attempts.verify_password(stored, 'test'))
                verify.assert_called_once_with(stored or login_attempts.DUMMY_HASH, 'test')

    def test_login_messages_and_legacy_upgrade(self):
        source = Path(__file__).resolve().parents[1] / 'app.py'
        tree = ast.parse(source.read_text(encoding='utf-8'))
        login = next(node for node in tree.body if isinstance(node, ast.FunctionDef) and node.name == 'login')
        login.decorator_list = []
        app = Flask(__name__)
        app.secret_key = 'unit-test'
        app.config['PSMS_ENV'] = 'test'
        legacy = generate_password_hash('unit-test-password', method='pbkdf2:sha256:1')
        user = dict(id=1, username='Staff', status='Active', role='Staff', password=legacy)
        issue = Mock(return_value=(user, 'opaque-test-session'))
        account_otp = Mock()
        account_otp.verified_temporary_ticket.return_value = None
        conn = Mock()
        attempt = Mock(blocked=False, con=conn)
        from contextlib import nullcontext
        limiter = Mock(attempt=lambda *args: nullcontext(attempt))
        limiter.verify_password = login_attempts.verify_password
        limiter.FAILURE_MESSAGE = login_attempts.FAILURE_MESSAGE
        limiter.LOCKOUT_MESSAGE = login_attempts.LOCKOUT_MESSAGE
        namespace = dict(app=app, request=request, session=session, Response=Response, flash=flash,
                         render_template=lambda *args, **kwargs: get_flashed_messages(),
                         login_attempts=limiter, conn=Mock(), account_otp=account_otp,
                         server_sessions=server_sessions, generate_password_hash=generate_password_hash,
                         exec_db=Mock(), now=datetime.datetime.now, home_endpoint=lambda: 'home',
                         url_for=lambda endpoint: '/home', redirect=lambda location: location)
        exec(compile(ast.Module(body=[login], type_ignores=[]), str(source), 'exec'), namespace)
        with patch.object(server_sessions, 'issue', issue):
            for row in (None, user):
                for blocked, reaches_limit in ((False, False), (False, True), (True, False)):
                    attempt.blocked = blocked
                    attempt.fail.return_value = reaches_limit
                    conn.execute.return_value.fetchone.return_value = row
                    with app.test_request_context('/login', method='POST', data={'username': 'Staff', 'password': 'wrong'}):
                        message = login_attempts.LOCKOUT_MESSAGE if blocked or reaches_limit else login_attempts.FAILURE_MESSAGE
                        self.assertEqual(namespace['login'](), [message])
            attempt.blocked = False
            conn.execute.return_value.fetchone.return_value = user
            with app.test_request_context('/login', method='POST', data={'username': 'Staff', 'password': 'unit-test-password'}):
                self.assertEqual(namespace['login'](), '/home')
                self.assertTrue(issue.call_args.kwargs['upgraded_hash'].startswith('scrypt:'))
                attempt.succeed.assert_called_once()


class LoginSessionGateTests(unittest.TestCase):
    def setUp(self):
        self.con = Mock()
        self.legacy = generate_password_hash('unit-test-password', method='pbkdf2:sha256:1')
        self.upgraded = generate_password_hash('unit-test-password', method='scrypt')
        self.account = dict(id=1, username='Staff', status='Active', role='Staff', password=self.legacy)
        self.enterContext(patch.dict(os.environ, {'PSMS_SESSION_ISSUANCE_KEY': '0' * 64}))

    def receipts(self, *rows):
        self.con.execute.side_effect = [Mock(fetchone=Mock(return_value=row)) for row in rows]

    def test_legacy_rehash_uses_gate_and_only_returns_replacement_token(self):
        self.receipts({'ready': True}, self.account, None, {'changed': True},
                      {'password': self.upgraded}, {'pending': False}, None)
        factory = Mock()
        _, token = server_sessions.issue(factory, 1, self.legacy, 60,
                                         upgraded_hash=self.upgraded, connection=self.con)
        initial, change, verify_password, verify_revocation, replacement = self.con.execute.call_args_list[2:]
        self.assertIn('psms_session_gate.issue', initial.args[0])
        self.assertIn('psms_session_gate.change_password', change.args[0])
        self.assertEqual(change.args[1], (1, initial.args[1][1], 1, self.legacy, self.upgraded))
        self.assertEqual(verify_password.args[1], (1,))
        self.assertIn('psms_session_gate.employee_sessions_pending', verify_revocation.args[0])
        self.assertIn('psms_session_gate.issue', replacement.args[0])
        self.assertNotEqual(initial.args[1][1], replacement.args[1][1])
        self.assertEqual(server_sessions.token_hash(token), replacement.args[1][1])
        factory.assert_not_called()
        self.con.commit.assert_not_called()

    def test_gate_failure_never_commits_or_issues_replacement(self):
        for gate_rows in (({'changed': False},),
                          ({'changed': True}, {'password': self.upgraded}, {'pending': True})):
            with self.subTest(gate_rows=gate_rows):
                self.con.reset_mock()
                self.receipts({'ready': True}, self.account, None, *gate_rows)
                with self.assertRaises(server_sessions.Unavailable):
                    server_sessions.issue(lambda: self.con, 1, self.legacy, 60, upgraded_hash=self.upgraded)
                self.assertEqual(sum(
                    'psms_session_gate.issue' in call.args[0] for call in self.con.execute.call_args_list
                ), 1)
                self.con.commit.assert_not_called()
                self.con.rollback.assert_called_once()
                self.con.close.assert_called_once()

    def test_scrypt_login_issues_one_session_without_password_update(self):
        account = dict(self.account, password=self.upgraded)
        self.receipts({'ready': True}, account, None)
        _, token = server_sessions.issue(lambda: self.con, 1, self.upgraded, 60)
        self.assertEqual(self.con.execute.call_count, 3)
        self.assertEqual(self.con.execute.call_args.args[1][1], server_sessions.token_hash(token))
        self.con.commit.assert_called_once()
