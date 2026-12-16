-- ПР 7. Полное наполнение с чистой структуры ПР 6.
-- НЕ запускать поверх уже загруженного реального датасета.
-- Перед выполнением скопировать CSV в контейнер:
-- docker cp ~/psud/parsing-osm/data/normalized/osm_parks_normalized.csv psud-db:/tmp/osm_parks_normalized.csv
-- SQL выполняется в DBeaver с правом серверного COPY.
-- Источник данных: OpenStreetMap contributors, ODbL.
BEGIN;
CREATE TEMP TABLE pr7_osm_import (
    row_number INTEGER PRIMARY KEY,
    osm_type TEXT,
    osm_id BIGINT,
    raw_payload JSONB NOT NULL,
    attributes JSONB,
    geometry_wkt TEXT
) ON COMMIT DROP;

COPY pr7_osm_import (row_number, osm_type, osm_id, raw_payload, attributes, geometry_wkt)
FROM '/tmp/osm_parks_normalized.csv'
WITH (FORMAT CSV, HEADER TRUE, DELIMITER ';', QUOTE '"', ESCAPE '"', ENCODING 'UTF8');

-- Регистрация источника и датасета, преобразование WKT в PostGIS.
DO $load$
DECLARE
    v_source_id BIGINT;
    v_dataset_id BIGINT;
    v_count BIGINT;
    v_null_geometry BIGINT;
BEGIN
    SELECT count(*) INTO v_count FROM pr7_osm_import;
    IF v_count <> 1355 THEN
        RAISE EXCEPTION 'Ожидалось 1355 строк, получено %', v_count;
    END IF;

    INSERT INTO staging.data_sources (code, name)
    VALUES ('osm', 'OpenStreetMap')
    ON CONFLICT (code) DO NOTHING;

    SELECT source_id INTO STRICT v_source_id
    FROM staging.data_sources WHERE code = 'osm';

    -- Повторный запуск не должен создавать копию того же датасета.
    LOCK TABLE staging.datasets IN SHARE ROW EXCLUSIVE MODE;
    IF EXISTS (
        SELECT 1 FROM staging.datasets
        WHERE source_id = v_source_id
          AND version = 'osm-moscow-2026-12-15T21:24:17Z'
    ) THEN
        RAISE EXCEPTION 'Этот датасет уже зарегистрирован; повторная загрузка отменена';
    END IF;

    INSERT INTO staging.datasets (source_id, received_at, loaded_at, version)
    VALUES (v_source_id, TIMESTAMPTZ '2026-12-15T21:25:49.113193+00:00',
            CURRENT_TIMESTAMP, 'osm-moscow-2026-12-15T21:24:17Z')
    RETURNING dataset_id INTO v_dataset_id;

    INSERT INTO staging.park_records
        (dataset_id, row_number, osm_type, osm_id, raw_payload, attributes, geometry)
    SELECT v_dataset_id, row_number, osm_type, osm_id, raw_payload, attributes,
           CASE WHEN geometry_wkt IS NULL THEN NULL
                ELSE ST_GeomFromText(geometry_wkt, 4326) END
    FROM pr7_osm_import
    ORDER BY row_number;

    GET DIAGNOSTICS v_count = ROW_COUNT;
    IF v_count <> 1355 THEN
        RAISE EXCEPTION 'Неполная загрузка: % записей', v_count;
    END IF;

    SELECT count(*) FILTER (WHERE geometry IS NULL)
    INTO v_null_geometry
    FROM staging.park_records WHERE dataset_id = v_dataset_id;

    IF v_null_geometry <> 3 THEN
        RAISE EXCEPTION 'Ожидалось 3 записи без геометрии, получено %', v_null_geometry;
    END IF;

    RAISE NOTICE 'Датасет %, записей %, без геометрии %',
        v_dataset_id, v_count, v_null_geometry;
END;
$load$;


DO $pr7$
DECLARE
    src BIGINT;
    original_id BIGINT;
    demo_id BIGINT;
    geom_rule BIGINT;
    name_rule BIGINT;
    area_rule BIGINT;
    geom_version BIGINT;
    name_v1 BIGINT;
    name_v2 BIGINT;
    area_version BIGINT;
    failed_run BIGINT;
    completed_run BIGINT;
    pending_outcome BIGINT;
    n BIGINT;
