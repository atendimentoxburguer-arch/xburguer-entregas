(() => {
  if (window.__xbDatabaseCloudV2Installed) return;
  window.__xbDatabaseCloudV2Installed = true;

  const config = window.XB_SUPABASE_CONFIG || {};
  const readUrlParam = (source, key) => {
    const pair = String(source || '').replace(/^[?#]/, '').split('&').find(item => item.split('=')[0] === key);
    if (!pair) return '';
    try { return decodeURIComponent(pair.slice(pair.indexOf('=') + 1).replace(/\+/g, ' ')); } catch { return ''; }
  };
  const authCallbackParams = (() => {
    const query = window.location?.search || '';
    const hash = window.location?.hash || '';
    const read = key => readUrlParam(hash, key) || readUrlParam(query, key);
    return {
      type: read('type'),
      errorCode: read('error_code'),
      hasCode: Boolean(readUrlParam(query, 'code'))
    };
  })();
  let passwordRecoveryPending = authCallbackParams.type === 'recovery' || authCallbackParams.hasCode;
  let passwordRecoveryEventSeen = false;
  let passwordRecoveryUser = null;
  const LAST_SYNC_KEY = 'xb_cloud_last_sync_v2';
  const LEGACY_DIRTY_KEY = 'xb_cloud_dirty_v1';
  const AUTH_STORAGE_KEY = 'xb_supabase_auth_v1';
  const VALIDATED_USER_KEY = 'xb_cloud_validated_user_v1';
  const QUEUE_PREFIX = 'xb_cloud_queue_v2_';
  const PRE_MIGRATION_PREFIX = 'xb_cloud_pre_migration_backup_v2_';
  const RECOVERY_PREFIX = 'xb_cloud_recovery_v1_';
  const SYNC_REVISION_KEY_PREFIX = 'xb_cloud_revision_v1_';
  const SYNC_SNAPSHOT_FINGERPRINT_PREFIX = 'xb_cloud_snapshot_fingerprint_v1_';
  const REMOTE_DELIVERY_COLUMNS = 'id,code,client,phone,address,reference,courier_id,fee,order_value,payment,change_for,notes,status,payment_confirmed_at,created_at,updated_at,business_date';
  const SYNC_DELTA_PAGE_SIZE = 200;
  const HEALTH_CHECK_INTERVAL_MS = 15 * 60 * 1000;
  const HEALTH_CHECK_THROTTLE_MS = 30 * 1000;

  let client = null;
  let currentUser = null;
  let realtimeChannel = null;
  let syncTimer = null;
  let syncRetryDelay = 5000;
  let pullTimer = null;
  let suppressCloudPush = false;
  let syncing = false;
  let pushInFlight = null;
  let pullInFlight = null;
  let localChangeVersion = 0;
  let revisionSequence = 0;
  let lastHealthCheckAt = 0;
  const revisionSession = Math.random().toString(36).slice(2);
  let syncRequested = false;
  let syncRevisionSupported = null;
  let syncRevisionWarningShown = false;
  let fullSnapshotRequired = false;
  let trackedSnapshot = null;
  let queue = emptyQueue();

  const state = {
    configured: false,
    connected: false,
    syncing: false,
    lastSyncAt: safeGet(LAST_SYNC_KEY) || '',
    message: 'Aguardando configuração',
    pending: 0,
    lastError: ''
  };

  const nowIso = () => new Date().toISOString();
  const newRevision = () => `${nowIso()}:${revisionSession}:${++revisionSequence}`;
  const clone = value => JSON.parse(JSON.stringify(value));
  const isConfigured = () => Boolean(
    config.enabled &&
    /^https:\/\//i.test(String(config.projectUrl || '')) &&
    String(config.publishableKey || '').trim()
  );

  function safeGet(key) {
    try { return (window.XBLocalCache || localStorage).getItem(key); } catch { return null; }
  }

  function safeSet(key, value) {
    try { (window.XBLocalCache || localStorage).setItem(key, value); return true; } catch { return false; }
  }

  function safeRemove(key) {
    try { (window.XBLocalCache || localStorage).removeItem(key); } catch {}
  }

  function savedSyncRevision() {
    if (!currentUser?.id) return null;
    const value = safeGet(`${SYNC_REVISION_KEY_PREFIX}${currentUser.id}`);
    return value === null || value === '' ? null : String(value);
  }

  function rememberSyncRevision(value) {
    if (!currentUser?.id || value === null || value === undefined || value === '') return;
    safeSet(`${SYNC_REVISION_KEY_PREFIX}${currentUser.id}`, String(value));
  }

  function localSnapshotFingerprint() {
    const snapshot = snapshotForDiff();
    snapshot.settings.nextDeliveryCode = Number(db.settings?.nextDeliveryCode || 1);
    snapshot.settings.activeBusinessDate = String(db.settings?.activeBusinessDate || '');
    const serialized = JSON.stringify(snapshot);
    let hash = 2166136261;
    for (let index = 0; index < serialized.length; index += 1) {
      hash = Math.imul(hash ^ serialized.charCodeAt(index), 16777619);
    }
    return `${serialized.length}:${(hash >>> 0).toString(36)}`;
  }

  function localSnapshotMatchesLastSync() {
    if (!currentUser?.id) return false;
    return safeGet(`${SYNC_SNAPSHOT_FINGERPRINT_PREFIX}${currentUser.id}`) === localSnapshotFingerprint();
  }

  function rememberLocalSnapshot() {
    if (!currentUser?.id) return;
    safeSet(`${SYNC_SNAPSHOT_FINGERPRINT_PREFIX}${currentUser.id}`, localSnapshotFingerprint());
  }

  async function fetchRemoteSyncRevision() {
    if (!currentUser?.id || !client || syncRevisionSupported === false) return null;
    try {
      const { data, error } = await client
        .from('sync_state')
        .select('revision')
        .eq('user_id', currentUser.id)
        .maybeSingle();
      if (error) throw error;
      syncRevisionSupported = true;
      return data?.revision === null || data?.revision === undefined ? null : String(data.revision);
    } catch (error) {
      const missingTable = error?.code === 'PGRST205'
        || error?.code === '42P01'
        || /(?:could not find the table|relation .*sync_state.* does not exist)/i.test(String(error?.message || ''));
      if (missingTable) syncRevisionSupported = false;
      if (!syncRevisionWarningShown) {
        syncRevisionWarningShown = true;
        console.warn('[X-Burguer] Revisão rápida de sincronização indisponível; usando reconciliação completa até a migração do banco.', error);
      }
      return null;
    }
  }

  function formatDateTime(value) {
    if (!value) return 'Ainda não sincronizado';
    const date = new Date(value);
    if (Number.isNaN(date.getTime())) return 'Ainda não sincronizado';
    return date.toLocaleString('pt-BR', {
      day: '2-digit', month: '2-digit', year: 'numeric', hour: '2-digit', minute: '2-digit'
    });
  }

  function notify(message, type = 'ok') {
    if (typeof toast === 'function') toast(message, type);
    else console.info(`[X-Burguer] ${message}`);
  }

  function emptyQueue() {
    return {
      settingsRev: '',
      upserts: { couriers: {}, deliveries: {}, closings: {} },
      deletes: { couriers: {}, deliveries: {}, closings: {} },
      updatedAt: ''
    };
  }

  function queueKey(userId = currentUser?.id) {
    return userId ? `${QUEUE_PREFIX}${userId}` : '';
  }

  function preMigrationKey(userId = currentUser?.id) {
    return userId ? `${PRE_MIGRATION_PREFIX}${userId}` : '';
  }

  function loadQueue(userId) {
    const key = queueKey(userId);
    if (!key) return emptyQueue();
    try {
      const parsed = JSON.parse(safeGet(key) || 'null');
      if (!parsed || typeof parsed !== 'object') return emptyQueue();
      return {
        settingsRev: String(parsed.settingsRev || ''),
        upserts: {
          couriers: { ...(parsed.upserts?.couriers || {}) },
          deliveries: { ...(parsed.upserts?.deliveries || {}) },
          closings: { ...(parsed.upserts?.closings || {}) }
        },
        deletes: {
          couriers: { ...(parsed.deletes?.couriers || {}) },
          deliveries: { ...(parsed.deletes?.deliveries || {}) },
          closings: { ...(parsed.deletes?.closings || {}) }
        },
        updatedAt: String(parsed.updatedAt || '')
      };
    } catch {
      return emptyQueue();
    }
  }

  function pendingCount(source = queue) {
    return (source.settingsRev ? 1 : 0) +
      Object.values(source.upserts || {}).reduce((total, group) => total + Object.keys(group || {}).length, 0) +
      Object.values(source.deletes || {}).reduce((total, group) => total + Object.keys(group || {}).length, 0);
  }

  function hasPending(source = queue) {
    return pendingCount(source) > 0;
  }

  function persistQueue() {
    if (!currentUser) return;
    const key = queueKey();
    if (!key) return;
    queue.updatedAt = nowIso();
    state.pending = pendingCount(queue);
    if (state.pending && !safeSet(key, JSON.stringify(queue))) {
      state.lastError = 'Não foi possível guardar a fila local. Mantenha o sistema aberto e baixe uma cópia de segurança.';
      state.connected = false;
    }
    else if (!state.pending) safeRemove(key);
    updateCloudStatus();
  }

  function ensureCloudRows() {
    const card = document.getElementById('databaseReadinessCard');
    const grid = card?.querySelector('.db-status-grid');
    if (!grid || document.getElementById('cloudConnectionStatus')) return;

    const rows = document.createElement('div');
    rows.innerHTML = `
      <div class="db-status-row"><span>Conexão em nuvem</span><strong id="cloudConnectionStatus">Conectando...</strong></div>
      <div class="db-status-row"><span>Sincronização</span><strong id="cloudSyncMode">Automática</strong></div>
      <div class="db-status-row"><span>Última sincronização</span><strong id="cloudLastSync">Ainda não sincronizado</strong></div>
      <div class="db-status-row"><span>Versão do aplicativo</span><strong id="cloudAppVersion"></strong></div>
      <div class="db-status-row" id="cloudErrorRow" hidden><span>Erro no envio</span><strong id="cloudLastError"></strong></div>`;
    [...rows.children].forEach(row => grid.appendChild(row));
  }

  function recoveryData() {
    const raw = currentUser ? safeGet(`${RECOVERY_PREFIX}${currentUser.id}`) : null;
    if (!raw) return { version: 1, entries: [] };
    const data = JSON.parse(raw);
    if (data.version !== 1 || !Array.isArray(data.entries)) {
      throw new Error('Não foi possível ler as alterações preservadas deste aparelho.');
    }
    return data;
  }

  async function preserveConflict(type, mode, key, revision, local, remote, reason) {
    const data = recoveryData();
    if (data.entries.some(item => item.type === type && item.mode === mode && item.key === key && item.revision === revision)) {
      await window.XBLocalCache?.flush();
      return false;
    }
    data.entries.push({ savedAt: nowIso(), type, mode, key, revision, reason, local: local ? clone(local) : null, remote: remote ? clone(remote) : null });
    const serialized = JSON.stringify(data);
    const storageKey = `${RECOVERY_PREFIX}${currentUser.id}`;
    if (!safeSet(storageKey, serialized) || safeGet(storageKey) !== serialized) {
      throw new Error('Sem espaço para preservar uma alteração antiga. Exporte um backup antes de tentar novamente.');
    }
    await window.XBLocalCache?.flush();
    fullSnapshotRequired = true;
    return true;
  }

  function updateRecoveryUi() {
    const card = document.getElementById('databaseReadinessCard');
    if (!card || !currentUser) return;
    let entries;
    try { entries = recoveryData().entries; } catch { return; }
    let row = document.getElementById('cloudRecoveryNotice');
    if (!row && entries.length) {
      row = document.createElement('div');
      row.id = 'cloudRecoveryNotice';
      row.className = 'db-status-row xb-cloud-recovery';
      row.innerHTML = '<span></span><button type="button" class="btn btn-light btn-sm">Baixar alterações preservadas</button>';
      row.querySelector('button').addEventListener('click', () => {
        const data = recoveryData();
        const blob = new Blob([JSON.stringify(data, null, 2)], { type: 'application/json' });
        const url = URL.createObjectURL(blob);
        const link = document.createElement('a');
        link.href = url;
        link.download = `xburguer-alteracoes-preservadas-${new Date().toISOString().slice(0, 10)}.json`;
        document.body.appendChild(link);
        link.click();
        link.remove();
        setTimeout(() => URL.revokeObjectURL(url), 1000);
      });
      card.appendChild(row);
    }
    if (row) {
      row.hidden = !entries.length;
      row.querySelector('span').textContent = `${entries.length} ${entries.length === 1 ? 'alteração local preservada' : 'alterações locais preservadas'} para conferência. A sincronização usa os registros confirmados no banco.`;
    }
  }

  function updateCloudStatus(message = state.message) {
    state.message = message || state.message;
    state.pending = pendingCount(queue);
    ensureCloudRows();
    const connection = document.getElementById('cloudConnectionStatus');
    const last = document.getElementById('cloudLastSync');
    const mode = document.getElementById('cloudSyncMode');
    const errorRow = document.getElementById('cloudErrorRow');
    const errorText = document.getElementById('cloudLastError');
    const versionText = document.getElementById('cloudAppVersion');
    const version = String(window.XB_APP_VERSION || '').match(/^(\d{4})(\d{2})(\d{2}).*-v(\d+)$/);
    if (versionText && version) versionText.textContent = `${version[3]}/${version[2]}/${version[1]} · v${version[4]}`;
    if (errorRow) errorRow.hidden = !state.lastError;
    if (errorText) errorText.textContent = state.lastError;

    if (connection) {
      connection.textContent = state.message;
      connection.classList.toggle('db-ready', state.connected);
      connection.classList.toggle('db-local', !state.connected);
    }
    if (last) last.textContent = formatDateTime(state.lastSyncAt);
    if (mode) {
      const base = config.autoSync === false ? 'Manual' : 'Automática';
      mode.textContent = state.pending ? `${base} · ${state.pending} pendente${state.pending === 1 ? '' : 's'}` : base;
    }
    updateRecoveryUi();
  }

  async function loadExternalScript(src) {
    await new Promise((resolve, reject) => {
      const script = document.createElement('script');
      script.src = src;
      script.async = true;
      script.onload = resolve;
      script.onerror = () => {
        script.remove();
        reject(new Error(`Falha ao carregar ${src}`));
      };
      document.head.appendChild(script);
    });
  }

  async function loadSupabaseLibrary() {
    if (window.supabase?.createClient) return;
    const sources = [
      'https://cdn.jsdelivr.net/npm/@supabase/supabase-js@2',
      'https://unpkg.com/@supabase/supabase-js@2'
    ];
    let lastError = null;
    for (const src of sources) {
      try {
        await loadExternalScript(src);
        if (window.supabase?.createClient) return;
      } catch (error) {
        lastError = error;
      }
    }
    throw lastError || new Error('Supabase JS indisponível');
  }

  function localHasMeaningfulData() {
    const base = initialDB();
    return Boolean(
      db.deliveries?.length ||
      db.closings?.length ||
      db.couriers?.length ||
      db.settings?.storeName !== base.settings.storeName ||
      Number(db.settings?.defaultFee || 0) !== Number(base.settings.defaultFee || 0)
    );
  }

  function mapBy(items, key) {
    const result = {};
    (items || []).forEach(item => {
      const value = item?.[key];
      if (value === undefined || value === null || value === '') return;
      result[String(value)] = clone(item);
    });
    return result;
  }

  function snapshotForDiff() {
    return {
      settings: {
        storeName: String(db.settings?.storeName || 'X-Burguer Entregas'),
        defaultFee: Number(db.settings?.defaultFee || 0)
      },
      couriers: mapBy(db.couriers, 'id'),
      deliveries: mapBy(db.deliveries, 'id'),
      closings: mapBy(db.closings, 'date')
    };
  }

  function sameValue(a, b) {
    return JSON.stringify(a) === JSON.stringify(b);
  }

  function markQueue(type, key, mode, revision = newRevision()) {
    const opposite = mode === 'upserts' ? 'deletes' : 'upserts';
    queue[mode][type][String(key)] = revision;
    delete queue[opposite][type][String(key)];
  }

  function queueDiff(previous, next) {
    if (!currentUser) return;
    const revision = newRevision();
    if (!sameValue(previous?.settings, next.settings)) queue.settingsRev = revision;

    ['couriers', 'deliveries', 'closings'].forEach(type => {
      const before = previous?.[type] || {};
      const after = next[type] || {};
      Object.keys(after).forEach(key => {
        if (!(key in before) || !sameValue(before[key], after[key])) markQueue(type, key, 'upserts', revision);
      });
      Object.keys(before).forEach(key => {
        if (!(key in after)) markQueue(type, key, 'deletes', revision);
      });
    });
    persistQueue();
  }

  function queueFullLocalSnapshot() {
    if (!currentUser) return;
    const revision = newRevision();
    queue.settingsRev = revision;
    (db.couriers || []).forEach(item => markQueue('couriers', item.id, 'upserts', revision));
    (db.deliveries || []).forEach(item => markQueue('deliveries', item.id, 'upserts', revision));
    (db.closings || []).filter(item => item?.date).forEach(item => markQueue('closings', item.date, 'upserts', revision));
    persistQueue();
  }

  function currentRecord(type, key) {
    if (type === 'couriers') return (db.couriers || []).find(item => String(item.id) === String(key));
    if (type === 'deliveries') return (db.deliveries || []).find(item => String(item.id) === String(key));
    if (type === 'closings') return (db.closings || []).find(item => String(item.date) === String(key));
    return null;
  }

  function toRemoteCourier(userId, item) {
    return {
      user_id: userId,
      id: item.id,
      name: item.name || '',
      phone: item.phone || '',
      fee: Number(item.fee || 0),
      active: item.active !== false,
      ...(item.createdAt ? { created_at: item.createdAt } : {}),
      ...(item.updatedAt ? { updated_at: item.updatedAt } : {})
    };
  }

  function toRemoteDelivery(userId, item) {
    return {
      user_id: userId,
      id: item.id,
      code: Number(item.code || 0),
      client: item.client || '',
      phone: item.phone || '',
      address: item.address || '',
      reference: item.reference || '',
      courier_id: item.courierId || null,
      fee: Number(item.fee || 0),
      order_value: Number(item.orderValue || 0),
      payment: item.payment || 'Dinheiro',
      change_for: item.changeFor === '' || item.changeFor === null || item.changeFor === undefined ? null : Number(item.changeFor || 0),
      notes: item.notes || '',
      status: item.status === 'Em rota' ? 'Aguardando' : (item.status || 'Aguardando'),
      payment_confirmed_at: item.paymentConfirmedAt || null,
      created_at: item.createdAt || nowIso(),
      updated_at: item.updatedAt || item.createdAt || nowIso(),
      business_date: item.businessDate || null
    };
  }

  function toRemoteClosing(userId, item) {
    return {
      user_id: userId,
      date: item.date,
      closed_at: item.closedAt || null,
      reopened_at: item.reopenedAt || null,
      details_v2: item.detailsV2 || null,
      delivery_snapshot_v1: item.deliverySnapshotV1 || null,
      legacy_payload: item
    };
  }

  function toRemote(type, item) {
    if (type === 'couriers') return toRemoteCourier(currentUser.id, item);
    if (type === 'deliveries') return toRemoteDelivery(currentUser.id, item);
    if (type === 'closings') return toRemoteClosing(currentUser.id, item);
    return null;
  }

  async function syncSettings(revision) {
    if (!revision || queue.settingsRev !== revision) return;
    const payload = {
      store_name: db.settings?.storeName || 'X-Burguer Entregas',
      default_fee: Number(db.settings?.defaultFee || 0)
    };

    let result = await client
      .from('app_settings')
      .update(payload)
      .eq('user_id', currentUser.id)
      .select('user_id');
    if (result.error) throw result.error;

    if (!result.data?.length) {
      const localMax = (db.deliveries || []).reduce((max, item) => Math.max(max, Number(item.code || 0)), 0);
      const nextCode = Math.max(localMax + 1, Number(db.settings?.nextDeliveryCode || 1), 1);
      result = await client.from('app_settings').insert({
        user_id: currentUser.id,
        ...payload,
        next_delivery_code: nextCode
      });
      if (result.error && String(result.error.code || '') !== '23505') throw result.error;
      if (result.error?.code === '23505') {
        const retry = await client.from('app_settings').update(payload).eq('user_id', currentUser.id);
        if (retry.error) throw retry.error;
      }
    }

    if (queue.settingsRev === revision) queue.settingsRev = '';
    persistQueue();
  }

  function activeBatchKeys(batch, mode, type) {
    return Object.entries(batch?.[mode]?.[type] || {})
      .filter(([key, revision]) => queue?.[mode]?.[type]?.[key] === revision)
      .map(([key]) => key);
  }

  function clearBatchEntries(batch, mode, type, keys) {
    keys.forEach(key => {
      const revision = batch?.[mode]?.[type]?.[key];
      if (revision && queue?.[mode]?.[type]?.[key] === revision) delete queue[mode][type][key];
    });
    persistQueue();
  }

  function deliveryBusinessDay(item) {
    if (item?.businessDate) return item.businessDate;
    const date = new Date(item?.createdAt || '');
    if (Number.isNaN(date.getTime())) return '';
    const parts = new Intl.DateTimeFormat('en-CA', { timeZone: 'America/Sao_Paulo', year: 'numeric', month: '2-digit', day: '2-digit' }).formatToParts(date);
    const value = type => parts.find(part => part.type === type)?.value;
    return `${value('year')}-${value('month')}-${value('day')}`;
  }

  async function reconcileClosedDayQueue(batch, snapshot) {
    const deliveryKeys = [...new Set(['upserts', 'deletes'].flatMap(mode => activeBatchKeys(batch, mode, 'deliveries')))];
    const closingKeys = ['upserts', 'deletes'].flatMap(mode => activeBatchKeys(batch, mode, 'closings'));
    if (!deliveryKeys.length && !closingKeys.length) return;
    let closings = snapshot?.closings;
    let deliveries = snapshot?.deliveries;
    if (!snapshot) {
      closings = (await fetchAllRemoteRows('daily_closings', ['date'], 'date,closed_at,reopened_at,details_v2,delivery_snapshot_v1,legacy_payload,updated_at')).map(rowToClosing);
      deliveries = [];
      for (let start = 0; start < deliveryKeys.length; start += 200) {
        const result = await client.from('deliveries').select(REMOTE_DELIVERY_COLUMNS).eq('user_id', currentUser.id).in('id', deliveryKeys.slice(start, start + 200));
        if (result.error) throw result.error;
        deliveries.push(...(result.data || []).map(rowToDelivery));
      }
    }
    const remoteClosings = mapBy(closings, 'date');
    const remoteDeliveries = mapBy(deliveries, 'id');
    const replacements = [];
    let preserved = 0;
    for (const type of ['closings', 'deliveries']) {
      for (const mode of ['upserts', 'deletes']) {
        for (const key of activeBatchKeys(batch, mode, type)) {
          const local = currentRecord(type, key);
          const remote = (type === 'closings' ? remoteClosings : remoteDeliveries)[key];
          if (type === 'deliveries' && !remoteClosings[deliveryBusinessDay(local)] && !remoteClosings[deliveryBusinessDay(remote)]) continue;
          // Fechamentos são criados/reabertos pelos RPCs, nunca por uma fila antiga.
          // Uma edição em dia já fechado fica preservada antes de aceitar o banco.
          const identical = mode === 'upserts' && remote && recordSignature(type, local) === recordSignature(type, remote);
          if (!identical && (mode === 'upserts' ? local : remote)) {
            if (await preserveConflict(type, mode, key, batch[mode][type][key], local, remote,
              type === 'closings' ? 'Fechamento deve ser confirmado ou reaberto pelo banco.' : 'Entrega pertence a um dia já fechado no banco.')) preserved += 1;
          }
          if (queue[mode][type][key] !== batch[mode][type][key]) continue;
          replacements.push({ type, key, remote });
          clearBatchEntries(batch, mode, type, [key]);
        }
      }
    }
    if (!replacements.length) return;
    suppressCloudPush = true;
    window.__xbApplyingRemoteSnapshot = true;
    try {
      for (const { type, key, remote } of replacements) {
        if (queue.upserts[type][key] || queue.deletes[type][key]) continue;
        const field = type === 'closings' ? 'date' : 'id';
        db[type] = (db[type] || []).filter(item => String(item[field]) !== key);
        if (remote) db[type].push(clone(remote));
      }
      save();
      trackedSnapshot = snapshotForDiff();
      if (typeof renderAll === 'function') renderAll();
    } finally {
      suppressCloudPush = false;
      window.__xbApplyingRemoteSnapshot = false;
    }
    if (preserved) notify('Alterações antigas preservadas em Configurações → Banco de dados para conferência.');
  }

  async function syncUpserts(batch, type) {
    const keys = activeBatchKeys(batch, 'upserts', type);
    if (!keys.length) return;
    // Consultas com milhares de IDs ultrapassam o limite da URL e do envio.
    if (keys.length > 100) {
      for (let start = 0; start < keys.length; start += 100) {
        const part = clone(batch);
        part.upserts[type] = Object.fromEntries(keys.slice(start, start + 100).map(key => [key, batch.upserts[type][key]]));
        await syncUpserts(part, type);
        await window.XBLocalCache?.flush();
      }
      return;
    }

    const tombstoned = new Set();
    const remoteUpdatedAt = new Map();
    const remoteDeliveries = new Map();

    if (type === 'deliveries') {
      const tombstoneResult = await client
        .from('delivery_tombstones')
        .select('delivery_id')
        .eq('user_id', currentUser.id)
        .in('delivery_id', keys);
      if (tombstoneResult.error) throw tombstoneResult.error;
      (tombstoneResult.data || []).forEach(row => tombstoned.add(String(row.delivery_id)));

      // Um notebook pode ter uma versão antiga de uma entrega em sua fila.
      // Nunca deixe essa versão antiga sobrescrever uma entrega mais nova criada
      // ou editada em outro aparelho.
      const remoteResult = await client
        .from('deliveries')
        .select(REMOTE_DELIVERY_COLUMNS)
        .eq('user_id', currentUser.id)
        .in('id', keys);
      if (remoteResult.error) throw remoteResult.error;
      (remoteResult.data || []).forEach(row => {
        remoteUpdatedAt.set(String(row.id), row.updated_at);
        remoteDeliveries.set(String(row.id), rowToDelivery(row));
      });
    }

    const rows = [];
    const actualKeys = [];
    for (const key of keys) {
      if (tombstoned.has(String(key))) {
        const local = currentRecord(type, key);
        if (local) await preserveConflict(type, 'upserts', key, batch.upserts[type][key], local, null, 'Entrega excluída em outro aparelho.');
        if (queue.upserts[type][key] === batch.upserts[type][key]) {
          delete queue.upserts[type][key];
        }
        continue;
      }

      const item = currentRecord(type, key);
      if (!item) {
        if (queue.upserts[type][key] === batch.upserts[type][key]) {
          delete queue.upserts[type][key];
          markQueue(type, key, 'deletes');
        }
        continue;
      }

      if (type === 'deliveries') {
        // Reenviar uma linha já confirmada aciona o bloqueio de dias fechados.
        // Apenas a revisão idêntica é dispensada; edições reais continuam na fila.
        const remoteItem = remoteDeliveries.get(String(key));
        if (remoteItem && recordSignature(type, remoteItem) === recordSignature(type, item)) {
          clearBatchEntries(batch, 'upserts', type, [key]);
          continue;
        }
        const remoteTimestamp = remoteUpdatedAt.get(String(key));
        const localTimestamp = item.updatedAt || item.createdAt;
        if (remoteTimestamp && localTimestamp) {
          const remoteMs = Date.parse(remoteTimestamp);
          const localMs = Date.parse(localTimestamp);
          if (Number.isFinite(remoteMs) && Number.isFinite(localMs) && remoteMs > localMs) {
            await preserveConflict(type, 'upserts', key, batch.upserts[type][key], item, remoteItem, 'O banco possui uma alteração mais recente de outro aparelho.');
            if (queue.upserts[type][key] === batch.upserts[type][key]) {
              delete queue.upserts[type][key];
            }
            continue;
          }
        }
      }

      rows.push(toRemote(type, item));
      actualKeys.push(key);
    }
    persistQueue();
    if (!rows.length) return;

    if (type === 'deliveries') {
      const inserts = [];
      const insertKeys = [];
      for (let index = 0; index < rows.length; index += 1) {
        const row = rows[index];
        const key = actualKeys[index];
        const expected = remoteUpdatedAt.get(String(key));
        if (!remoteDeliveries.has(String(key))) {
          inserts.push(row);
          insertKeys.push(key);
          continue;
        }
        if (!expected) throw new Error('Não foi possível conferir a versão da entrega no banco. Sincronize novamente.');
        const localCopy = rowToDelivery(row);
        // A comparação acontece no UPDATE, dentro da transação do banco.
        // Uma consulta anterior, sozinha, não impede corrida entre notebooks.
        const updated = await client.from('deliveries').update(row)
          .eq('user_id', currentUser.id).eq('id', row.id).eq('updated_at', expected).select('id');
        if (updated.error) throw updated.error;
        if (!updated.data?.length) {
          const latest = await client.from('deliveries').select(REMOTE_DELIVERY_COLUMNS).eq('user_id', currentUser.id).eq('id', row.id).maybeSingle();
          if (latest.error) throw latest.error;
          await preserveConflict(type, 'upserts', key, batch.upserts[type][key], localCopy,
            latest.data ? rowToDelivery(latest.data) : null, 'Entrega alterada em outro aparelho durante o envio.');
        }
        clearBatchEntries(batch, 'upserts', type, [key]);
      }
      if (inserts.length) {
        // INSERT não sobrescreve uma linha criada por outro aparelho neste intervalo.
        const inserted = await client.from('deliveries').insert(inserts);
        if (inserted.error) throw inserted.error;
        clearBatchEntries(batch, 'upserts', type, insertKeys);
      }
      return;
    }

    const onConflict = type === 'closings' ? 'user_id,date' : 'user_id,id';
    const table = type === 'closings' ? 'daily_closings' : type;
    const result = await client.from(table).upsert(rows, { onConflict });
    if (result.error) throw result.error;
    clearBatchEntries(batch, 'upserts', type, actualKeys);
  }

  async function syncDeletes(batch, type) {
    const keys = activeBatchKeys(batch, 'deletes', type);
    if (!keys.length) return;
    if (keys.length > 100) {
      for (let start = 0; start < keys.length; start += 100) {
        const part = clone(batch);
        part.deletes[type] = Object.fromEntries(keys.slice(start, start + 100).map(key => [key, batch.deletes[type][key]]));
        await syncDeletes(part, type);
        await window.XBLocalCache?.flush();
      }
      return;
    }

    if (type === 'deliveries') {
      for (const key of keys) {
        const result = await client.rpc('xb_delete_delivery', { p_id: key });
        if (result.error) throw result.error;
        clearBatchEntries(batch, 'deletes', type, [key]);
      }
      return;
    }

    const table = type === 'closings' ? 'daily_closings' : type;
    const column = type === 'closings' ? 'date' : 'id';
    const result = await client.from(table).delete().eq('user_id', currentUser.id).in(column, keys);
    if (result.error) throw result.error;
    clearBatchEntries(batch, 'deletes', type, keys);
  }

  async function pushPendingChanges(reason = 'auto') {
    if (pushInFlight) return pushInFlight;
    pushInFlight = drainPendingChanges(reason);
    try {
      return await pushInFlight;
    } finally {
      pushInFlight = null;
    }
  }

  async function drainPendingChanges(reason) {
    // Um fechamento deve aguardar inclusive as edições feitas durante o envio.
    for (let attempt = 0; attempt < 20; attempt += 1) {
      const sent = await pushPendingBatch(reason);
      if (!sent) return false;
      if (!hasPending(queue)) return true;
    }
    state.lastError = 'Existem novas alterações em andamento. Aguarde a sincronização terminar e tente novamente.';
    updateCloudStatus('Alterações aguardando sincronização');
    return false;
  }

  async function pushPendingBatch(reason) {
    if (!currentUser || !client || suppressCloudPush || (config.autoSync === false && reason !== 'manual' && reason !== 'antes-de-fechar')) return false;
    if (!navigator.onLine) {
      updateCloudStatus('Offline · alterações guardadas no aparelho');
      return false;
    }
    if (syncing) {
      syncRequested = true;
      return false;
    }
    clearTimeout(syncTimer);
    syncTimer = null;
    if (!hasPending(queue)) {
      try { await window.XBLocalCache?.flush(); } catch (error) {
        state.lastError = String(error?.message || error);
        updateCloudStatus('Falha ao guardar cache local');
        return false;
      }
      // Fila vazia não é prova de que a conexão com o banco se recuperou.
      syncRetryDelay = 5000;
      updateCloudStatus();
      return true;
    }

    syncing = true;
    state.syncing = true;
    state.lastError = '';
    updateCloudStatus('Sincronizando...');
    const batch = clone(queue);
    let succeeded = false;

    try {
      await window.XBLocalCache?.flush();
      await reconcileClosedDayQueue(batch);
      await syncSettings(batch.settingsRev);
      await syncUpserts(batch, 'couriers');
      await syncUpserts(batch, 'deliveries');
      await syncUpserts(batch, 'closings');
      await syncDeletes(batch, 'deliveries');
      await syncDeletes(batch, 'closings');
      await syncDeletes(batch, 'couriers');
      await window.XBLocalCache?.flush();

      if (!hasPending(queue) && !fullSnapshotRequired) {
        const confirmedRevision = await fetchRemoteSyncRevision();
        if (confirmedRevision !== null) {
          rememberSyncRevision(confirmedRevision);
          rememberLocalSnapshot();
        }
      }

      const syncedAt = nowIso();
      localChangeVersion += 1;
      state.connected = true;
      state.lastSyncAt = syncedAt;
      safeSet(LAST_SYNC_KEY, syncedAt);
      if (!hasPending(queue)) safeRemove(LEGACY_DIRTY_KEY);
      updateCloudStatus(hasPending(queue) ? 'Conectado · finalizando sincronização' : 'Conectado');
      window.dispatchEvent(new CustomEvent('xb:cloud-synced', { detail: { reason, syncedAt, pending: pendingCount(queue) } }));
      succeeded = true;
      return true;
    } catch (error) {
      state.connected = false;
      state.lastError = String(error?.message || error);
      console.error('[X-Burguer] Falha na sincronização com Supabase:', error);
      updateCloudStatus(navigator.onLine ? 'Falha ao sincronizar · alterações preservadas' : 'Offline · alterações guardadas no aparelho');
      return false;
    } finally {
      syncing = false;
      state.syncing = false;
      const shouldContinue = syncRequested || hasPending(queue);
      syncRequested = false;
      if (shouldContinue && navigator.onLine) {
        clearTimeout(syncTimer);
        if (succeeded) {
          syncRetryDelay = 5000;
          syncTimer = setTimeout(() => pushPendingChanges('fila'), 250);
        } else {
          const delay = syncRetryDelay;
          syncRetryDelay = Math.min(syncRetryDelay * 2, 60000);
          syncTimer = setTimeout(() => pushPendingChanges('retry'), delay);
        }
      } else if (succeeded) {
        syncRetryDelay = 5000;
      }
    }
  }

  async function deleteDeliveryAuthoritatively(id) {
    if (!currentUser || !client) throw new Error('Banco online indisponível.');
    if (!navigator.onLine) throw new Error('Para excluir uma entrega com segurança, conecte à internet.');

    const sent = await pushPendingChanges('antes-da-exclusao');
    if (sent === false || hasPending(queue)) {
      throw new Error('Ainda existem alterações aguardando sincronização. Aguarde alguns segundos e tente novamente.');
    }

    const { data, error } = await client.rpc('xb_delete_delivery', { p_id: String(id) });
    if (error) throw error;

    suppressCloudPush = true;
    window.__xbApplyingRemoteSnapshot = true;
    try {
      db.deliveries = (db.deliveries || []).filter(item => String(item.id) !== String(id));
      save();
      trackedSnapshot = snapshotForDiff();
    } finally {
      window.__xbApplyingRemoteSnapshot = false;
      suppressCloudPush = false;
    }

    const pulled = await pullRemoteSnapshot('apos-exclusao');
    if (pulled === false) throw new Error('A exclusão foi enviada, mas não foi possível conferir o banco online.');

    const stillExists = (db.deliveries || []).some(item => String(item.id) === String(id));
    if (stillExists) throw new Error('A entrega ainda aparece no banco online. A exclusão foi bloqueada por segurança.');

    return data || { deleted: true, deliveryId: String(id) };
  }

  function rowToCourier(row) {
    return {
      id: row.id,
      name: row.name || '',
      phone: row.phone || '',
      fee: Number(row.fee || 0),
      active: row.active !== false,
      createdAt: row.created_at || undefined,
      updatedAt: row.updated_at || undefined
    };
  }

  function rowToDelivery(row) {
    return {
      id: row.id,
      code: Number(row.code || 0),
      client: row.client || '',
      phone: row.phone || '',
      address: row.address || '',
      reference: row.reference || '',
      courierId: row.courier_id || null,
      fee: Number(row.fee || 0),
      orderValue: Number(row.order_value || 0),
      payment: row.payment || 'Dinheiro',
      changeFor: row.change_for === null || row.change_for === undefined ? '' : Number(row.change_for),
      notes: row.notes || '',
      status: row.status || 'Aguardando',
      paymentConfirmedAt: row.payment_confirmed_at || '',
      createdAt: row.created_at,
      updatedAt: row.updated_at || row.created_at,
      businessDate: row.business_date || ''
    };
  }

  function rowToClosing(row) {
    const legacy = row.legacy_payload && typeof row.legacy_payload === 'object' ? row.legacy_payload : {};
    return {
      ...legacy,
      date: row.date,
      closedAt: row.closed_at || legacy.closedAt || '',
      reopenedAt: row.reopened_at || legacy.reopenedAt || '',
      detailsV2: row.details_v2 || legacy.detailsV2 || null,
      deliverySnapshotV1: row.delivery_snapshot_v1 || legacy.deliverySnapshotV1 || null,
      updatedAt: row.updated_at || legacy.updatedAt || row.closed_at || ''
    };
  }

  // O Data API do Supabase pagina respostas em até 1.000 linhas por padrão.
  // Sem paginação, ao passar de 1.000 entregas o pull trazia apenas os registros
  // mais antigos e podia fazer as entregas recém-cadastradas "sumirem" da tela.
  async function fetchAllRemoteRows(table, orderBy = [], columns = '*') {
    const PAGE_SIZE = 500;
    const MAX_ROWS = 100000;
    const rows = [];

    for (let from = 0; from < MAX_ROWS; from += PAGE_SIZE) {
      let query = client
        .from(table)
        .select(columns)
        .eq('user_id', currentUser.id);

      for (const column of orderBy) {
        query = query.order(column, { ascending: true });
      }

      const { data, error } = await query.range(from, from + PAGE_SIZE - 1);
      if (error) throw error;

      const page = Array.isArray(data) ? data : [];
      rows.push(...page);

      if (page.length < PAGE_SIZE) return rows;
    }

    throw new Error(`Limite de segurança atingido ao carregar ${table}. A sincronização foi interrompida para evitar perda visual de dados.`);
  }

  async function fetchRemoteSnapshot(syncRevision = undefined) {
    // Capture this before reading the larger tables so a concurrent write
    // causes the next check to fetch a fresh snapshot.
    const remoteRevision = syncRevision === undefined ? await fetchRemoteSyncRevision() : syncRevision;
    const [settingsResult, couriersRows, deliveriesRows, closingsRows] = await Promise.all([
      client.from('app_settings').select('store_name,default_fee,next_delivery_code,active_business_date,updated_at').eq('user_id', currentUser.id).maybeSingle(),
      fetchAllRemoteRows('couriers', ['name', 'id'], 'id,name,phone,fee,active,created_at,updated_at'),
      fetchAllRemoteRows('deliveries', ['created_at', 'id'], REMOTE_DELIVERY_COLUMNS),
      fetchAllRemoteRows('daily_closings', ['date'], 'date,closed_at,reopened_at,details_v2,delivery_snapshot_v1,legacy_payload,updated_at')
    ]);

    if (settingsResult.error) throw settingsResult.error;

    const settingsRow = settingsResult.data;
    const snapshot = {
      settings: {
        ...db.settings,
        ...(settingsRow ? {
          storeName: settingsRow.store_name,
          defaultFee: Number(settingsRow.default_fee || 0),
          nextDeliveryCode: Number(settingsRow.next_delivery_code || 1),
          activeBusinessDate: settingsRow.active_business_date || ''
        } : {}),
        password: ''
      },
      couriers: couriersRows.map(rowToCourier),
      deliveries: deliveriesRows.map(rowToDelivery),
      closings: closingsRows.map(rowToClosing)
    };

    return {
      hasRemoteState: Boolean(settingsRow || snapshot.couriers.length || snapshot.deliveries.length || snapshot.closings.length),
      hasBusinessData: Boolean(snapshot.couriers.length || snapshot.deliveries.length || snapshot.closings.length),
      settingsUpdatedAt: settingsRow?.updated_at || '',
      syncRevision: remoteRevision,
      snapshot: window.XBDataBridge?.normalize ? window.XBDataBridge.normalize(snapshot) : snapshot
    };
  }

  async function fetchRemoteRowsByIds(table, keyColumn, ids, columns) {
    const rows = [];
    for (let start = 0; start < ids.length; start += SYNC_DELTA_PAGE_SIZE) {
      const result = await client
        .from(table)
        .select(columns)
        .eq('user_id', currentUser.id)
        .in(keyColumn, ids.slice(start, start + SYNC_DELTA_PAGE_SIZE));
      if (result.error) throw result.error;
      rows.push(...(result.data || []));
    }
    return rows;
  }

  async function fetchRemoteDelta(sinceRevision) {
    const { data, error } = await client.rpc('xb_get_sync_delta', {
      p_since_revision: Number(sinceRevision)
    });
    if (error) throw error;
    if (!data || typeof data !== 'object' || Array.isArray(data) || typeof data.reset_required !== 'boolean') return null;
    if (data.reset_required) return null;

    const upserts = data.upserts || {};
    const deletes = data.deletes || {};
    const validIds = value => Array.isArray(value)
      ? [...new Set(value.map(item => String(item ?? '')).filter(Boolean))]
      : null;
    const ids = {
      couriers: validIds(upserts.couriers),
      deliveries: validIds(upserts.deliveries),
      closings: validIds(upserts.daily_closings),
      deletedCouriers: validIds(deletes.couriers),
      deletedDeliveries: validIds(deletes.deliveries),
      deletedClosings: validIds(deletes.daily_closings)
    };
    if (Object.values(ids).some(value => value === null)) return null;
    const deltaSize = Object.values(ids).reduce((total, values) => total + values.length, 0);
    if (deltaSize > 2000 || data.revision === null || data.revision === undefined || !/^\d+$/.test(String(data.revision))) return null;

    const [settingsResult, courierRows, deliveryRows, closingRows] = await Promise.all([
      data.settings_changed
        ? client.from('app_settings').select('store_name,default_fee,next_delivery_code,active_business_date,updated_at').eq('user_id', currentUser.id).maybeSingle()
        : Promise.resolve({ data: null, error: null }),
      fetchRemoteRowsByIds('couriers', 'id', ids.couriers, 'id,name,phone,fee,active,created_at,updated_at'),
      fetchRemoteRowsByIds('deliveries', 'id', ids.deliveries, REMOTE_DELIVERY_COLUMNS),
      fetchRemoteRowsByIds('daily_closings', 'date', ids.closings, 'date,closed_at,reopened_at,details_v2,delivery_snapshot_v1,legacy_payload,updated_at')
    ]);
    if (settingsResult.error) throw settingsResult.error;

    return {
      revision: data.revision,
      settingsChanged: Boolean(data.settings_changed),
      settingsRow: settingsResult.data,
      upserts: {
        couriers: courierRows.map(rowToCourier),
        deliveries: deliveryRows.map(rowToDelivery),
        closings: closingRows.map(rowToClosing)
      },
      deletes: {
        couriers: ids.deletedCouriers,
        deliveries: ids.deletedDeliveries,
        closings: ids.deletedClosings
      }
    };
  }

  async function applyRemoteDelta(delta) {
    await reconcileClosedDayQueue(clone(queue), null);
    const snapshot = clone(db);
    snapshot.settings = snapshot.settings || {};
    ['couriers', 'deliveries', 'closings'].forEach(type => { snapshot[type] = snapshot[type] || []; });

    if (delta.settingsChanged && delta.settingsRow) {
      snapshot.settings = {
        ...snapshot.settings,
        storeName: delta.settingsRow.store_name,
        defaultFee: Number(delta.settingsRow.default_fee || 0),
        nextDeliveryCode: Number(delta.settingsRow.next_delivery_code || 1),
        activeBusinessDate: delta.settingsRow.active_business_date || ''
      };
      if (queue.settingsRev) {
        snapshot.settings.storeName = db.settings?.storeName;
        snapshot.settings.defaultFee = db.settings?.defaultFee;
      }
    }

    ['couriers', 'deliveries', 'closings'].forEach(type => {
      const keyField = type === 'closings' ? 'date' : 'id';
      const records = mapBy(snapshot[type], keyField);
      (delta.deletes[type] || []).forEach(key => {
        if (!queue.upserts[type][key]) delete records[key];
      });
      (delta.upserts[type] || []).forEach(remoteItem => {
        const key = String(remoteItem?.[keyField] ?? '');
        if (!key || queue.deletes[type][key]) {
          if (key) delete records[key];
          return;
        }
        const localItem = queue.upserts[type][key] ? currentRecord(type, key) : null;
        records[key] = clone(localItem || remoteItem);
      });
      snapshot[type] = Object.values(records);
    });

    snapshot.settings.password = '';
    suppressCloudPush = true;
    window.__xbApplyingRemoteSnapshot = true;
    try {
      const next = window.XBDataBridge?.normalize ? window.XBDataBridge.normalize(snapshot) : snapshot;
      if (next.settings) next.settings.password = '';
      if (!sameValue(db, next)) {
        db = next;
        save();
        if (typeof renderAll === 'function') renderAll();
      }
      trackedSnapshot = snapshotForDiff();
    } finally {
      suppressCloudPush = false;
      window.__xbApplyingRemoteSnapshot = false;
    }
    await window.XBLocalCache?.flush();
    if (!hasPending(queue)) state.lastError = '';
    rememberSyncRevision(delta.revision);
    rememberLocalSnapshot();
    fullSnapshotRequired = false;
  }

  async function applyRemoteSnapshot(snapshot, syncRevision = null) {
    await reconcileClosedDayQueue(clone(queue), snapshot);
    // Alterações feitas enquanto as consultas estavam em trânsito têm prioridade
    // até serem confirmadas. Inclui edições existentes e exclusões, não só novos IDs.
    snapshot = clone(snapshot);
    if (queue.settingsRev) {
      snapshot.settings = {
        ...snapshot.settings,
        storeName: db.settings?.storeName,
        defaultFee: db.settings?.defaultFee
      };
    }
    ['couriers', 'deliveries', 'closings'].forEach(type => {
      const keyField = type === 'closings' ? 'date' : 'id';
      const records = mapBy(snapshot[type], keyField);
      Object.keys(queue.upserts[type]).forEach(key => {
        const localItem = currentRecord(type, key);
        if (localItem) records[key] = clone(localItem);
      });
      Object.keys(queue.deletes[type]).forEach(key => { delete records[key]; });
      snapshot[type] = Object.values(records);
    });
    suppressCloudPush = true;
    window.__xbApplyingRemoteSnapshot = true;
    try {
      const next = window.XBDataBridge?.normalize ? window.XBDataBridge.normalize(snapshot) : snapshot;
      if (next.settings) next.settings.password = '';
      if (!sameValue(db, next)) {
        db = next;
        save();
        if (typeof renderAll === 'function') renderAll();
      }
      trackedSnapshot = snapshotForDiff();
    } finally {
      suppressCloudPush = false;
      window.__xbApplyingRemoteSnapshot = false;
    }
    await window.XBLocalCache?.flush();
    if (!hasPending(queue)) state.lastError = '';
    rememberSyncRevision(syncRevision);
    rememberLocalSnapshot();
    fullSnapshotRequired = false;
  }

  function recordTime(item, fallback = 0) {
    const candidates = [item?.updatedAt, item?.createdAt, item?.closedAt];
    for (const value of candidates) {
      const time = new Date(value || 0).getTime();
      if (Number.isFinite(time) && time > 0) return time;
    }
    return fallback;
  }

  function recordSignature(type, item) {
    if (!item) return '';
    if (type === 'couriers') return JSON.stringify({ id: item.id, name: item.name, phone: item.phone, fee: Number(item.fee || 0), active: item.active !== false });
    if (type === 'deliveries') return JSON.stringify({
      id: item.id, code: Number(item.code || 0), client: item.client || '', phone: item.phone || '', address: item.address || '', reference: item.reference || '',
      courierId: item.courierId || null, fee: Number(item.fee || 0), orderValue: Number(item.orderValue || 0), payment: item.payment || '', changeFor: item.changeFor ?? '',
      notes: item.notes || '', status: item.status || '', paymentConfirmedAt: item.paymentConfirmedAt || '',
      businessDate: item.businessDate || ''
    });
    const copy = clone(item);
    delete copy.updatedAt;
    return JSON.stringify(copy);
  }

  function queueLegacyReconciliation(remote) {
    if (!currentUser) return;
    const revision = newRevision();
    const localFallback = new Date(db.settings?.lastLocalMutationAt || 0).getTime() || 0;
    const remoteMaps = {
      couriers: mapBy(remote.couriers, 'id'),
      deliveries: mapBy(remote.deliveries, 'id'),
      closings: mapBy(remote.closings, 'date')
    };
    const localMaps = {
      couriers: mapBy(db.couriers, 'id'),
      deliveries: mapBy(db.deliveries, 'id'),
      closings: mapBy(db.closings, 'date')
    };

    ['couriers', 'deliveries', 'closings'].forEach(type => {
      Object.entries(localMaps[type]).forEach(([key, localItem]) => {
        const remoteItem = remoteMaps[type][key];
        if (!remoteItem) {
          markQueue(type, key, 'upserts', revision);
          return;
        }
        if (recordSignature(type, localItem) === recordSignature(type, remoteItem)) return;
        const localTime = recordTime(localItem, localFallback);
        const remoteTime = recordTime(remoteItem, 0);
        if (localTime >= remoteTime && localTime > 0) markQueue(type, key, 'upserts', revision);
      });
    });

    persistQueue();
  }

  function latestRemoteMutation(remote) {
    const times = [
      remote?.settingsUpdatedAt,
      ...(remote?.snapshot?.couriers || []).flatMap(item => [item?.updatedAt, item?.createdAt]),
      ...(remote?.snapshot?.deliveries || []).flatMap(item => [item?.updatedAt, item?.createdAt]),
      ...(remote?.snapshot?.closings || []).flatMap(item => [item?.updatedAt, item?.closedAt, item?.reopenedAt])
    ].map(value => new Date(value || 0).getTime()).filter(value => Number.isFinite(value) && value > 0);
    return times.length ? Math.max(...times) : 0;
  }

  function localMutationNeedsReconciliation(remote) {
    const localTime = new Date(db.settings?.lastLocalMutationAt || 0).getTime();
    const remoteTime = latestRemoteMutation(remote);
    if (!localTime) return false;
    return localTime > remoteTime + 250;
  }

  async function pullRemoteSnapshot(reason = 'remote') {
    if (pullInFlight) return pullInFlight;
    pullInFlight = receiveRemoteSnapshot(reason);
    try {
      return await pullInFlight;
    } finally {
      pullInFlight = null;
    }
  }

  async function receiveRemoteSnapshot(reason) {
    if (!currentUser || !client || !navigator.onLine) return false;
    // Um envio rejeitado não pode impedir a leitura dos fechamentos do banco.
    // As alterações ainda pendentes são mescladas, sem anunciar sucesso no envio.
    if (syncing || hasPending(queue)) await pushPendingChanges('antes-de-receber');
    let uploadError = state.lastError;

    try {
      const fetchVersion = localChangeVersion;
      const currentRemoteRevision = await fetchRemoteSyncRevision();
      const previousRemoteRevision = savedSyncRevision();
      if (!fullSnapshotRequired
        && currentRemoteRevision !== null
        && previousRemoteRevision !== null
        && currentRemoteRevision === previousRemoteRevision
        && localSnapshotMatchesLastSync()
        && reason !== 'conferencia') {
        state.lastError = hasPending(queue) ? (uploadError || state.lastError || 'Alterações aguardando envio') : '';
        state.connected = !state.lastError;
        state.lastSyncAt = nowIso();
        safeSet(LAST_SYNC_KEY, state.lastSyncAt);
        updateCloudStatus(state.lastError ? 'Conectado · alterações aguardando envio' : 'Conectado');
        return !state.lastError;
      }

      if (!fullSnapshotRequired
        && reason !== 'conferencia'
        && !safeGet(LEGACY_DIRTY_KEY)
        && !hasPending(queue)
        && localSnapshotMatchesLastSync()
        && currentRemoteRevision !== null
        && previousRemoteRevision !== null
        && currentRemoteRevision !== previousRemoteRevision) {
        try {
          const delta = await fetchRemoteDelta(previousRemoteRevision);
          if (delta) {
            if (fetchVersion !== localChangeVersion && !hasPending(queue)) {
              schedulePull('leitura-desatualizada');
              return false;
            }
            await applyRemoteDelta(delta);
            const syncedAt = nowIso();
            state.lastError = hasPending(queue) ? (uploadError || state.lastError) : '';
            state.connected = !state.lastError;
            state.lastSyncAt = syncedAt;
            safeSet(LAST_SYNC_KEY, syncedAt);
            updateCloudStatus(state.lastError ? 'Dados recebidos · alterações aguardando envio' : (hasPending(queue) ? 'Conectado · alterações aguardando envio' : 'Conectado'));
            window.dispatchEvent(new CustomEvent('xb:cloud-pulled', { detail: { reason, syncedAt, incremental: true } }));
            return !state.lastError;
          }
        } catch (deltaError) {
          console.warn('[X-Burguer] Atualização incremental indisponível; conferindo os dados completos.', deltaError);
        }
      }

      let remote = await fetchRemoteSnapshot(currentRemoteRevision);
      if (fetchVersion !== localChangeVersion && !hasPending(queue)) {
        // Outro envio terminou depois que a leitura começou: não aplique essa
        // resposta antiga por cima de dados já confirmados em outro pedido.
        schedulePull('leitura-desatualizada');
        return false;
      }

      // Defesa contra o caso mais perigoso: um pull chega logo depois de uma
      // gravação local, antes que a fila tenha sido reconhecida. Se a alteração
      // local for mais nova que o snapshot remoto, ela é conciliada primeiro.
      if (!hasPending(queue) && localMutationNeedsReconciliation(remote)) {
        queueLegacyReconciliation(remote.snapshot);
        if (hasPending(queue)) {
          const sent = await pushPendingChanges('protecao-pos-gravacao');
          if (!sent) uploadError = state.lastError;
          remote = await fetchRemoteSnapshot();
        }
      }

      if (!remote.hasRemoteState && localHasMeaningfulData()) return false;

      await applyRemoteSnapshot(remote.snapshot, remote.syncRevision);
      const syncedAt = nowIso();
      state.lastError = hasPending(queue) ? (uploadError || state.lastError) : '';
      state.connected = !state.lastError;
      state.lastSyncAt = syncedAt;
      safeSet(LAST_SYNC_KEY, syncedAt);
      updateCloudStatus(state.lastError ? 'Dados recebidos · alterações aguardando envio' : (hasPending(queue) ? 'Conectado · alterações aguardando envio' : 'Conectado'));
      window.dispatchEvent(new CustomEvent('xb:cloud-pulled', { detail: { reason, syncedAt } }));
      return !state.lastError;
    } catch (error) {
      fullSnapshotRequired = true;
      state.connected = false;
      state.lastError = String(error?.message || error);
      console.error('[X-Burguer] Falha ao receber dados do Supabase:', error);
      updateCloudStatus(navigator.onLine ? 'Falha ao receber dados · usando cache local' : 'Offline · usando dados locais');
      return false;
    }
  }

  function schedulePush(reason = 'save') {
    if (!currentUser || suppressCloudPush || config.autoSync === false) return;
    clearTimeout(syncTimer);
    syncTimer = setTimeout(() => pushPendingChanges(reason), 500);
  }

  function schedulePull(reason = 'realtime') {
    if (!currentUser || suppressCloudPush || !navigator.onLine) return;
    clearTimeout(pullTimer);
    pullTimer = setTimeout(() => pullRemoteSnapshot(reason), 650);
  }

  function installSaveBridge() {
    if (window.__xbCloudV2SaveWrapped) return;
    window.__xbCloudV2SaveWrapped = true;
    const localSave = save;
    trackedSnapshot = snapshotForDiff();

    save = function xbCloudV2AwareSave() {
      const before = trackedSnapshot || snapshotForDiff();
      localSave();
      const after = snapshotForDiff();
      if (!suppressCloudPush && currentUser) {
        localChangeVersion += 1;
        db.settings = db.settings || {};
        db.settings.lastLocalMutationAt = nowIso();
        localSave();
        queueDiff(before, snapshotForDiff());
        schedulePush('save');
      }
      trackedSnapshot = snapshotForDiff();
    };
  }

  async function firstSync() {
    updateCloudStatus('Verificando banco...');
    const currentRemoteRevision = await fetchRemoteSyncRevision();
    const previousRemoteRevision = savedSyncRevision();
    if (!hasPending(queue)
      && !fullSnapshotRequired
      && !safeGet(LEGACY_DIRTY_KEY)
      && currentRemoteRevision !== null
      && currentRemoteRevision === savedSyncRevision()
      && localSnapshotMatchesLastSync()) {
      state.lastError = '';
      state.connected = true;
      state.lastSyncAt = nowIso();
      safeSet(LAST_SYNC_KEY, state.lastSyncAt);
      updateCloudStatus('Conectado · dados locais atualizados');
      return;
    }

    if (!hasPending(queue)
      && !fullSnapshotRequired
      && !safeGet(LEGACY_DIRTY_KEY)
      && currentRemoteRevision !== null
      && previousRemoteRevision !== null
      && currentRemoteRevision !== previousRemoteRevision
      && localSnapshotMatchesLastSync()) {
      try {
        const delta = await fetchRemoteDelta(previousRemoteRevision);
        if (delta) {
          await applyRemoteDelta(delta);
          state.lastError = '';
          state.connected = true;
          state.lastSyncAt = nowIso();
          safeSet(LAST_SYNC_KEY, state.lastSyncAt);
          updateCloudStatus('Conectado · alterações recentes recebidas');
          return;
        }
      } catch (deltaError) {
        console.warn('[X-Burguer] Atualização incremental indisponível; iniciando conferência completa.', deltaError);
      }
    }

    const remote = await fetchRemoteSnapshot(currentRemoteRevision);

    if (hasPending(queue)) {
      await pushPendingChanges('recuperacao-offline');
      const refreshed = await fetchRemoteSnapshot();
      await applyRemoteSnapshot(refreshed.snapshot, refreshed.syncRevision);
      return;
    }

    const legacyDirty = Boolean(safeGet(LEGACY_DIRTY_KEY));
    if (legacyDirty && localHasMeaningfulData()) {
      queueLegacyReconciliation(remote.snapshot);
      if (hasPending(queue)) {
        await pushPendingChanges('transicao-sincronizacao-v2');
      }
      if (!hasPending(queue)) safeRemove(LEGACY_DIRTY_KEY);
      const refreshed = await fetchRemoteSnapshot();
      await applyRemoteSnapshot(refreshed.snapshot, refreshed.syncRevision);
      return;
    }

    if (!remote.hasBusinessData && localHasMeaningfulData() && config.autoMigrateLocalData !== false) {
      const backupKey = preMigrationKey();
      if (backupKey && !safeGet(backupKey)) {
        const safeDb = clone(db);
        if (safeDb.settings) safeDb.settings.password = '';
        safeSet(backupKey, JSON.stringify({ savedAt: nowIso(), db: safeDb }));
      }
      queueFullLocalSnapshot();
      await pushPendingChanges('migracao-inicial');
      if (hasPending(queue)) throw new Error('Migração inicial incompleta');
      const refreshed = await fetchRemoteSnapshot();
      await applyRemoteSnapshot(refreshed.snapshot, refreshed.syncRevision);
      notify('Dados deste aparelho enviados para o banco online.');
      return;
    }

    if (remote.hasRemoteState) {
      await applyRemoteSnapshot(remote.snapshot, remote.syncRevision);
      return;
    }

    queue.settingsRev = newRevision();
    persistQueue();
    await pushPendingChanges('inicializacao');
    const initialized = await fetchRemoteSnapshot();
    await applyRemoteSnapshot(initialized.snapshot, initialized.syncRevision);
  }

  function subscribeRealtime() {
    if (!config.realtime || !currentUser || !client || !navigator.onLine) return;
    if (realtimeChannel) client.removeChannel(realtimeChannel).catch(() => {});

    const tables = syncRevisionSupported
      ? ['sync_state']
      : ['app_settings', 'couriers', 'deliveries', 'daily_closings'];
    let channel = client.channel(`xb-sync-v2-${currentUser.id}`);
    tables.forEach(table => {
      channel = channel.on('postgres_changes', {
        event: '*', schema: 'public', table, filter: `user_id=eq.${currentUser.id}`
      }, payload => {
        const eventRevision = payload?.new?.revision;
        if (table === 'sync_state'
          && eventRevision !== null
          && eventRevision !== undefined
          && String(eventRevision) === savedSyncRevision()) return;
        schedulePull(syncRevisionSupported ? 'revision' : table);
      });
    });
    realtimeChannel = channel.subscribe();
  }

  function canUseOfflineSession(user) {
    return Boolean(user?.id && safeGet(VALIDATED_USER_KEY) === user.id);
  }

  async function activateSession(user, source = 'session') {
    if (currentUser?.id && currentUser.id !== user?.id) fullSnapshotRequired = true;
    currentUser = user;
    queue = loadQueue(user.id);
    trackedSnapshot = snapshotForDiff();
    try { sessionStorage.setItem(SESSION_KEY, '1'); } catch {}
    persistQueue();

    if (!navigator.onLine) {
      if (!canUseOfflineSession(user)) {
        showLoginOnly();
        updateCloudStatus('Offline · conecte à internet para validar o acesso');
        return false;
      }
      state.connected = false;
      updateCloudStatus('Offline · usando dados locais');
      if (typeof showApp === 'function') showApp();
      window.dispatchEvent(new CustomEvent('xb:cloud-ready', { detail: { userId: user.id, source, offline: true } }));
      return true;
    }

    state.syncing = true;
    updateCloudStatus('Conectado · sincronizando');
    try {
      await firstSync();
      if (!hasPending(queue) && !state.lastError) {
        state.lastSyncAt = nowIso();
        safeSet(LAST_SYNC_KEY, state.lastSyncAt);
      }
      safeSet(VALIDATED_USER_KEY, user.id);
      state.connected = !state.lastError;
      state.syncing = false;
      updateCloudStatus(state.lastError ? 'Dados recebidos · alterações aguardando envio' : (hasPending(queue) ? 'Conectado · alterações aguardando envio' : 'Conectado'));
      subscribeRealtime();
      if (typeof showApp === 'function') showApp();
      window.dispatchEvent(new CustomEvent('xb:cloud-ready', { detail: { userId: user.id, source, offline: false } }));
      return true;
    } catch (error) {
      state.syncing = false;
      console.error('[X-Burguer] Falha ao ativar sessão online:', error);
      if (canUseOfflineSession(user)) {
        state.connected = false;
        state.lastError = String(error?.message || error);
        updateCloudStatus('Banco temporariamente indisponível · usando cache local');
        if (typeof showApp === 'function') showApp();
        return true;
      }
      throw error;
    }
  }

  function showLoginOnly() {
    try { sessionStorage.removeItem(SESSION_KEY); } catch {}
    document.getElementById('appView')?.classList.add('hidden');
    document.getElementById('loginView')?.classList.remove('hidden');
    document.getElementById('loginForm')?.classList.remove('hidden');
    document.getElementById('passwordRecoveryForm')?.classList.add('hidden');
    passwordRecoveryPending = false;
    passwordRecoveryUser = null;
  }

  function showPasswordRecoveryForm(user) {
    passwordRecoveryPending = true;
    passwordRecoveryUser = user || passwordRecoveryUser;
    document.getElementById('appView')?.classList.add('hidden');
    document.getElementById('loginView')?.classList.remove('hidden');
    document.getElementById('loginForm')?.classList.add('hidden');
    document.getElementById('passwordRecoveryForm')?.classList.remove('hidden');
    if (passwordRecoveryUser?.email) {
      const email = document.getElementById('loginEmail');
      if (email) email.value = passwordRecoveryUser.email;
    }
    document.getElementById('recoveryPassword')?.focus();
  }

  function clearAuthCallbackUrl() {
    try {
      const url = new URL(window.location.href);
      ['code', 'token_hash', 'type', 'error', 'error_code', 'error_description', 'sb'].forEach(key => url.searchParams.delete(key));
      url.hash = '';
      window.history.replaceState(window.history.state, '', `${url.pathname}${url.search}`);
    } catch {}
  }

  function recoveryRedirectUrl() {
    const url = new URL('./', window.location.href);
    url.search = '';
    url.hash = '';
    return url.toString();
  }

  function recoveryFailureMessage(error) {
    const code = String(error?.code || '').toLowerCase();
    const status = Number(error?.status || 0);
    const detail = String(error?.message || '').toLowerCase();

    if (status === 429 || /rate.?limit|too many requests/.test(detail)) {
      return 'Muitos pedidos de recuperação. Aguarde alguns minutos e tente novamente.';
    }
    if (/redirect.*(url|allow)|not.*allow.*redirect|redirect.*not.*allowed/.test(detail)) {
      return 'O Supabase ainda não autorizou o endereço do aplicativo. Em Authentication → URL Configuration, confira o Site URL e as Redirect URLs do GitHub Pages.';
    }
    if (code === 'weak_password' || /password.*(weak|short)|at least \d+ characters/.test(detail)) {
      return 'A senha precisa ser mais forte. Use pelo menos 8 caracteres e tente novamente.';
    }
    if (/otp_expired|expired|invalid.*token|session.*missing/.test(`${code} ${detail}`)) {
      return 'Este link expirou ou já foi usado. Solicite uma nova redefinição de senha.';
    }
    if (status === 0 || status >= 500 || /failed to fetch|network|timed out|timeout|load failed|aborterror/.test(detail)) {
      return 'Não foi possível conectar ao serviço de acesso. Confira a internet e tente novamente.';
    }
    return 'Não foi possível concluir a recuperação. Solicite um novo link e tente novamente.';
  }

  function loginFailureMessage(error) {
    const code = String(error?.code || '').toLowerCase();
    const status = Number(error?.status || 0);
    const detail = String(error?.message || '').toLowerCase();

    if (code === 'email_not_confirmed' || /email.*not.*confirm|confirm.*email/.test(detail)) {
      return 'Confirme seu e-mail antes de entrar.';
    }
    if (code === 'invalid_credentials' || /invalid login credentials/.test(detail)) {
      return 'O Supabase recusou este e-mail e senha. Confira os dados ou use “Esqueci minha senha”.';
    }
    if (status === 429 || /rate.?limit|too many requests/.test(detail)) {
      return 'Muitas tentativas seguidas. Aguarde alguns minutos e tente novamente.';
    }
    if (status === 0 || status >= 500 || /failed to fetch|network|timed out|timeout|load failed|aborterror/.test(detail)) {
      return 'Não foi possível conectar ao serviço de acesso. Confira a internet e tente novamente.';
    }
    return 'Não foi possível validar o acesso agora. Isso não confirma que a senha esteja incorreta. Confira a conexão e tente novamente.';
  }

  function installAuthBridge() {
    const loginForm = document.getElementById('loginForm');
    const recoveryForm = document.getElementById('passwordRecoveryForm');

    document.getElementById('forgotPasswordBtn')?.addEventListener('click', async event => {
      event.preventDefault();
      if (!client) {
        notify('O serviço de acesso ainda está iniciando. Aguarde alguns segundos e tente novamente.', 'error');
        return;
      }
      if (!navigator.onLine) {
        notify('Conecte à internet para receber o link de recuperação.', 'error');
        return;
      }

      const emailInput = document.getElementById('loginEmail');
      if (!emailInput?.reportValidity()) return;
      const button = event.currentTarget;
      button.disabled = true;
      try {
        const { error } = await client.auth.resetPasswordForEmail(emailInput.value.trim(), {
          redirectTo: recoveryRedirectUrl()
        });
        if (error) throw error;
        notify('Se este e-mail estiver cadastrado, enviaremos um link para redefinir a senha. Confira também a caixa de spam.');
      } catch (error) {
        console.warn('[X-Burguer] Falha ao solicitar recuperação de senha.', {
          status: Number(error?.status || 0),
          code: String(error?.code || '')
        });
        notify(recoveryFailureMessage(error), 'error');
      } finally {
        button.disabled = false;
      }
    });

    recoveryForm?.addEventListener('submit', async event => {
      if (!client) return;
      event.preventDefault();
      event.stopImmediatePropagation();

      const password = document.getElementById('recoveryPassword')?.value || '';
      const confirmation = document.getElementById('recoveryPasswordConfirm')?.value || '';
      if (password !== confirmation) {
        notify('As senhas não coincidem. Confira os dois campos.', 'error');
        document.getElementById('recoveryPasswordConfirm')?.focus();
        return;
      }
      if (!navigator.onLine) {
        notify('Conecte à internet para salvar a nova senha.', 'error');
        return;
      }

      const submit = recoveryForm.querySelector('button[type="submit"]');
      if (submit) submit.disabled = true;
      try {
        const { error } = await client.auth.updateUser({ password });
        if (error) throw error;

        const email = passwordRecoveryUser?.email || document.getElementById('loginEmail')?.value || '';
        try {
          const { error: signOutError } = await client.auth.signOut({ scope: 'local' });
          if (signOutError) console.warn('[X-Burguer] Não foi possível encerrar a sessão de recuperação local.');
        } catch {
          console.warn('[X-Burguer] Não foi possível encerrar a sessão de recuperação local.');
        }
        passwordRecoveryPending = false;
        passwordRecoveryUser = null;
        clearAuthCallbackUrl();
        showLoginOnly();
        if (email) document.getElementById('loginEmail').value = email;
        document.getElementById('recoveryPassword').value = '';
        document.getElementById('recoveryPasswordConfirm').value = '';
        notify('Senha atualizada. Entre com o e-mail e a nova senha.');
      } catch (error) {
        console.warn('[X-Burguer] Falha ao salvar a nova senha.', {
          status: Number(error?.status || 0),
          code: String(error?.code || '')
        });
        notify(recoveryFailureMessage(error), 'error');
      } finally {
        if (submit) submit.disabled = false;
      }
    });

    document.getElementById('cancelPasswordRecovery')?.addEventListener('click', async () => {
      try { await client?.auth.signOut({ scope: 'local' }); } catch {}
      clearAuthCallbackUrl();
      showLoginOnly();
      notify('Você voltou ao login. Para trocar a senha depois, solicite um novo link.');
    });

    loginForm?.addEventListener('submit', async event => {
      if (!client) return;
      event.preventDefault();
      event.stopImmediatePropagation();

      if (!navigator.onLine) {
        notify('Conecte à internet para entrar no sistema.', 'error');
        return;
      }

      const email = document.getElementById('loginEmail')?.value.trim() || '';
      const password = document.getElementById('loginPassword')?.value || '';
      const submit = loginForm.querySelector('button[type="submit"]');
      if (submit) submit.disabled = true;
      updateCloudStatus('Autenticando...');

      try {
        let user;
        try {
          const { data, error } = await client.auth.signInWithPassword({ email, password });
          if (error) throw error;
          if (!data?.user) {
            const missingUser = new Error('A resposta de autenticação não trouxe um usuário.');
            missingUser.code = 'missing_user';
            missingUser.status = 200;
            throw missingUser;
          }
          user = data.user;
        } catch (error) {
          console.warn('[X-Burguer] Falha ao autenticar no Supabase.', {
            status: Number(error?.status || 0),
            code: String(error?.code || '')
          });
          updateCloudStatus('Conectado · login necessário');
          notify(loginFailureMessage(error), 'error');
          return;
        }

        if (document.getElementById('rememberLogin')?.checked) safeSet(LOGIN_EMAIL_KEY, email);
        else safeRemove(LOGIN_EMAIL_KEY);

        try {
          const activated = await activateSession(user, 'login');
          if (activated) {
            notify('Login conectado ao banco online.');
          } else {
            updateCloudStatus('Acesso validado · sincronização pendente');
            notify('Acesso validado, mas a sincronização não começou. Conecte à internet e tente novamente.', 'error');
          }
        } catch (error) {
          console.warn('[X-Burguer] Acesso validado, mas a sincronização inicial falhou.', {
            status: Number(error?.status || 0),
            code: String(error?.code || '')
          });
          state.connected = false;
          state.syncing = false;
          state.lastError = String(error?.message || 'Falha ao iniciar a sincronização.');
          updateCloudStatus('Acesso validado · sincronização pendente');
          notify('A senha foi aceita. A falha aconteceu ao sincronizar com o banco; não altere a senha por isso. Tente novamente quando a conexão estiver estável.', 'error');
        }
      } finally {
        if (submit) submit.disabled = false;
      }
    }, true);

    document.getElementById('logoutBtn')?.addEventListener('click', async event => {
      if (!client) return;
      event.preventDefault();
      event.stopImmediatePropagation();
      try {
        if (realtimeChannel) await client.removeChannel(realtimeChannel);
      } catch {}
      try { await client.auth.signOut(); } catch {}
      safeRemove(AUTH_STORAGE_KEY);
      currentUser = null;
      queue = emptyQueue();
      try { sessionStorage.removeItem(SESSION_KEY); } catch {}
      location.reload();
    }, true);
  }

  async function recoverOnline() {
    if (!client) return;
    updateCloudStatus('Reconectando ao banco...');
    const { data } = await client.auth.getSession();
    const user = data?.session?.user;
    if (!user) {
      currentUser = null;
      showLoginOnly();
      state.connected = false;
      updateCloudStatus('Conectado · faça login');
      return;
    }
    if (!currentUser || currentUser.id !== user.id) {
      await activateSession(user, 'online-restored');
      return;
    }
    await pushPendingChanges('online');
    await pullRemoteSnapshot('online');
    subscribeRealtime();
    safeSet(VALIDATED_USER_KEY, user.id);
  }

  async function healthCheck() {
    if (!currentUser || !navigator.onLine || document.hidden || pushInFlight || pullInFlight) return;
    const checkedAt = Date.now();
    if (checkedAt - lastHealthCheckAt < HEALTH_CHECK_THROTTLE_MS) return;
    lastHealthCheckAt = checkedAt;
    try {
      // Reconcilia também após suspensão do notebook ou perda silenciosa do realtime.
      await pullRemoteSnapshot('verificacao');
    } catch (error) {
      state.connected = false;
      state.lastError = String(error?.message || error);
      updateCloudStatus('Reconexão pendente · alterações preservadas');
    }
  }

  async function boot() {
    state.configured = isConfigured();
    ensureCloudRows();

    if (!state.configured) {
      updateCloudStatus('Aguardando configuração do Supabase');
      window.XBCloud = { state, configured: false };
      return;
    }

    updateCloudStatus('Conectando...');
    await loadSupabaseLibrary();
    client = window.supabase.createClient(config.projectUrl, config.publishableKey, {
      ...(window.XBCloudTransport?.fetch ? { global: { fetch: window.XBCloudTransport.fetch } } : {}),
      auth: {
        storageKey: AUTH_STORAGE_KEY,
        persistSession: true,
        autoRefreshToken: true,
        detectSessionInUrl: true
      }
    });

    client.auth.onAuthStateChange((event, session) => {
      if (event === 'PASSWORD_RECOVERY') {
        passwordRecoveryEventSeen = true;
        showPasswordRecoveryForm(session?.user);
        clearAuthCallbackUrl();
        updateCloudStatus('Defina uma nova senha');
        return;
      }
      if (event === 'SIGNED_OUT') {
        currentUser = null;
        queue = emptyQueue();
        showLoginOnly();
        updateCloudStatus('Conectado · faça login');
      }
    });

    window.XBCloud = {
      state,
      configured: true,
      get client() { return client; },
      syncNow: () => pushPendingChanges('manual'),
      pullNow: () => pullRemoteSnapshot('manual'),
      deleteDelivery: id => deleteDeliveryAuthoritatively(id),
      recoveryData: () => clone(recoveryData()),
      get pendingChanges() { return pendingCount(queue); }
    };

    installSaveBridge();
    installAuthBridge();
    setInterval(healthCheck, HEALTH_CHECK_INTERVAL_MS);
    document.addEventListener('visibilitychange', () => { if (!document.hidden) healthCheck(); });
    window.addEventListener('focus', healthCheck);

    window.addEventListener('online', () => recoverOnline().catch(error => {
      console.error('[X-Burguer] Falha ao recuperar conexão:', error);
      state.connected = false;
      state.lastError = String(error?.message || error);
      updateCloudStatus('Falha ao reconectar · alterações preservadas');
    }));
    window.addEventListener('offline', () => {
      state.connected = false;
      updateCloudStatus(hasPending(queue) ? 'Offline · alterações guardadas no aparelho' : 'Offline · usando dados locais');
    });

    const { data, error } = await client.auth.getSession();
    if (error) console.warn('[X-Burguer] Sessão Supabase:', error);
    if (authCallbackParams.errorCode) {
      clearAuthCallbackUrl();
      notify(recoveryFailureMessage({ code: authCallbackParams.errorCode }), 'error');
    }
    if (passwordRecoveryPending) {
      if (passwordRecoveryEventSeen && data?.session?.user) {
        showPasswordRecoveryForm(data.session.user);
        clearAuthCallbackUrl();
        updateCloudStatus('Defina uma nova senha');
      } else {
        clearAuthCallbackUrl();
        passwordRecoveryPending = false;
        notify(recoveryFailureMessage({ code: authCallbackParams.errorCode || 'otp_expired' }), 'error');
      }
      if (passwordRecoveryEventSeen) return;
    }
    if (data?.session?.user) {
      await activateSession(data.session.user, 'restored-session');
    } else {
      showLoginOnly();
      updateCloudStatus('Conectado · faça login');
    }
  }

  boot().catch(error => {
    console.error('[X-Burguer] Não foi possível iniciar o banco online:', error);
    state.connected = false;
    state.lastError = String(error?.message || error);
    showLoginOnly();
    updateCloudStatus('Banco online indisponível · tente novamente');
    window.XBCloud = window.XBCloud || { state, configured: isConfigured(), error: state.lastError };
  });
})();
