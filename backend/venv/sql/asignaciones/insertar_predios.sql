ROLLBACK;
BEGIN;

-- =========================================================
-- CONFIG (UNICO PUNTO A EDITAR)
-- =========================================================
DROP TABLE IF EXISTS _cfg;
CREATE TEMP TABLE _cfg AS
SELECT
  'juanita_cartago'::text AS dataset_name,
  ARRAY[
    '524050100000000090009000000000',
    '524050100000000090013000000000',
    '52405010000000009A012200000000',
    '524050100000000090005000000000'
  ]::text[] AS npn_list;

-- =========================================================


-- 1) Semilla predios origen
DROP TABLE IF EXISTS _seed_predios;
CREATE TEMP TABLE _seed_predios AS
SELECT p.t_id, p.numero_predial_nacional, p.t_basket
FROM leiva.ilc_predio p
JOIN unnest((SELECT npn_list FROM _cfg)) AS x(npn)
  ON x.npn = p.numero_predial_nacional;
-- validar semilla
SELECT count(*) AS seed_predios FROM _seed_predios;

-- 2) Dataset destino (crear/limpiar)
DROP TABLE IF EXISTS _ds;
CREATE TEMP TABLE _ds(dataset_id bigint);

WITH ex AS (
  SELECT t_id AS dataset_id
  FROM b_asignaciones.t_ili2db_dataset
  WHERE datasetname=(SELECT dataset_name FROM _cfg)
  LIMIT 1
),
ins AS (
  INSERT INTO b_asignaciones.t_ili2db_dataset(t_id,datasetname)
  SELECT COALESCE((SELECT max(t_id) FROM b_asignaciones.t_ili2db_dataset),0)+1,
         (SELECT dataset_name FROM _cfg)
  WHERE NOT EXISTS (SELECT 1 FROM ex)
  RETURNING t_id AS dataset_id
)
INSERT INTO _ds(dataset_id)
SELECT dataset_id FROM ex
UNION ALL
SELECT dataset_id FROM ins;

-- limpiar dataset destino existente
DO $$
DECLARE r record;
BEGIN
  FOR r IN
    SELECT table_name
    FROM information_schema.columns
    WHERE table_schema='b_asignaciones'
      AND column_name='t_basket'
    GROUP BY table_name
  LOOP
    EXECUTE format(
      'DELETE FROM b_asignaciones.%I
       WHERE t_basket IN (
         SELECT t_id FROM b_asignaciones.t_ili2db_basket
         WHERE dataset = %s
       )',
      r.table_name, (SELECT dataset_id FROM _ds)
    );
  END LOOP;

  DELETE FROM b_asignaciones.t_ili2db_basket
  WHERE dataset = (SELECT dataset_id FROM _ds);
END $$;

-- 3) Grafo relacionado (controlado)
DROP TABLE IF EXISTS _fk;
DROP TABLE IF EXISTS _sel;
DROP TABLE IF EXISTS _frontier;
DROP TABLE IF EXISTS _next;
DROP TABLE IF EXISTS _new;

CREATE TEMP TABLE _fk AS
SELECT
  tc.table_name   AS child_table,
  kcu.column_name AS child_fk_col,
  ccu.table_name  AS parent_table
FROM information_schema.table_constraints tc
JOIN information_schema.key_column_usage kcu
  ON tc.constraint_name = kcu.constraint_name
 AND tc.table_schema = kcu.table_schema
JOIN information_schema.constraint_column_usage ccu
  ON ccu.constraint_name = tc.constraint_name
 AND ccu.table_schema = tc.table_schema
WHERE tc.constraint_type='FOREIGN KEY'
  AND tc.table_schema='leiva'
  AND ccu.table_schema='leiva'
  AND ccu.column_name='t_id'
  AND tc.table_name NOT LIKE 't_ili2db_%'
  AND ccu.table_name NOT LIKE 't_ili2db_%'
  AND EXISTS (
    SELECT 1 FROM information_schema.columns c
    WHERE c.table_schema='leiva' AND c.table_name=tc.table_name AND c.column_name='t_id'
  )
  AND EXISTS (
    SELECT 1 FROM information_schema.columns c
    WHERE c.table_schema='leiva' AND c.table_name=ccu.table_name AND c.column_name='t_id'
  );

CREATE TEMP TABLE _sel(
  table_name text,
  id bigint,
  PRIMARY KEY(table_name,id)
);

CREATE TEMP TABLE _frontier(
  table_name text,
  id bigint,
  PRIMARY KEY(table_name,id)
);

