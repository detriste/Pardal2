-- ============================================================================
--  FarmaGest - banco de dados (MySQL 8.0+)
--  Controle de estoque e saída de medicamentos, com cadastro de funcionários.
--
--  Como usar no MySQL Workbench:
--    1. Abra uma conexão e use File > Open SQL Script para abrir este arquivo.
--    2. Execute tudo de uma vez (raio, ou Ctrl+Shift+Enter).
--    3. Atualize o painel SCHEMAS. O banco "farmagest" aparece pronto, com dados de exemplo.
--
--  Para recriar do zero, basta rodar o script de novo: ele apaga e recria o banco.
--  Para começar sem os dados de exemplo, apague a seção "6. DADOS DE EXEMPLO".
-- ============================================================================

SET NAMES utf8mb4;

DROP DATABASE IF EXISTS farmagest;
CREATE DATABASE farmagest
  CHARACTER SET utf8mb4
  COLLATE utf8mb4_unicode_ci;
USE farmagest;

-- ============================================================================
-- 1. TABELAS
-- ============================================================================

-- Setores da instituição (Farmácia, UTI, Almoxarifado...).
CREATE TABLE setores (
  id    INT UNSIGNED NOT NULL AUTO_INCREMENT,
  nome  VARCHAR(80)  NOT NULL,
  PRIMARY KEY (id),
  UNIQUE KEY uq_setores_nome (nome)
) ENGINE=InnoDB;

-- Funcionários que podem retirar medicamentos.
CREATE TABLE funcionarios (
  id             INT UNSIGNED NOT NULL AUTO_INCREMENT,
  matricula      VARCHAR(20)  NOT NULL,
  nome           VARCHAR(120) NOT NULL,
  cargo          VARCHAR(80)  NOT NULL,
  setor_id       INT UNSIGNED NOT NULL,
  email          VARCHAR(120) NULL,
  telefone       VARCHAR(20)  NULL,
  data_admissao  DATE         NOT NULL,
  status         ENUM('Ativo','Afastado','Desligado') NOT NULL DEFAULT 'Ativo',
  criado_em      DATETIME     NOT NULL DEFAULT CURRENT_TIMESTAMP,
  PRIMARY KEY (id),
  UNIQUE KEY uq_funcionarios_matricula (matricula),
  KEY idx_funcionarios_setor (setor_id),
  KEY idx_funcionarios_status (status),
  CONSTRAINT fk_funcionarios_setor
    FOREIGN KEY (setor_id) REFERENCES setores (id)
) ENGINE=InnoDB;

-- Medicamentos. O saldo atual NÃO fica nesta tabela: ele é calculado a partir
-- do estoque inicial e das movimentações (veja a view vw_estoque). Assim o
-- histórico sempre explica o saldo e duas pessoas não sobrescrevem uma à outra.
CREATE TABLE medicamentos (
  id                    INT UNSIGNED NOT NULL AUTO_INCREMENT,
  nome                  VARCHAR(120) NOT NULL,
  unidade               ENUM('comprimidos','cápsulas','ampolas','frascos','bolsas','caixas','unidades') NOT NULL DEFAULT 'comprimidos',
  lote                  VARCHAR(40)  NOT NULL,
  validade              DATE         NOT NULL,
  estoque_inicial       INT          NOT NULL DEFAULT 0,
  estoque_minimo        INT          NOT NULL DEFAULT 0,
  controlado            TINYINT(1)   NOT NULL DEFAULT 0,
  local_armazenamento   VARCHAR(80)  NULL,
  ativo                 TINYINT(1)   NOT NULL DEFAULT 1,
  criado_em             DATETIME     NOT NULL DEFAULT CURRENT_TIMESTAMP,
  PRIMARY KEY (id),
  UNIQUE KEY uq_medicamentos_nome_lote (nome, lote),
  KEY idx_medicamentos_validade (validade),
  CONSTRAINT ck_med_estoque_inicial CHECK (estoque_inicial >= 0),
  CONSTRAINT ck_med_estoque_minimo  CHECK (estoque_minimo  >= 0)
) ENGINE=InnoDB;

