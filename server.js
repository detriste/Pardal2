/* ============================================================================
   FarmaGest - servidor (Node.js + Express + MySQL)

   O navegador não consegue falar direto com o MySQL. Este arquivo faz a ponte:
   ele conecta no banco "farmagest" e entrega os dados para o index.html por /api.

   Como rodar:
     1. Execute o script farmagest_mysql.sql no MySQL Workbench (cria o banco).
     2. Ajuste a senha em DB_CONFIG abaixo (ou use variáveis de ambiente).
     3. No terminal, na pasta do projeto:
          npm install
          npm start
     4. Abra http://localhost:3000
   ============================================================================ */

const express = require('express');
const mysql = require('mysql2/promise');
const path = require('path');

// ---------------------------------------------------------------------------
// INFORMAÇÕES DO BANCO DE DADOS  <<< edite aqui
// ---------------------------------------------------------------------------
const DB_CONFIG = {
  host:     process.env.DB_HOST     || 'localhost',
  port:     Number(process.env.DB_PORT || 3306),
  user:     process.env.DB_USER     || 'root',
  password: process.env.DB_PASSWORD || 'root',
  database: process.env.DB_NAME     || 'farmagest',
};
const PORT = Number(process.env.PORT || 3000);

const pool = mysql.createPool({
  ...DB_CONFIG,
  charset: 'utf8mb4',
  dateStrings: true,          // DATE volta como 'AAAA-MM-DD', como o front espera
  waitForConnections: true,
  connectionLimit: 10,
});

const app = express();
app.use(express.json());

// Serve só os arquivos do front (nunca este arquivo, que contém a senha).
app.get('/', (_req, res) => res.sendFile(path.join(__dirname, 'index.html')));
app.get('/index.html', (_req, res) => res.sendFile(path.join(__dirname, 'index.html')));
app.get('/styles.css', (_req, res) => res.sendFile(path.join(__dirname, 'styles.css')));

const h = (fn) => (req, res, next) => fn(req, res, next).catch(next);
const httpErr = (statusCode, message) => Object.assign(new Error(message), { statusCode });
const str = (v) => (v == null ? '' : String(v).trim());
const nul = (v) => (str(v) === '' ? null : str(v));
const int = (v) => parseInt(v, 10);

// ---------------------------------------------------------------------------
// Medicamentos
// ---------------------------------------------------------------------------
const mapMed = (r) => ({
  id: String(r.id),
  nome: r.nome,
  un: r.unidade,
  lote: r.lote,
  val: r.validade,
  base: r.estoque_inicial,
  min: r.estoque_minimo,
  ctrl: !!r.controlado,
  loc: r.local_armazenamento || '',
});

app.get('/api/medicamentos', h(async (_req, res) => {
  const [rows] = await pool.query('SELECT * FROM medicamentos WHERE ativo = 1 ORDER BY nome');
  res.json(rows.map(mapMed));
}));

function medBody(b) {
  const nome = str(b.nome), qty = int(b.qty), min = int(b.min);
  if (!nome) throw httpErr(400, 'Informe o nome e a concentração do medicamento.');
  if (!str(b.val)) throw httpErr(400, 'Informe a validade.');
  if (isNaN(qty) || qty < 0) throw httpErr(400, 'A quantidade em estoque deve ser zero ou maior.');
  if (isNaN(min) || min < 0) throw httpErr(400, 'O estoque mínimo deve ser zero ou maior.');
  return { nome, qty, min, un: str(b.un) || 'comprimidos', lote: str(b.lote), val: str(b.val), ctrl: b.ctrl ? 1 : 0, loc: nul(b.loc) };
}

app.post('/api/medicamentos', h(async (req, res) => {
  const m = medBody(req.body);
  const [r] = await pool.query(
    `INSERT INTO medicamentos (nome, unidade, lote, validade, estoque_inicial, estoque_minimo, controlado, local_armazenamento)
     VALUES (?,?,?,?,?,?,?,?)`,
    [m.nome, m.un, m.lote, m.val, m.qty, m.min, m.ctrl, m.loc]);
  res.status(201).json({ id: String(r.insertId) });
}));