CREATE TEMP TABLE _next(
  table_name text,
  id bigint,
  PRIMARY KEY(table_name,id)
);

CREATE TEMP TABLE _new(
  table_name text,
  id bigint,
  PRIMARY KEY(table_name,id)
);

INSERT INTO _sel(table_name,id)
SELECT 'ilc_predio', t_id
FROM _seed_predios
ON CONFLICT DO NOTHING;

INSERT INTO _frontier(table_name,id)
SELECT 'ilc_predio', t_id
FROM _seed_predios
ON CONFLICT DO NOTHING;

DO $$
DECLARE
  r record;
  v_added int;
  v_iter int := 0;
BEGIN
  LOOP
    v_iter := v_iter + 1;
    TRUNCATE TABLE _next;

    FOR r IN SELECT * FROM _fk LOOP
      -- Downward controlado: solo desde nodos ancla del flujo de predio.
      -- Evita expansiones masivas desde tablas compartidas.
      IF r.child_table <> 'ilc_predio'
         AND r.parent_table IN (
           'ilc_predio',
           'col_uebaunit',
           'cr_unidadconstruccion',
           'ilc_caracteristicasunidadconstruccion',
           'ilc_derecho',
           'ilc_datosadicionaleslevantamientocatastral'
         ) THEN
        EXECUTE format(
          'INSERT INTO _next(table_name,id)
           SELECT %L, c.t_id
           FROM leiva.%I c
           JOIN _frontier f
             ON f.table_name=%L
            AND c.%I=f.id
           ON CONFLICT DO NOTHING',
          r.child_table, r.child_table, r.parent_table, r.child_fk_col
        );
      END IF;

      -- Upward: traer padres, excepto ilc_predio para no sumar predios fuera de semilla.
      IF r.parent_table <> 'ilc_predio' THEN
        EXECUTE format(
          'INSERT INTO _next(table_name,id)
           SELECT %L, p.t_id
           FROM leiva.%I c
           JOIN _frontier f
             ON f.table_name=%L
            AND c.t_id=f.id
           JOIN leiva.%I p
             ON p.t_id=c.%I
           WHERE c.%I IS NOT NULL
           ON CONFLICT DO NOTHING',
          r.parent_table, r.child_table, r.child_table, r.parent_table, r.child_fk_col, r.child_fk_col
        );
      END IF;
    END LOOP;

    TRUNCATE TABLE _new;
    INSERT INTO _new(table_name,id)
    SELECT n.table_name, n.id
    FROM _next n
    LEFT JOIN _sel s
      ON s.table_name=n.table_name AND s.id=n.id
    WHERE s.id IS NULL
    ON CONFLICT DO NOTHING;

    GET DIAGNOSTICS v_added = ROW_COUNT;

    INSERT INTO _sel(table_name,id)
    SELECT table_name,id FROM _new
    ON CONFLICT DO NOTHING;

    TRUNCATE TABLE _frontier;
    INSERT INTO _frontier(table_name,id)
    SELECT table_name,id FROM _new
    ON CONFLICT DO NOTHING;

    EXIT WHEN v_added = 0 OR v_iter >= 25;
  END LOOP;
END $$;

-- Cierre defensivo con preservacion de predios requeridos por FK hacia ilc_predio
DROP TABLE IF EXISTS _required_predios;
CREATE TEMP TABLE _required_predios(id bigint PRIMARY KEY);

DO $$
DECLARE r record;
BEGIN
  FOR r IN
    SELECT
      tc.table_name   AS child_table,
      kcu.column_name AS child_fk_col
    FROM information_schema.table_constraints tc
    JOIN information_schema.key_column_usage kcu
      ON tc.constraint_name = kcu.constraint_name
     AND tc.table_schema = kcu.table_schema
    JOIN information_schema.constraint_column_usage ccu
      ON ccu.constraint_name = tc.constraint_name
     AND ccu.table_schema = tc.table_schema
    WHERE tc.constraint_type='FOREIGN KEY'
      AND tc.table_schema='leiva'
      AND ccu.table_schema='leiva'
      AND ccu.table_name='ilc_predio'
      AND ccu.column_name='t_id'
      AND tc.table_name NOT LIKE 't_ili2db_%'
  LOOP
    EXECUTE format(
      'INSERT INTO _required_predios(id)
       SELECT DISTINCT s.%I
       FROM leiva.%I s
       JOIN _sel x ON x.table_name=%L AND x.id=s.t_id
       WHERE s.%I IS NOT NULL
       ON CONFLICT DO NOTHING',
      r.child_fk_col, r.child_table, r.child_table, r.child_fk_col
    );
  END LOOP;
