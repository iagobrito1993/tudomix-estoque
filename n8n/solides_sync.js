// Tudo Mix · Ponto Sólides → ADM TudoMix (nó Code do n8n, "Run Once for All Items")
const cfg = $('Configuração').first().json;
const SB = cfg.supabase_url, KEY = cfg.supabase_key, CHAVE = cfg.chave_n8n;
const DIAS = Number(cfg.dias_para_tras || 3);
const http = (o) => this.helpers.httpRequest({ json: true, timeout: 60000, ...o });
const rpc = (fn, body) => http({ method: 'POST', url: `${SB}/rest/v1/rpc/${fn}`, headers: { apikey: KEY, Authorization: `Bearer ${KEY}`, 'Content-Type': 'application/json' }, body });

// período: hoje e os N dias anteriores (horário de Brasília)
const agoraBR = new Date(Date.now() - 3 * 3600e3);
const ymd = (d) => d.toISOString().slice(0, 10);
const ate = ymd(agoraBR);
const de = ymd(new Date(agoraBR.getTime() - DIAS * 86400e3));

const conf = await rpc('solides_n8n_config', { p_chave: CHAVE });
if (!conf || !conf.token) throw new Error('Token da Sólides não cadastrado no site (ADM TudoMix → Ponto → Integração Sólides).');
if (conf.ativo === false) return [{ json: { pulado: 'integração desativada no site' } }];
const tk = String(conf.token).trim();
const AUTH = /^(basic|bearer)\s/i.test(tk) ? tk : `Basic ${tk}`;
const H = { Authorization: AUTH, Accept: 'application/json' };

const lista = (r) => Array.isArray(r) ? r : (r && (r.content || r.data || r.items || r.punches || r.records)) || [];
async function tentar(urls) {
  let ultimo;
  for (const u of urls) {
    try { return { r: await http({ method: 'GET', url: u, headers: H }), url: u }; }
    catch (e) { ultimo = `${u} → ${(e.httpCode || e.statusCode || '')} ${(e.message || '').slice(0, 200)}`; }
  }
  throw new Error(ultimo);
}

try {
  // 1) colaboradores
  const colabs = [];
  for (let page = 0; page < 50; page++) {
    const { r } = await tentar([
      `https://employer.tangerino.com.br/employee/find-all?page=${page}&size=100&showFired=0`,
      `https://employer.tangerino.com.br/employee/find-all?page=${page}&size=100`,
    ]);
    const L = lista(r);
    L.forEach(e => { if (!e.fired && e.recordsPunch !== false) colabs.push({ id: e.id, nome: e.socialName || e.name, externalId: e.externalId || null }); });
    if (!L.length || r.last === true || (r.totalPages != null && page >= r.totalPages - 1)) break;
  }

  // 2) marcações de cada um
  const ini = new Date(`${de}T00:00:00-03:00`), fim = new Date(`${ate}T23:59:59-03:00`);
  const s = (d) => Math.floor(d.getTime() / 1000), ms = (d) => d.getTime();
  const pad = (n) => String(n).padStart(2, '0');
  // converte qualquer formato de data da Sólides para {data:'AAAA-MM-DD', hora:'HH:MM'} no horário de Brasília
  function quando(v) {
    if (v == null || v === '') return null;
    if (typeof v === 'number' || /^\d{10,13}$/.test(String(v))) {
      let n = Number(v); if (n < 1e12) n *= 1000;
      const d = new Date(n - 3 * 3600e3);
      return { data: d.toISOString().slice(0, 10), hora: `${pad(d.getUTCHours())}:${pad(d.getUTCMinutes())}` };
    }
    const t = String(v);
    if (/[zZ]$|[+-]\d\d:?\d\d$/.test(t)) return quando(new Date(t).getTime());
    const m = t.match(/(\d{4})-(\d{2})-(\d{2})[T ](\d{2}):(\d{2})/);
    if (m) return { data: `${m[1]}-${m[2]}-${m[3]}`, hora: `${m[4]}:${m[5]}` };
    const b = t.match(/(\d{2})\/(\d{2})\/(\d{4})\s+(\d{2}):(\d{2})/);
    if (b) return { data: `${b[3]}-${b[2]}-${b[1]}`, hora: `${b[4]}:${b[5]}` };
    return null;
  }
  const INI = ['startDate', 'dateIn', 'entryDate', 'start', 'dateTimeIn'];
  const FIM = ['endDate', 'dateOut', 'exitDate', 'end', 'dateTimeOut'];
  const UNICO = ['date', 'punchDate', 'dateTime', 'datetime', 'registerDate', 'time'];
  const dias = {};
  let urlOk = null; const erros = [];
  for (const c of colabs) {
    const urls = [
      `https://apis.tangerino.com.br/punch/v2/punches/employees/${c.id}?startDate=${s(ini)}&endDate=${s(fim)}`,
      `https://apis.tangerino.com.br/punch/v2/punches/employees/${c.id}?startDate=${ms(ini)}&endDate=${ms(fim)}`,
      `https://api.tangerino.com.br/api/punch/?employeeId=${c.id}&startDate=${ms(ini)}&endDate=${ms(fim)}&page=0&size=200`,
    ];
    const ordem = urlOk != null ? [urls[urlOk], ...urls.filter((_, i) => i !== urlOk)] : urls;
    let res;
    try { res = await tentar(ordem); } catch (e) { erros.push(`${c.nome}: ${e.message}`); continue; }
    urlOk = urls.indexOf(res.url);
    for (const p of lista(res.r)) {
      if (p.canceled || p.cancelled || p.deleted) continue;
      const marcas = [];
      const pega = (k) => { for (const f of k) if (p[f] != null) return quando(p[f]); return null; };
      const a = pega(INI), b = pega(FIM);
      if (a) marcas.push(a); if (b) marcas.push(b);
      if (!a && !b) { const u = pega(UNICO); if (u) marcas.push(u); }
      const base = a || marcas[0]; if (!base) continue;
      for (const m of marcas) {
        const dia = (a && b) ? a.data : m.data; // par entrada/saída conta no dia da entrada
        if (dia < de || dia > ate) continue;
        const k = `${c.id}|${dia}`;
        dias[k] = dias[k] || { solides_id: c.id, data: dia, marcas: [], bruto: [] };
        if (!dias[k].marcas.includes(m.hora)) dias[k].marcas.push(m.hora);
      }
      const k0 = `${c.id}|${base.data}`;
      if (dias[k0]) dias[k0].bruto.push(p);
    }
  }
  if (colabs.length && erros.length === colabs.length) throw new Error('Não consegui ler as marcações de nenhum colaborador. ' + erros[0]);
  const P = Object.values(dias).map(d => ({ ...d, marcas: d.marcas.sort() }));
  const r = await rpc('solides_n8n_importar', { p_chave: CHAVE, p_de: de, p_ate: ate, p_colabs: colabs, p_dias: P, p_erro: null });
  return [{ json: { de, ate, colaboradores: colabs.length, dias: P.length, url_ponto: urlOk, erros, ...r } }];
} catch (e) {
  await rpc('solides_n8n_importar', { p_chave: CHAVE, p_de: de, p_ate: ate, p_colabs: null, p_dias: null, p_erro: String(e.message || e) });
  throw e;
}