app.put('/api/medicamentos/:id', h(async (req, res) => {
  const id = int(req.params.id);
  const m = medBody(req.body);
  const conn = await pool.getConnection();
  try {
    await conn.beginTransaction();
    const [cur] = await conn.query('SELECT saldo FROM vw_estoque WHERE id = ?', [id]);
    if (!cur.length) throw httpErr(404, 'Medicamento não encontrado.');
    await conn.query(
      `UPDATE medicamentos SET nome=?, unidade=?, lote=?, validade=?, estoque_minimo=?, controlado=?, local_armazenamento=?
       WHERE id=?`,
      [m.nome, m.un, m.lote, m.val, m.min, m.ctrl, m.loc, id]);
    // Se a quantidade foi corrigida, a diferença entra no histórico como ajuste.
    const delta = m.qty - Number(cur[0].saldo);
    if (delta !== 0) {
      await conn.query(
        `INSERT INTO movimentacoes (medicamento_id, tipo, quantidade, destino_origem, data_movimentacao)
         VALUES (?, 'ajuste', ?, 'Ajuste manual de estoque', CURDATE())`,
        [id, delta]);
    }
    await conn.commit();
    res.json({ ok: true });
  } catch (e) {
    await conn.rollback();
    throw e;
  } finally {
    conn.release();
  }
}));

app.delete('/api/medicamentos/:id', h(async (req, res) => {
  const id = int(req.params.id);
  const [[c]] = await pool.query('SELECT COUNT(*) AS n FROM movimentacoes WHERE medicamento_id = ?', [id]);
  if (c.n === 0) await pool.query('DELETE FROM medicamentos WHERE id = ?', [id]);
  else await pool.query('UPDATE medicamentos SET ativo = 0 WHERE id = ?', [id]); // preserva o histórico
  res.json({ ok: true });
}));

// ---------------------------------------------------------------------------
// Funcionários
// ---------------------------------------------------------------------------
const mapEmp = (r) => ({
  id: String(r.id),
  mat: r.matricula,
  nome: r.nome,
  cargo: r.cargo,
  setor: r.setor,
  email: r.email || '',
  tel: r.telefone || '',
  adm: r.data_admissao,
  status: r.status,
});

app.get('/api/funcionarios', h(async (_req, res) => {
  const [rows] = await pool.query('SELECT f.*, s.nome AS setor FROM funcionarios f JOIN setores s ON s.id = f.setor_id ORDER BY f.nome');
  res.json(rows.map(mapEmp));
}));

async function setorId(conn, nome) {
  const [r] = await conn.query('SELECT id FROM setores WHERE nome = ?', [nome]);
  if (r.length) return r[0].id;
  const [ins] = await conn.query('INSERT INTO setores (nome) VALUES (?)', [nome]);
  return ins.insertId;
}

function empBody(b) {
  const e = { nome: str(b.nome), cargo: str(b.cargo), setor: str(b.setor), mat: str(b.mat),
    adm: str(b.adm) || new Date().toISOString().slice(0, 10), email: nul(b.email), tel: nul(b.tel),
    status: ['Ativo', 'Afastado', 'Desligado'].includes(b.status) ? b.status : 'Ativo' };
  if (!e.nome) throw httpErr(400, 'Informe o nome do funcionário.');
  if (!e.cargo) throw httpErr(400, 'Informe o cargo.');
  if (!e.setor) throw httpErr(400, 'Informe o setor.');
  if (!e.mat) throw httpErr(400, 'Informe a matrícula.');
  return e;
}

app.post('/api/funcionarios', h(async (req, res) => {
  const e = empBody(req.body);
  const sid = await setorId(pool, e.setor);
  const [r] = await pool.query(
    `INSERT INTO funcionarios (matricula, nome, cargo, setor_id, email, telefone, data_admissao, status)
     VALUES (?,?,?,?,?,?,?,?)`,
    [e.mat, e.nome, e.cargo, sid, e.email, e.tel, e.adm, e.status]);
  res.status(201).json({ id: String(r.insertId) });
}));

