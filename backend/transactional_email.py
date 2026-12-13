"""Render the shared municipal email layout with escaped message content."""

from urllib.parse import urlsplit

from flask import render_template


def security_html(origin, heading, message, *, action_url=None, action_label=None):
    site = urlsplit(origin)
    if site.scheme != 'https' or not site.hostname:
        raise ValueError('An HTTPS site origin is required.')
    if action_url:
        action = urlsplit(action_url)
        if action.scheme != site.scheme or action.netloc != site.netloc or not action_label:
            raise ValueError('The email action must point to the application site.')
    paragraphs = [block.splitlines() for block in message.split('\n\n') if block.strip()]
    return render_template(
        'emails/security.html', heading=heading, paragraphs=paragraphs,
        seal_url=origin.rstrip('/') + '/static/images/asuncion-seal.png',
        action_url=action_url, action_label=action_label,
    )