-- Livro de movimentações: toda entrada, saída e ajuste de estoque.
--   entrada: quantidade positiva (compra, reposição)
--   saida:   quantidade positiva (o sinal é aplicado no cálculo do saldo)
--   ajuste:  quantidade positiva ou negativa (correção manual de contagem)
CREATE TABLE movimentacoes (
  id                  BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
  medicamento_id      INT UNSIGNED    NOT NULL,
  tipo                ENUM('entrada','saida','ajuste') NOT NULL,
  quantidade          INT             NOT NULL,
  funcionario_id      INT UNSIGNED    NULL,
  destino_origem      VARCHAR(120)    NOT NULL,
  numero_receita      VARCHAR(40)     NULL,
  data_movimentacao   DATE            NOT NULL,
  observacao          VARCHAR(255)    NULL,
  criado_em           DATETIME        NOT NULL DEFAULT CURRENT_TIMESTAMP,
  PRIMARY KEY (id),
  KEY idx_mov_medicamento_data (medicamento_id, data_movimentacao),
  KEY idx_mov_data (data_movimentacao),
  KEY idx_mov_funcionario (funcionario_id),
  CONSTRAINT fk_mov_medicamento
    FOREIGN KEY (medicamento_id) REFERENCES medicamentos (id),
  CONSTRAINT fk_mov_funcionario
    FOREIGN KEY (funcionario_id) REFERENCES funcionarios (id),
  CONSTRAINT ck_mov_quantidade CHECK (
       (tipo = 'ajuste' AND quantidade <> 0)
    OR (tipo IN ('entrada','saida') AND quantidade > 0)
  )
) ENGINE=InnoDB;

-- ============================================================================
-- 2. VIEWS (consultas prontas para o painel e as telas)
-- ============================================================================

-- Saldo atual de cada medicamento.
CREATE VIEW vw_estoque AS
SELECT
  m.id,
  m.nome,
  m.unidade,
  m.lote,
  m.validade,
  m.estoque_minimo,
  m.controlado,
  m.local_armazenamento,
  m.ativo,
  m.estoque_inicial
    + COALESCE(SUM(CASE mv.tipo WHEN 'saida' THEN -mv.quantidade ELSE mv.quantidade END), 0) AS saldo,
  DATEDIFF(m.validade, CURDATE()) AS dias_para_vencer
FROM medicamentos m
LEFT JOIN movimentacoes mv ON mv.medicamento_id = m.id
GROUP BY m.id;

-- Saldo com a situação de estoque e de validade (mesmos critérios da tela Estoque).
CREATE VIEW vw_situacao_estoque AS
SELECT
  e.*,
  CASE
    WHEN e.saldo <= 0                  THEN 'Sem estoque'
    WHEN e.saldo <= e.estoque_minimo   THEN 'Estoque baixo'
    ELSE 'Regular'
  END AS situacao_estoque,
  CASE
    WHEN e.dias_para_vencer < 0   THEN 'Vencido'
    WHEN e.dias_para_vencer <= 60 THEN 'Vence em até 60 dias'
    ELSE 'Validade ok'
  END AS situacao_validade
FROM vw_estoque e
WHERE e.ativo = 1;

-- Itens que precisam de atenção (painel "Atenção necessária").
CREATE VIEW vw_alertas AS
SELECT *
FROM vw_situacao_estoque
WHERE situacao_estoque <> 'Regular'
   OR situacao_validade <> 'Validade ok'
ORDER BY (situacao_validade = 'Vencido' OR situacao_estoque = 'Sem estoque') DESC,
         dias_para_vencer;

-- Histórico completo, já com os nomes (telas Saídas e Painel).
CREATE VIEW vw_historico AS
SELECT
  mv.id,
  mv.data_movimentacao,
  mv.tipo,
  mv.quantidade,
  m.id    AS medicamento_id,
  m.nome  AS medicamento,
  m.unidade,
  mv.destino_origem,
  f.id    AS funcionario_id,
  f.nome  AS funcionario,
  s.nome  AS setor_funcionario,
  mv.numero_receita,
  mv.observacao,
  mv.criado_em
FROM movimentacoes mv
JOIN medicamentos m        ON m.id = mv.medicamento_id
LEFT JOIN funcionarios f   ON f.id = mv.funcionario_id
LEFT JOIN setores s        ON s.id = f.setor_id;

-- Total de unidades que saíram em cada um dos últimos 7 dias (gráfico do painel).
CREATE VIEW vw_saidas_ultimos_7_dias AS
SELECT
  mv.data_movimentacao AS dia,
  SUM(mv.quantidade)   AS unidades
FROM movimentacoes mv
WHERE mv.tipo = 'saida'
  AND mv.data_movimentacao >= DATE_SUB(CURDATE(), INTERVAL 6 DAY)
