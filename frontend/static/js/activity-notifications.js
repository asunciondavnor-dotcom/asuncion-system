(() => {
  'use strict';

  const wrapper = document.querySelector('[data-notifications-url]');
  if (!wrapper) return;
  const inbox = wrapper.querySelector('details');
  const url = wrapper.dataset.notificationsUrl;
  const summary = inbox.querySelector('summary');
  const count = inbox.querySelector('[data-unread-count]');
  const message = inbox.querySelector('[data-inbox-message]');
  const list = inbox.querySelector('[data-inbox-items]');
  const alert = wrapper.querySelector('[data-inbox-alert]');
  const changes = [];
  let timer, dismiss, lastState, latestEvent, running = false;

  function render(data) {
    count.hidden = !data.unread;
    count.textContent = data.unread > 99 ? '99+' : String(data.unread);
    summary.setAttribute('aria-label', data.unread ? 'Notifications, ' + data.unread + ' unread' : 'Notifications');
    message.textContent = data.notifications.length ? '' : 'No notifications yet.';
    message.hidden = Boolean(data.notifications.length);
    const newest = data.notifications.reduce((id, item) => BigInt(item.event_id) > id ? BigInt(item.event_id) : id, 0n);
    if (latestEvent !== undefined && newest > latestEvent) {
      const item = data.notifications.find(notice => BigInt(notice.event_id) === newest);
      alert.textContent = item.title + ' · ' + item.reference;
      clearTimeout(dismiss);
      dismiss = setTimeout(() => { alert.textContent = ''; }, 6500);
    }
    latestEvent = newest > (latestEvent ?? 0n) ? newest : (latestEvent ?? 0n);

    const nextState = JSON.stringify(data.notifications);
    if (nextState === lastState) return;
    lastState = nextState;
    const focused = document.activeElement?.dataset?.noticeEvent;
    list.replaceChildren(...data.notifications.map(item => {
      const row = document.createElement('li');
      row.dataset.unread = String(!item.read);
      const title = document.createElement('strong');
      title.textContent = item.title;
      const detail = document.createElement('small');
      detail.textContent = item.reference + ' · ' + new Date(item.created_at).toLocaleString();
      const button = document.createElement('button');
      button.type = 'button';
      button.className = 'btn small';
      button.dataset.noticeEvent = item.event_id;
      button.textContent = item.read ? 'Mark unread' : 'Mark read';
      button.setAttribute('aria-label', button.textContent + ': ' + item.reference);
      button.addEventListener('click', () => {
        button.disabled = true;
        changes.push([{ event_id: item.event_id, read: !item.read }, button]);
        refresh();
      });
      row.append(title, detail, button);
      return row;
    }));
    if (focused) Array.from(list.querySelectorAll('button')).find(b => b.dataset.noticeEvent === focused)?.focus();
  }

  async function refresh() {
    if (running || document.hidden) return;
    const [change, button] = changes.shift() || [];
    running = true;
    clearTimeout(timer);
    let delay = 8000;
    try {
      const response = await window.PSMSCSRF.fetch(url, change ? {
        method: 'PATCH', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(change)
      } : { cache: 'no-store' });
      if (!response.ok || response.redirected) throw new Error('Unavailable');
      render(await response.json());
    } catch (_) {
      message.hidden = false;
      message.textContent = 'Notifications are temporarily unavailable.';
      delay = 20000;
    } finally {
      if (button) button.disabled = false;
      running = false;
      if (changes.length && !document.hidden) {
        refresh();
      } else if (!document.hidden) {
        timer = setTimeout(refresh, delay);
      }
    }
  }

  document.addEventListener('visibilitychange', () => {
    clearTimeout(timer);
    if (!document.hidden) refresh();
  });
  inbox.addEventListener('toggle', () => { if (inbox.open) refresh(); });
  document.addEventListener('pointerdown', event => { if (!inbox.contains(event.target)) inbox.open = false; });
  inbox.addEventListener('keydown', event => {
    if (event.key === 'Escape' && inbox.open) {
      inbox.open = false;
      summary.focus();
    }
  });
  refresh();
})();