BEGIN
    SELECT d.dataset_id, d.source_id INTO STRICT original_id, src
    FROM staging.datasets d JOIN staging.data_sources s USING (source_id)
    WHERE s.code = 'osm' AND d.version = 'osm-moscow-2026-12-15T21:24:17Z';

    SELECT count(*) INTO n FROM staging.park_records WHERE dataset_id = original_id;
    IF n <> 1355 THEN RAISE EXCEPTION 'Реальный датасет неполон: %', n; END IF;
    LOCK TABLE staging.datasets IN SHARE ROW EXCLUSIVE MODE;
    IF EXISTS (SELECT 1 FROM staging.datasets
               WHERE source_id = src AND version = 'pr7-fixture-osm-moscow-v1') THEN
        RAISE EXCEPTION 'Тестовый набор уже создан; повторная вставка запрещена';
    END IF;

    INSERT INTO staging.datasets (source_id, received_at, loaded_at, version)
    SELECT src, received_at, clock_timestamp(), 'pr7-fixture-osm-moscow-v1'
    FROM staging.datasets WHERE dataset_id = original_id
    RETURNING dataset_id INTO demo_id;

    -- Выборка: 3 объекта без геометрии, 1 точка, 4 именованных
    -- и 4 безымянных площадных объекта. Исходные данные не меняются.
    WITH selected AS (
        SELECT record_id FROM staging.park_records
        WHERE dataset_id = original_id AND geometry IS NULL
        UNION ALL
        SELECT record_id FROM staging.park_records
        WHERE dataset_id = original_id AND osm_type = 'node'
        UNION ALL
        (SELECT record_id FROM staging.park_records
         WHERE dataset_id = original_id
           AND ST_GeometryType(geometry) IN ('ST_Polygon', 'ST_MultiPolygon')
           AND NULLIF(btrim(attributes->>'name'), '') IS NOT NULL
         ORDER BY row_number LIMIT 4)
        UNION ALL
        (SELECT record_id FROM staging.park_records
         WHERE dataset_id = original_id
           AND ST_GeometryType(geometry) IN ('ST_Polygon', 'ST_MultiPolygon')
           AND NULLIF(btrim(attributes->>'name'), '') IS NULL
         ORDER BY row_number LIMIT 4)
    )
    INSERT INTO staging.park_records
        (dataset_id, row_number, osm_type, osm_id, raw_payload, attributes, geometry)
    SELECT demo_id, p.row_number, p.osm_type, p.osm_id, p.raw_payload, p.attributes, p.geometry
    FROM staging.park_records p JOIN selected s USING (record_id)
    ORDER BY p.row_number;
    GET DIAGNOSTICS n = ROW_COUNT;
    IF n <> 12 THEN RAISE EXCEPTION 'Ожидалось 12 тестовых записей, получено %', n; END IF;

    INSERT INTO validation.validation_rules(code, active)
    VALUES ('pr7_demo_geometry_present', FALSE) RETURNING rule_id INTO geom_rule;
    INSERT INTO validation.validation_rules(code, active)
    VALUES ('pr7_demo_name_present', FALSE) RETURNING rule_id INTO name_rule;
    INSERT INTO validation.validation_rules(code, active)
    VALUES ('pr7_demo_polygonal_geometry', FALSE) RETURNING rule_id INTO area_rule;

    INSERT INTO validation.rule_versions
        (rule_id, version_no, check_type, parameters, applicability, mandatory, severity)
    VALUES (geom_rule, 1, 'geometry_present', '{}', '{}', TRUE, 'error')
    RETURNING version_id INTO geom_version;
    INSERT INTO validation.rule_versions
        (rule_id, version_no, check_type, parameters, applicability, mandatory, severity)
    VALUES (name_rule, 1, 'attribute_present', '{"key":"name","trim":false}', '{}', FALSE, 'warning')
    RETURNING version_id INTO name_v1;
    INSERT INTO validation.rule_versions
        (rule_id, version_no, check_type, parameters, applicability, mandatory, severity)
    VALUES (name_rule, 2, 'attribute_present', '{"key":"name","trim":true}', '{}', FALSE, 'warning')
    RETURNING version_id INTO name_v2;
    INSERT INTO validation.rule_versions
        (rule_id, version_no, check_type, parameters, applicability, mandatory, severity)
    VALUES (area_rule, 1, 'geometry_type',
            '{"allowed":["Polygon","MultiPolygon"]}', '{"geometry_present":true}', FALSE, 'warning')
    RETURNING version_id INTO area_version;

    -- Сценарий A: искусственная ошибка выполнения; результат не является
    -- нарушением качества данных. Этот запуск не разрешает выдачу записей.
    INSERT INTO validation.validation_runs
        (dataset_id, initiator_role, started_at, finished_at, status, engine_version)
    VALUES (demo_id, 'analyst', clock_timestamp(), NULL, 'running', 'pr7-fixture-v1')
    RETURNING run_id INTO failed_run;

    INSERT INTO validation.run_rules(run_id, version_id)
    VALUES (failed_run, geom_version), (failed_run, name_v1), (failed_run, area_version);

    INSERT INTO validation.record_outcomes(run_id, record_id, dataset_id, status)
    SELECT failed_run, record_id, demo_id, 'pending'
    FROM staging.park_records WHERE dataset_id = demo_id
    ORDER BY row_number LIMIT 1 RETURNING outcome_id INTO pending_outcome;

    INSERT INTO validation.validation_results
        (outcome_id, run_rule_id, run_id, status, diagnostic)
    SELECT pending_outcome, run_rule_id, failed_run, 'error',
           'ПР 7: смоделированная ошибка выполнения проверки'
    FROM validation.run_rules WHERE run_id = failed_run AND version_id = geom_version;

    UPDATE validation.validation_runs SET status='failed', finished_at=clock_timestamp()
    WHERE run_id = failed_run;

    -- Сценарий B: полный тестовый запуск, результаты согласованы с данными.
    -- Это один набор SQL-фикстур, а не универсальный серверный механизм ПР 8.
    INSERT INTO validation.validation_runs
        (dataset_id, initiator_role, started_at, finished_at, status, engine_version)
    VALUES (demo_id, 'analyst', clock_timestamp(), NULL, 'running', 'pr7-fixture-v1')
    RETURNING run_id INTO completed_run;

    INSERT INTO validation.run_rules(run_id, version_id)
    VALUES (completed_run, geom_version), (completed_run, name_v2), (completed_run, area_version);

    INSERT INTO validation.record_outcomes(run_id, record_id, dataset_id, status)
    SELECT completed_run, record_id, demo_id,
           CASE WHEN geometry IS NULL THEN 'rejected' ELSE 'accepted' END
    FROM staging.park_records WHERE dataset_id = demo_id;

    WITH checks AS (
        SELECT o.outcome_id, rr.run_rule_id, rv.version_id,
               CASE
                   WHEN rv.version_id = geom_version AND p.geometry IS NULL THEN 'failed'
                   WHEN rv.version_id = name_v2 AND NULLIF(btrim(p.attributes->>'name'), '') IS NULL THEN 'failed'
                   WHEN rv.version_id = area_version AND p.geometry IS NULL THEN 'not_applicable'
                   WHEN rv.version_id = area_version AND ST_GeometryType(p.geometry)
                        NOT IN ('ST_Polygon','ST_MultiPolygon') THEN 'failed'
                   ELSE 'passed'
               END AS result_status
        FROM validation.record_outcomes o
        JOIN staging.park_records p ON p.record_id = o.record_id AND p.dataset_id = o.dataset_id
        JOIN validation.run_rules rr ON rr.run_id = o.run_id
        JOIN validation.rule_versions rv ON rv.version_id = rr.version_id
        WHERE o.run_id = completed_run
    )
    INSERT INTO validation.validation_results
        (outcome_id, run_rule_id, run_id, status, diagnostic)
    SELECT outcome_id, run_rule_id, completed_run, result_status,
           CASE WHEN result_status = 'failed' THEN
               CASE version_id
                   WHEN geom_version THEN 'Геометрия отсутствует'
                   WHEN name_v2 THEN 'Название отсутствует или пустое'
                   WHEN area_version THEN 'Геометрия не является площадной'
               END
                WHEN result_status = 'not_applicable' THEN 'Геометрия отсутствует; проверка типа неприменима'
           END
    FROM checks;

    INSERT INTO validation.validation_issues(result_id, reason, severity)
    SELECT r.result_id, r.diagnostic, v.severity
    FROM validation.validation_results r
    JOIN validation.run_rules rr ON rr.run_rule_id=r.run_rule_id AND rr.run_id=r.run_id
    JOIN validation.rule_versions v USING (version_id)
    WHERE r.run_id=completed_run AND r.status='failed';

    UPDATE validation.validation_runs SET status='completed', finished_at=clock_timestamp()
    WHERE run_id=completed_run;

    SELECT count(*) INTO n FROM validation.validation_results WHERE run_id=completed_run;
    IF n <> 36 THEN RAISE EXCEPTION 'Ожидалось 36 результатов, получено %', n; END IF;
    SELECT count(*) INTO n FROM validation.validation_issues i
    JOIN validation.validation_results r USING (result_id) WHERE r.run_id=completed_run;
    IF n <> 8 THEN RAISE EXCEPTION 'Ожидалось 8 нарушений, получено %', n; END IF;
    RAISE NOTICE 'ПР 7: тестовый датасет %, тестовые запуски % и %', demo_id, failed_run, completed_run;
END;
$pr7$;

COMMIT;