END $$;

INSERT INTO _sel(table_name,id)
SELECT 'ilc_predio', id
FROM _required_predios
ON CONFLICT DO NOTHING;

DELETE FROM _sel
WHERE table_name='ilc_predio'
  AND id NOT IN (
    SELECT t_id FROM _seed_predios
    UNION
    SELECT id FROM _required_predios
  );

-- Refuerzo CUC: incluir tipologias referenciadas por las calificaciones seleccionadas.
DO $$
DECLARE r record;
BEGIN
  FOR r IN
    SELECT child_fk_col, parent_table
    FROM _fk
    WHERE child_table='cuc_calificacion_unidadconstruccion'
      AND parent_table IN ('cuc_tipologiaconstruccion','cuc_tipologianoconvencional')
  LOOP
    EXECUTE format(
      'INSERT INTO _sel(table_name,id)
       SELECT %L, c.%I
       FROM leiva.cuc_calificacion_unidadconstruccion c
       JOIN _sel s ON s.table_name=''cuc_calificacion_unidadconstruccion'' AND s.id=c.t_id
       WHERE c.%I IS NOT NULL
       ON CONFLICT DO NOTHING',
      r.parent_table, r.child_fk_col, r.child_fk_col
    );
  END LOOP;
END $$;

-- Refuerzo CUC: incluir catálogos/tipos requeridos por esas tipologias.
DO $$
DECLARE r record;
BEGIN
  FOR r IN
    SELECT child_table, child_fk_col, parent_table
    FROM _fk
    WHERE child_table IN ('cuc_tipologiaconstruccion','cuc_tipologianoconvencional')
  LOOP
    EXECUTE format(
      'INSERT INTO _sel(table_name,id)
       SELECT %L, c.%I
       FROM leiva.%I c
       JOIN _sel s ON s.table_name=%L AND s.id=c.t_id
       WHERE c.%I IS NOT NULL
       ON CONFLICT DO NOTHING',
      r.parent_table, r.child_fk_col, r.child_table, r.child_table, r.child_fk_col
    );
  END LOOP;
END $$;
-- 4) Tablas destino + bandera t_basket
DROP TABLE IF EXISTS _table_flags;
CREATE TEMP TABLE _table_flags AS
SELECT
  s.table_name,
  EXISTS (
    SELECT 1 FROM information_schema.columns c
    WHERE c.table_schema='leiva'
      AND c.table_name=s.table_name
      AND c.column_name='t_basket'
  ) AS has_t_basket
FROM (SELECT DISTINCT table_name FROM _sel) s
JOIN information_schema.tables t
  ON t.table_schema='b_asignaciones'
 AND t.table_name=s.table_name;

-- 5) Baskets requeridos por topics
DROP TABLE IF EXISTS _src_baskets;
CREATE TEMP TABLE _src_baskets(source_basket bigint PRIMARY KEY);

DO $$
DECLARE r record;
BEGIN
  FOR r IN SELECT table_name FROM _table_flags WHERE has_t_basket LOOP
    EXECUTE format(
      'INSERT INTO _src_baskets(source_basket)
       SELECT DISTINCT x.t_basket
       FROM leiva.%I x
       JOIN _sel s ON s.table_name=%L AND s.id=x.t_id
       WHERE x.t_basket IS NOT NULL
       ON CONFLICT DO NOTHING',
      r.table_name, r.table_name
    );
  END LOOP;
END $$;

WITH topic_meta AS (
  SELECT
    sb.topic,
    MIN(sb.attachmentkey) AS attachmentkey,
    MIN(sb.domains) AS domains
  FROM _src_baskets x
  JOIN leiva.t_ili2db_basket sb ON sb.t_id=x.source_basket
  GROUP BY sb.topic
),
base AS (
  SELECT COALESCE(MAX(t_id),0) AS mx
  FROM b_asignaciones.t_ili2db_basket
),
num AS (
  SELECT tm.*, row_number() OVER (ORDER BY tm.topic) rn
  FROM topic_meta tm
)
INSERT INTO b_asignaciones.t_ili2db_basket
  (t_id,dataset,topic,t_ili_tid,attachmentkey,domains)
SELECT
  base.mx + num.rn,
  (SELECT dataset_id FROM _ds),
  num.topic,
  CONCAT((SELECT dataset_name FROM _cfg), '_', base.mx + num.rn),
  COALESCE(num.attachmentkey, CONCAT((SELECT dataset_name FROM _cfg), '_attach_', base.mx + num.rn)),
  COALESCE(num.domains, '')
FROM num, base;

