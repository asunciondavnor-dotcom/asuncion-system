"""Show and update notifications for the validated session account."""

import re

from flask import abort, jsonify, request
from werkzeug.exceptions import ServiceUnavailable

from account_profiles import connection


def inbox(api):
    changes = request.method == 'PATCH'
    if changes:
        payload = request.get_json(silent=True)
        if not isinstance(payload, dict) or set(payload) != {'event_id', 'read'}:
            abort(400, description='Choose one notification and its read state.')
        event_id = payload['event_id']
        if (not isinstance(event_id, str) or not re.fullmatch(r'[1-9][0-9]{0,18}', event_id)
                or int(event_id) > 9223372036854775807 or type(payload['read']) is not bool):
            abort(400, description='Choose a valid notification.')

    try:
        with connection(api, write=changes) as (con, uid):
            if changes:
                updated = con.execute(
                    '''update psms_notifications.inbox
                       set read_at = case when ? then coalesce(read_at, clock_timestamp()) else null end
                       where recipient_id = ? and event_id = ? returning event_id''',
                    (payload['read'], uid, int(event_id)),
                ).fetchone()
                if not updated:
                    abort(404)
            unread = con.execute(
                'select count(*) as total from psms_notifications.inbox where recipient_id = ? and read_at is null',
                (uid,),
            ).fetchone()['total']
            notices = con.execute(
                '''select event_id::text as event_id, title, module, reference, created_at,
                          read_at is not null as read
                   from psms_notifications.inbox where recipient_id = ?
                   order by (read_at is not null), event_id desc limit 30''',
                (uid,),
            ).fetchall()
    except ServiceUnavailable:
        response = jsonify(error='Notifications are temporarily unavailable.')
        response.status_code = 503
    else:
        response = jsonify(unread=unread, notifications=notices)
    response.headers.update({'Cache-Control': 'private, no-store', 'Vary': 'Cookie'})
    return response
