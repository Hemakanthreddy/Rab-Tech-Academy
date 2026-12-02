import './style.css';

const $ = (id) => document.getElementById(id);

async function api(path, options = {}) {
  const res = await fetch(path, { headers: { 'Content-Type': 'application/json' }, ...options });
  if (!res.ok && res.status !== 503) throw new Error(`${res.status} ${res.statusText}`);
  return res.status === 204 ? null : res.json();
}

async function loadHealth() {
  try {
    const h = await api('/api/health');
    const ok = h.status === 'healthy';
    $('status').className = `status ${ok ? 'ok' : 'bad'}`;
    $('status').textContent =
      `${ok ? 'Healthy' : 'Unhealthy'} · postgres: ${h.checks.postgres} · redis: ${h.checks.redis} · running as uid ${h.uid}`;
  } catch (e) {
    $('status').className = 'status bad';
    $('status').textContent = `API unreachable: ${e.message}`;
  }
}

function renderNote(note) {
  const li = document.createElement('li');
  const text = document.createElement('span');
  text.textContent = note.text;
  const time = document.createElement('time');
  time.textContent = new Date(note.created_at).toLocaleString();
  const del = document.createElement('button');
  del.textContent = 'Delete';
  del.className = 'del';
  del.onclick = async () => { await api(`/api/notes/${note.id}`, { method: 'DELETE' }); loadNotes(); };
  li.append(text, time, del);
  return li;
}

async function loadNotes() {
  const notes = await api('/api/notes');
  const list = $('notes');
  list.replaceChildren(...notes.map(renderNote));
  if (!notes.length) list.innerHTML = '<li class="empty">No notes yet.</li>';
}

$('note-form').addEventListener('submit', async (e) => {
  e.preventDefault();
  const input = $('note-text');
  await api('/api/notes', { method: 'POST', body: JSON.stringify({ text: input.value }) });
  input.value = '';
  loadNotes();
});

(async () => {
  await loadHealth();
  const { visits } = await api('/api/visits', { method: 'POST' });
  $('visits').textContent = visits;
  loadNotes();
})();