DROP TABLE IF EXISTS _basket_map;
CREATE TEMP TABLE _basket_map AS
SELECT
  sb.t_id AS source_basket,
  tb.t_id AS target_basket
FROM _src_baskets x
JOIN leiva.t_ili2db_basket sb ON sb.t_id=x.source_basket
JOIN b_asignaciones.t_ili2db_basket tb
  ON tb.dataset=(SELECT dataset_id FROM _ds)
 AND tb.topic=sb.topic;

-- 6) Copia iterativa (reintenta por FK)
DO $$
DECLARE
  r record;
  pass_i int := 0;
  v_rows int;
  v_inserted int;
BEGIN
  LOOP
    pass_i := pass_i + 1;
    v_inserted := 0;

    FOR r IN SELECT table_name, has_t_basket FROM _table_flags ORDER BY table_name LOOP
      BEGIN
        IF r.has_t_basket THEN
          EXECUTE format(
            'INSERT INTO b_asignaciones.%I
             SELECT (jsonb_populate_record(NULL::b_asignaciones.%I,
                     to_jsonb(s) || jsonb_build_object(''t_basket'', bm.target_basket))).*
             FROM leiva.%I s
             JOIN _sel x ON x.table_name=%L AND x.id=s.t_id
             JOIN _basket_map bm ON bm.source_basket=s.t_basket
             LEFT JOIN b_asignaciones.%I t ON t.t_id=s.t_id
             WHERE t.t_id IS NULL
             ON CONFLICT (t_id) DO NOTHING',
            r.table_name, r.table_name, r.table_name, r.table_name, r.table_name
          );
        ELSE
          EXECUTE format(
            'INSERT INTO b_asignaciones.%I
             SELECT s.*
             FROM leiva.%I s
             JOIN _sel x ON x.table_name=%L AND x.id=s.t_id
             LEFT JOIN b_asignaciones.%I t ON t.t_id=s.t_id
             WHERE t.t_id IS NULL
             ON CONFLICT (t_id) DO NOTHING',
            r.table_name, r.table_name, r.table_name, r.table_name
          );
        END IF;

        GET DIAGNOSTICS v_rows = ROW_COUNT;
        v_inserted := v_inserted + COALESCE(v_rows,0);

      EXCEPTION WHEN foreign_key_violation THEN
        NULL;
      END;
    END LOOP;

    EXIT WHEN v_inserted=0 OR pass_i>=30;
  END LOOP;
END $$;

COMMIT;

-- 7) VerificaciÃ³n final
SELECT p.t_id, p.numero_predial_nacional
FROM b_asignaciones.ilc_predio p
JOIN b_asignaciones.t_ili2db_basket b ON b.t_id=p.t_basket
JOIN b_asignaciones.t_ili2db_dataset d ON d.t_id=b.dataset
WHERE d.datasetname=(SELECT dataset_name FROM _cfg)
ORDER BY p.numero_predial_nacional;

SELECT 'cuc_calificacion_unidadconstruccion' AS tabla, count(*) AS filas
FROM b_asignaciones.cuc_calificacion_unidadconstruccion c
JOIN b_asignaciones.t_ili2db_basket b ON b.t_id=c.t_basket
JOIN b_asignaciones.t_ili2db_dataset d ON d.t_id=b.dataset
WHERE d.datasetname=(SELECT dataset_name FROM _cfg)
UNION ALL
SELECT 'cuc_calificacionconvencional', count(*)
FROM b_asignaciones.cuc_calificacionconvencional c
JOIN b_asignaciones.t_ili2db_basket b ON b.t_id=c.t_basket
JOIN b_asignaciones.t_ili2db_dataset d ON d.t_id=b.dataset
WHERE d.datasetname=(SELECT dataset_name FROM _cfg)
UNION ALL
SELECT 'cuc_tipologiaconstruccion', count(*)
FROM b_asignaciones.cuc_tipologiaconstruccion c
JOIN b_asignaciones.t_ili2db_basket b ON b.t_id=c.t_basket
JOIN b_asignaciones.t_ili2db_dataset d ON d.t_id=b.dataset
WHERE d.datasetname=(SELECT dataset_name FROM _cfg)
UNION ALL
SELECT 'cuc_tipologianoconvencional', count(*)
FROM b_asignaciones.cuc_tipologianoconvencional c
JOIN b_asignaciones.t_ili2db_basket b ON b.t_id=c.t_basket
JOIN b_asignaciones.t_ili2db_dataset d ON d.t_id=b.dataset
WHERE d.datasetname=(SELECT dataset_name FROM _cfg)
ORDER BY 1;