GROUP BY mv.data_movimentacao
ORDER BY mv.data_movimentacao;

-- Quantas saídas cada funcionário registrou (coluna "Saídas" da tela Funcionários).
CREATE VIEW vw_funcionarios_resumo AS
SELECT
  f.id,
  f.matricula,
  f.nome,
  f.cargo,
  s.nome AS setor,
  f.email,
  f.telefone,
  f.data_admissao,
  f.status,
  COUNT(mv.id) AS total_saidas
FROM funcionarios f
JOIN setores s ON s.id = f.setor_id
LEFT JOIN movimentacoes mv ON mv.funcionario_id = f.id AND mv.tipo = 'saida'
GROUP BY f.id, s.nome;

-- ============================================================================
-- 3. REGRAS DE NEGÓCIO (gatilhos)
--    O próprio banco recusa movimentações inválidas, qualquer que seja o programa
--    que gravar nele.
-- ============================================================================
DELIMITER $$

CREATE TRIGGER trg_mov_antes_de_inserir
BEFORE INSERT ON movimentacoes
FOR EACH ROW
BEGIN
  DECLARE v_validade    DATE;
  DECLARE v_controlado  TINYINT(1);
  DECLARE v_ativo       TINYINT(1);
  DECLARE v_inicial     INT;
  DECLARE v_status      VARCHAR(10);
  DECLARE v_saldo       INT;

  IF NEW.data_movimentacao > CURDATE() THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'A data da movimentação não pode ser futura.';
  END IF;

  SELECT validade, controlado, ativo, estoque_inicial
    INTO v_validade, v_controlado, v_ativo, v_inicial
    FROM medicamentos
   WHERE id = NEW.medicamento_id;

  IF v_ativo = 0 THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Medicamento inativo: não é possível movimentar.';
  END IF;

  IF NEW.tipo = 'saida' THEN
    IF v_validade < CURDATE() THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Medicamento vencido: saída não permitida.';
    END IF;

    IF NEW.funcionario_id IS NULL THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Informe o responsável pela retirada.';
    END IF;

    SELECT status INTO v_status FROM funcionarios WHERE id = NEW.funcionario_id;
    IF v_status IS NOT NULL AND v_status <> 'Ativo' THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Somente funcionários ativos podem retirar medicamentos.';
    END IF;

    IF v_controlado = 1 AND (NEW.numero_receita IS NULL OR TRIM(NEW.numero_receita) = '') THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Medicamento controlado: informe o número da receita.';
    END IF;
  END IF;

  -- Nunca deixa o saldo ficar negativo (saída maior que o estoque ou ajuste para baixo).
  IF NEW.tipo IN ('saida','ajuste') THEN
    SELECT v_inicial + COALESCE(SUM(CASE tipo WHEN 'saida' THEN -quantidade ELSE quantidade END), 0)
      INTO v_saldo
      FROM movimentacoes
     WHERE medicamento_id = NEW.medicamento_id;

    IF NEW.tipo = 'saida' AND NEW.quantidade > v_saldo THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Quantidade maior que o estoque disponível.';
    END IF;
    IF NEW.tipo = 'ajuste' AND v_saldo + NEW.quantidade < 0 THEN
      SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'O ajuste deixaria o estoque negativo.';
    END IF;
  END IF;
END$$

-- ============================================================================
-- 4. PROCEDIMENTOS (operações prontas para o sistema chamar)
-- ============================================================================

-- Registra uma saída. As regras acima são aplicadas automaticamente.
CREATE PROCEDURE sp_registrar_saida(
  IN p_medicamento_id  INT UNSIGNED,
  IN p_quantidade      INT,
  IN p_funcionario_id  INT UNSIGNED,
  IN p_destino         VARCHAR(120),
  IN p_receita         VARCHAR(40),
  IN p_data            DATE,
  IN p_observacao      VARCHAR(255)
)
BEGIN
  INSERT INTO movimentacoes
    (medicamento_id, tipo, quantidade, funcionario_id, destino_origem, numero_receita, data_movimentacao, observacao)
  VALUES
    (p_medicamento_id, 'saida', p_quantidade, p_funcionario_id, p_destino,
     NULLIF(TRIM(p_receita), ''), COALESCE(p_data, CURDATE()), p_observacao);
END$$

