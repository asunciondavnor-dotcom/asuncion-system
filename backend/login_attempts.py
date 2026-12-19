"""Database-backed retry limits shared by password sign-in and onboarding."""
from contextlib import contextmanager
import hashlib
from ipaddress import ip_address
import secrets

from werkzeug.security import check_password_hash, generate_password_hash


FAILURE_MESSAGE = 'Invalid username or password. Please try again later.'
LOCKOUT_MESSAGE = 'Too many failed sign-in attempts. Please try again after the 15-minute lockout.'
DUMMY_HASH = generate_password_hash(secrets.token_urlsafe(32), method='scrypt')
USERNAME_LIMIT = 5
PEER_LIMIT = 50


def verify_password(stored, password):
    # PBKDF2 and invalid legacy values also do the normal scrypt work.
    if not stored or not stored.startswith('scrypt:'):
        check_password_hash(DUMMY_HASH, password)
    try:
        return bool(stored and check_password_hash(stored, password))
    except (TypeError, ValueError):
        return False


def _keys(username, remote_addr, mode):
    username_key = hashlib.sha256(username.casefold().encode()).hexdigest()
    keys = [(f'user:{username_key}', USERNAME_LIMIT)]
    # Cloud WSGI remote_addr can be a shared proxy. Forwarded headers are untrusted.
    if mode == 'local' and remote_addr:
        peer = ip_address(remote_addr)
        if peer.is_loopback:
            keys.insert(0, (f'peer:{peer}', PEER_LIMIT))
    return keys


class Attempt:
    def __init__(self, con, keys):
        self.con = con
        self.buckets = []
        for key, limit in keys:
            con.execute("""insert into psms_accounts.login_limits(bucket)
                values(?) on conflict(bucket) do nothing""", (key,))
            row = con.execute("""select failures, expires_at <= clock_timestamp() as expired
                from psms_accounts.login_limits where bucket=? for update""", (key,)).fetchone()
            self.buckets.append((key, limit, 0 if row['expired'] else row['failures']))

    @property
    def blocked(self):
        return any(count >= limit for _, limit, count in self.buckets)

    def fail(self):
        for key, limit, count in self.buckets:
            self.con.execute("""update psms_accounts.login_limits set failures=?,
                expires_at=case when ? then clock_timestamp()+interval '15 minutes' else expires_at end
                where bucket=?""", (count + 1, count == 0 or count + 1 == limit, key))
        locked = any(count + 1 == limit for _, limit, count in self.buckets)
        self.con.execute("""insert into public.audit_trail(dt,"user",action,module,ref,details)
            values(to_char(clock_timestamp(),'Mon DD, YYYY HH12:MI AM'),? ,? ,? ,? ,?)""",
            ('Unauthenticated', 'Sign-in locked' if locked else 'Sign-in failed',
             'Account', '', 'Password authentication failed in the retry window.'))
        return locked

    def succeed(self):
        # Successful sign-in must not erase the shared peer failure budget.
        self.con.execute("""update psms_accounts.login_limits set failures=0,
            expires_at=clock_timestamp() where bucket=?""", (self.buckets[-1][0],))


@contextmanager
def attempt(factory, username, remote_addr, mode):
    with factory() as con:
        con.execute("SET LOCAL lock_timeout = '3s'")
        con.execute("SET LOCAL statement_timeout = '5s'")
        guard = Attempt(con, _keys(username, remote_addr, mode))
        yield guard
        con.commit()