app.put('/api/funcionarios/:id', h(async (req, res) => {
  const e = empBody(req.body);
  const sid = await setorId(pool, e.setor);
  await pool.query(
    `UPDATE funcionarios SET matricula=?, nome=?, cargo=?, setor_id=?, email=?, telefone=?, data_admissao=?, status=?
     WHERE id=?`,
    [e.mat, e.nome, e.cargo, sid, e.email, e.tel, e.adm, e.status, int(req.params.id)]);
  res.json({ ok: true });
}));

app.delete('/api/funcionarios/:id', h(async (req, res) => {
  const id = int(req.params.id);
  const [[c]] = await pool.query('SELECT COUNT(*) AS n FROM movimentacoes WHERE funcionario_id = ?', [id]);
  if (c.n > 0) throw httpErr(409, 'Este funcionário tem movimentações registradas. Mude o status para "Desligado" em vez de excluir.');
  await pool.query('DELETE FROM funcionarios WHERE id = ?', [id]);
  res.json({ ok: true });
}));

// ---------------------------------------------------------------------------
// Movimentações (as regras de negócio ficam nos gatilhos e procedimentos do banco)
// ---------------------------------------------------------------------------
app.get('/api/movimentacoes', h(async (_req, res) => {
  const [rows] = await pool.query('SELECT * FROM vw_historico ORDER BY data_movimentacao DESC, id DESC');
  res.json(rows.map((r) => ({
    id: String(r.id),
    type: r.tipo,
    medId: String(r.medicamento_id),
    med: r.medicamento,
    un: r.unidade,
    qty: r.quantidade,
    empId: r.funcionario_id ? String(r.funcionario_id) : '',
    emp: r.funcionario || '',
    dest: r.destino_origem,
    rec: r.numero_receita || '',
    date: r.data_movimentacao,
    ts: Number(r.id),
    obs: r.observacao || '',
  })));
}));

app.post('/api/saidas', h(async (req, res) => {
  const b = req.body;
  await pool.query('CALL sp_registrar_saida(?,?,?,?,?,?,?)',
    [int(b.medId), int(b.qty), int(b.empId), str(b.dest), nul(b.rec), nul(b.date), nul(b.obs)]);
  res.status(201).json({ ok: true });
}));

app.post('/api/reposicoes', h(async (req, res) => {
  const b = req.body;
  await pool.query('CALL sp_repor_estoque(?,?,?,?,?,?,?)',
    [int(b.medId), int(b.qty), nul(b.date), str(b.lote), str(b.val), nul(b.origem), null]);
  res.status(201).json({ ok: true });
}));

// ---------------------------------------------------------------------------
// Erros: mensagens dos gatilhos do banco chegam ao usuário como estão.
// ---------------------------------------------------------------------------
app.use((err, _req, res, _next) => {
  let status = 500, msg = 'Erro interno do servidor.';
  if (err.statusCode) { status = err.statusCode; msg = err.message; }
  else if (err.sqlState === '45000') { status = 400; msg = err.sqlMessage; }
  else if (err.code === 'ER_DUP_ENTRY') {
    status = 409;
    msg = /matricula/i.test(err.sqlMessage) ? 'Essa matrícula já está em uso.' : 'Já existe um medicamento com esse nome e lote.';
  }
  else if (err.code === 'ER_ROW_IS_REFERENCED_2') { status = 409; msg = 'Este registro tem movimentações vinculadas e não pode ser excluído.'; }
  else if (err.errno === 3819) { status = 400; msg = 'Algum valor informado é inválido.'; }
  else console.error(err);
  res.status(status).json({ erro: msg });
});

pool.query('SELECT 1')
  .then(() => app.listen(PORT, () => console.log(`FarmaGest rodando em http://localhost:${PORT}`)))
  .catch((e) => {
    console.error('Não foi possível conectar ao MySQL:', e.message);
    console.error('Confira host, usuário e senha em DB_CONFIG (server.js) e se o script .sql foi executado.');
    process.exit(1);
  });