-- Registra a entrada de um novo lote e atualiza lote e validade do cadastro.
CREATE PROCEDURE sp_repor_estoque(
  IN p_medicamento_id  INT UNSIGNED,
  IN p_quantidade      INT,
  IN p_data            DATE,
  IN p_lote            VARCHAR(40),
  IN p_validade        DATE,
  IN p_origem          VARCHAR(120),
  IN p_responsavel_id  INT UNSIGNED
)
BEGIN
  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    ROLLBACK;
    RESIGNAL;
  END;

  IF p_validade < CURDATE() THEN
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = 'Esse lote já está vencido e não deve entrar no estoque.';
  END IF;

  START TRANSACTION;
    INSERT INTO movimentacoes
      (medicamento_id, tipo, quantidade, funcionario_id, destino_origem, data_movimentacao)
    VALUES
      (p_medicamento_id, 'entrada', p_quantidade, p_responsavel_id,
       COALESCE(NULLIF(TRIM(p_origem), ''), 'Reposição'), COALESCE(p_data, CURDATE()));

    UPDATE medicamentos
       SET lote = p_lote, validade = p_validade
     WHERE id = p_medicamento_id;
  COMMIT;
END$$

DELIMITER ;

-- ============================================================================
-- 5. DADOS DE EXEMPLO
--    As datas são relativas ao dia em que o script roda, então os alertas de
--    validade e de estoque baixo aparecem corretamente em qualquer data.
-- ============================================================================

INSERT INTO setores (id, nome) VALUES
  (1, 'Farmácia'),
  (2, 'Almoxarifado'),
  (3, 'Pronto atendimento'),
  (4, 'UTI'),
  (5, 'Administração');

INSERT INTO funcionarios (id, matricula, nome, cargo, setor_id, email, telefone, data_admissao, status) VALUES
  (1, '10231', 'Marcos Vinícius Teixeira', 'Farmacêutico responsável', 1, 'marcos.teixeira@clinica.example',  '(11) 98812-4410', '2019-03-11', 'Ativo'),
  (2, '10458', 'Juliana Prado Nogueira',   'Auxiliar de farmácia',     1, 'juliana.nogueira@clinica.example', '(11) 97741-2085', '2021-08-02', 'Ativo'),
  (3, '10612', 'Rafael Albuquerque Lima',  'Almoxarife',               2, 'rafael.lima@clinica.example',      '(11) 96630-9174', '2020-01-20', 'Ativo'),
  (4, '10877', 'Camila Duarte Ferreira',   'Enfermeira',               3, 'camila.ferreira@clinica.example',  '(11) 99120-3358', '2022-05-16', 'Ativo'),
  (5, '11034', 'Eduardo Matos Rocha',      'Técnico de enfermagem',    4, 'eduardo.rocha@clinica.example',    '(11) 95508-7721', '2023-02-06', 'Ativo'),
  (6, '09874', 'Patrícia Sales Barbosa',   'Gerente administrativa',   5, 'patricia.barbosa@clinica.example', '(11) 98233-6402', '2017-09-04', 'Afastado');

INSERT INTO medicamentos (id, nome, unidade, lote, validade, estoque_inicial, estoque_minimo, controlado, local_armazenamento) VALUES
  ( 1, 'Dipirona sódica 500 mg',      'comprimidos', 'DP2403A', DATE_ADD(CURDATE(), INTERVAL 380 DAY), 620, 200, 0, 'Prateleira A1'),
  ( 2, 'Paracetamol 750 mg',          'comprimidos', 'PC2311B', DATE_ADD(CURDATE(), INTERVAL 300 DAY), 220, 200, 0, 'Prateleira A1'),
  ( 3, 'Amoxicilina 500 mg',          'cápsulas',    'AM2402C', DATE_ADD(CURDATE(), INTERVAL  45 DAY), 290, 120, 0, 'Prateleira A3'),
  ( 4, 'Omeprazol 20 mg',             'cápsulas',    'OM2405D', DATE_ADD(CURDATE(), INTERVAL 210 DAY), 610, 200, 0, 'Prateleira A4'),
  ( 5, 'Losartana potássica 50 mg',   'comprimidos', 'LS2312E', DATE_ADD(CURDATE(), INTERVAL 500 DAY), 500, 300, 0, 'Prateleira B1'),
  ( 6, 'Ibuprofeno 600 mg',           'comprimidos', 'IB2309F', DATE_ADD(CURDATE(), INTERVAL  28 DAY), 270, 150, 0, 'Prateleira A2'),
  ( 7, 'Diazepam 10 mg',              'comprimidos', 'DZ2404G', DATE_ADD(CURDATE(), INTERVAL 260 DAY),  70,  40, 1, 'Armário controlado'),
  ( 8, 'Clonazepam 2 mg',             'comprimidos', 'CZ2401H', DATE_ADD(CURDATE(), INTERVAL 180 DAY),  40,  50, 1, 'Armário controlado'),
  ( 9, 'Soro fisiológico 0,9% 500 mL','bolsas',      'SF2406J', DATE_ADD(CURDATE(), INTERVAL 330 DAY),  80,  60, 0, 'Almoxarifado C2'),
  (10, 'Dexametasona 4 mg/mL',        'ampolas',     'DX2308K', DATE_SUB(CURDATE(), INTERVAL  12 DAY),  40,  30, 0, 'Geladeira 1'),
  (11, 'Insulina NPH 100 UI/mL',      'frascos',     'IN2407L', DATE_ADD(CURDATE(), INTERVAL  75 DAY),  21,  12, 0, 'Geladeira 1'),
  (12, 'Cloreto de potássio 19,1%',   'ampolas',     'CP2403M', DATE_ADD(CURDATE(), INTERVAL 400 DAY),  30,  20, 0, 'Almoxarifado C3');

