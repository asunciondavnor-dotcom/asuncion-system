"""Issue first-time setup proof and send it only to the registered mailbox."""

import hashlib
import re
import secrets
from dataclasses import dataclass, field

from flask import abort, flash
from werkzeug.security import generate_password_hash

import account_recovery
from account_profiles import connection


@dataclass(frozen=True)
class SetupCredentials:
    password: str = field(repr=False)
    code: str = field(repr=False)

    @property
    def password_hash(self):
        return generate_password_hash(self.password, method='scrypt')

    @property
    def digest(self):
        return code_digest(self.code)


def new_credentials():
    # The random portion supplies 192 bits. The suffix guarantees the existing
    # password policy's character classes even for unusual random output.
    return SetupCredentials(secrets.token_urlsafe(24) + 'Aa1!', secrets.token_urlsafe(16))


def code_digest(code):
    if not re.fullmatch(r'[A-Za-z0-9_-]{22}', code):
        return None
    return hashlib.sha256(code.encode('ascii')).hexdigest()


def prepare(con, user_id, temporary_hash, digest, *, resend=False):
    row = con.execute(
        'select psms_accounts.prepare_employee_setup_v1(?,?,?,?) as setup',
        (user_id, temporary_hash, digest, resend),
    ).fetchone()
    outcome = row.get('setup') if row else None
    if not outcome:
        abort(409, description='Choose an employee whose initial setup is still pending.')
    return outcome


def resend(api, user_id, credentials):
    with connection(api, write=True) as (con, _):
        return prepare(con, user_id, credentials.password_hash, credentials.digest, resend=True)


def deliver(setup, credentials):
    from account_otp import send_message

    if setup['outcome'] == 'recent':
        flash('Wait one minute before sending another setup email.', 'info')
        return
    text = (
        f"Your Asuncion username is {setup['username']}.\n"
        f"Temporary password: {credentials.password}\n"
        f"Setup code: {credentials.code}\n\n"
        f"Sign in at {account_recovery.ORIGIN}/login with your temporary password. "
        "Enter this code, your registered Gmail, and a new password on the setup page. "
        "The temporary password and setup code expire after 24 hours and are invalid after setup. "
        "If this was unexpected, contact your administrator."
    )
    try:
        send_message(setup['email'], 'Asuncion: Confirm your Gmail and set up your account', text,
                     heading='Set up your employee account', action_url=account_recovery.ORIGIN+'/login',
                     action_label='Sign in to Asuncion')
    except account_recovery.DeliveryFailure:
        flash('The account is pending. The email service did not confirm acceptance.', 'error')
    else:
        flash('Setup email accepted for delivery to the registered Gmail address.', 'success')