-- tipo, medicamento, quantidade, funcionário, destino/origem, receita, dias atrás, observação
INSERT INTO movimentacoes
  (medicamento_id, tipo, quantidade, funcionario_id, destino_origem, numero_receita, data_movimentacao, observacao) VALUES
  ( 5, 'entrada', 200, 3, 'Compra NF 48211',      NULL,       DATE_SUB(CURDATE(), INTERVAL 2 DAY), 'Fornecedor Distribuidora Sul'),
  ( 9, 'entrada',  48, 3, 'Compra NF 48107',      NULL,       DATE_SUB(CURDATE(), INTERVAL 5 DAY), NULL),
  ( 2, 'saida',    30, 2, 'Dispensação balcão',   NULL,       DATE_SUB(CURDATE(), INTERVAL 7 DAY), NULL),
  (12, 'saida',     5, 5, 'UTI',                  NULL,       DATE_SUB(CURDATE(), INTERVAL 6 DAY), NULL),
  ( 9, 'saida',    20, 5, 'UTI',                  NULL,       DATE_SUB(CURDATE(), INTERVAL 6 DAY), NULL),
  ( 4, 'saida',    70, 4, 'Pronto atendimento',   NULL,       DATE_SUB(CURDATE(), INTERVAL 5 DAY), NULL),
  ( 8, 'saida',     5, 4, 'Pronto atendimento',   'R-482377', DATE_SUB(CURDATE(), INTERVAL 4 DAY), NULL),
  ( 1, 'saida',    80, 2, 'Dispensação balcão',   NULL,       DATE_SUB(CURDATE(), INTERVAL 4 DAY), NULL),
  (11, 'saida',     3, 5, 'UTI',                  NULL,       DATE_SUB(CURDATE(), INTERVAL 3 DAY), NULL),
  ( 6, 'saida',    50, 2, 'Dispensação balcão',   NULL,       DATE_SUB(CURDATE(), INTERVAL 3 DAY), NULL),
  ( 3, 'saida',    30, 4, 'Pronto atendimento',   NULL,       DATE_SUB(CURDATE(), INTERVAL 2 DAY), NULL),
  ( 7, 'saida',    10, 5, 'UTI',                  'R-482913', DATE_SUB(CURDATE(), INTERVAL 1 DAY), 'Paciente leito 4'),
  ( 2, 'saida',    40, 2, 'Dispensação balcão',   NULL,       DATE_SUB(CURDATE(), INTERVAL 1 DAY), NULL),
  ( 1, 'saida',    60, 4, 'Pronto atendimento',   NULL,       CURDATE(),                           NULL),
  ( 9, 'saida',    12, 5, 'UTI',                  NULL,       CURDATE(),                           NULL);

-- ============================================================================
-- 6. CONFERÊNCIA RÁPIDA
--    Mostra o estoque atual com a situação de cada item.
-- ============================================================================
SELECT nome, saldo, unidade, estoque_minimo, validade, situacao_estoque, situacao_validade
  FROM vw_situacao_estoque
 ORDER BY nome;
