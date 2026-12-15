
BEGIN;

CREATE EXTENSION IF NOT EXISTS postgis;

CREATE SCHEMA IF NOT EXISTS staging;
CREATE SCHEMA IF NOT EXISTS validation;
CREATE SCHEMA IF NOT EXISTS core;

-- =====================================================
-- 1. Источники данных
-- =====================================================

CREATE TABLE staging.data_sources (
    source_id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    code TEXT NOT NULL UNIQUE,
    name TEXT NOT NULL,

    CHECK (btrim(code) <> ''),
    CHECK (btrim(name) <> '')
);

-- =====================================================
-- 2. Датасеты
-- =====================================================

CREATE TABLE staging.datasets (
    dataset_id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    source_id BIGINT NOT NULL,
    received_at TIMESTAMPTZ NOT NULL,
    loaded_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    version TEXT NOT NULL,

    FOREIGN KEY (source_id)
        REFERENCES staging.data_sources (source_id)
        ON DELETE RESTRICT,

    CHECK (btrim(version) <> '')
);

-- =====================================================
-- 3. Записи о городских парках
-- =====================================================

CREATE TABLE staging.park_records (
    record_id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    dataset_id BIGINT NOT NULL,
    row_number INTEGER NOT NULL,
    osm_type TEXT,
    osm_id BIGINT,
    raw_payload JSONB NOT NULL,
    attributes JSONB,
    geometry GEOMETRY(Geometry, 4326),

    FOREIGN KEY (dataset_id)
        REFERENCES staging.datasets (dataset_id)
        ON DELETE RESTRICT,

    UNIQUE (dataset_id, row_number),
    UNIQUE (record_id, dataset_id),

    CHECK (row_number > 0)
);

-- =====================================================
-- 4. Правила валидации
-- =====================================================

CREATE TABLE validation.validation_rules (
    rule_id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    code TEXT NOT NULL UNIQUE,
    active BOOLEAN NOT NULL DEFAULT TRUE,

    CHECK (btrim(code) <> '')
);

-- =====================================================
-- 5. Версии правил
-- =====================================================

CREATE TABLE validation.rule_versions (
    version_id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    rule_id BIGINT NOT NULL,
    version_no INTEGER NOT NULL,
    check_type TEXT NOT NULL,
    parameters JSONB NOT NULL DEFAULT '{}'::JSONB,
    applicability JSONB NOT NULL DEFAULT '{}'::JSONB,
    mandatory BOOLEAN NOT NULL DEFAULT TRUE,
    severity TEXT NOT NULL,

    FOREIGN KEY (rule_id)
        REFERENCES validation.validation_rules (rule_id)
        ON DELETE CASCADE,

    UNIQUE (rule_id, version_no),

    CHECK (version_no > 0),
    CHECK (btrim(check_type) <> ''),
    CHECK (severity IN ('warning', 'error')),
    CHECK (jsonb_typeof(parameters) = 'object'),
    CHECK (jsonb_typeof(applicability) = 'object')
);

-- =====================================================
-- 6. Запуски валидации
-- =====================================================

CREATE TABLE validation.validation_runs (
    run_id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    dataset_id BIGINT NOT NULL,
    initiator_role TEXT NOT NULL,
    started_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    finished_at TIMESTAMPTZ,
    status TEXT NOT NULL DEFAULT 'running',
    engine_version TEXT NOT NULL,

    FOREIGN KEY (dataset_id)
        REFERENCES staging.datasets (dataset_id)
        ON DELETE RESTRICT,

    UNIQUE (run_id, dataset_id),

    CHECK (initiator_role IN ('analyst', 'admin')),
    CHECK (status IN ('running', 'completed', 'failed')),
    CHECK (btrim(engine_version) <> ''),
    CHECK (
        finished_at IS NULL
        OR finished_at >= started_at
    ),
    CHECK (
        (status = 'running' AND finished_at IS NULL)
        OR
        (status IN ('completed', 'failed')
         AND finished_at IS NOT NULL)
    )
);

-- =====================================================
-- 7. Правила конкретного запуска
-- =====================================================

CREATE TABLE validation.run_rules (
    run_rule_id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    run_id BIGINT NOT NULL,
    version_id BIGINT NOT NULL,

    FOREIGN KEY (run_id)
        REFERENCES validation.validation_runs (run_id)
        ON DELETE RESTRICT,

    FOREIGN KEY (version_id)
        REFERENCES validation.rule_versions (version_id)
        ON DELETE RESTRICT,

    UNIQUE (run_id, version_id),
    UNIQUE (run_rule_id, run_id)
);

-- =====================================================
-- 8. Итоговые результаты по записям
-- =====================================================

CREATE TABLE validation.record_outcomes (
    outcome_id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    run_id BIGINT NOT NULL,
    record_id BIGINT NOT NULL,
    dataset_id BIGINT NOT NULL,
    status TEXT NOT NULL DEFAULT 'pending',

    FOREIGN KEY (run_id, dataset_id)
        REFERENCES validation.validation_runs (run_id, dataset_id)
        ON DELETE RESTRICT,

    FOREIGN KEY (record_id, dataset_id)
        REFERENCES staging.park_records (record_id, dataset_id)
        ON DELETE RESTRICT,

    UNIQUE (run_id, record_id),
    UNIQUE (outcome_id, run_id),

    CHECK (
        status IN (
            'pending',
            'accepted',
            'rejected'
        )
    )
);

-- =====================================================
-- 9. Результаты отдельных проверок
-- =====================================================

CREATE TABLE validation.validation_results (
    result_id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    outcome_id BIGINT NOT NULL,
    run_rule_id BIGINT NOT NULL,
    run_id BIGINT NOT NULL,
    status TEXT NOT NULL,
    diagnostic TEXT,

    FOREIGN KEY (outcome_id, run_id)
        REFERENCES validation.record_outcomes (outcome_id, run_id)
        ON DELETE RESTRICT,

    FOREIGN KEY (run_rule_id, run_id)
        REFERENCES validation.run_rules (run_rule_id, run_id)
        ON DELETE RESTRICT,

    UNIQUE (outcome_id, run_rule_id),

    CHECK (
        status IN (
            'passed',
            'failed',
            'not_applicable',
            'error'
        )
    )
);

-- =====================================================
-- 10. Выявленные нарушения
-- =====================================================

CREATE TABLE validation.validation_issues (
    issue_id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    result_id BIGINT NOT NULL,
    reason TEXT NOT NULL,
    severity TEXT NOT NULL,

    FOREIGN KEY (result_id)
        REFERENCES validation.validation_results (result_id)
        ON DELETE RESTRICT,

    CHECK (btrim(reason) <> ''),
    CHECK (severity IN ('warning', 'error'))
);

-- =====================================================
-- 11. Индексы
-- =====================================================

CREATE INDEX idx_datasets_source
    ON staging.datasets (source_id);

CREATE INDEX idx_park_records_osm
    ON staging.park_records (osm_type, osm_id);

CREATE INDEX idx_park_records_geometry
    ON staging.park_records USING GIST (geometry);

CREATE INDEX idx_validation_runs_dataset
    ON validation.validation_runs (dataset_id);

CREATE INDEX idx_run_rules_version
    ON validation.run_rules (version_id);

CREATE INDEX idx_record_outcomes_record
    ON validation.record_outcomes (record_id);

CREATE INDEX idx_validation_results_run_rule
    ON validation.validation_results (run_rule_id);

CREATE INDEX idx_validation_issues_result
    ON validation.validation_issues (result_id);

-- =====================================================
-- 12. Представление допущенных записей
-- =====================================================

CREATE VIEW core.validated_parks AS
SELECT
    vr.run_id,
    vr.dataset_id,
    vr.finished_at AS validated_at,
    pr.record_id,
    pr.osm_type,
    pr.osm_id,
    pr.attributes,
    pr.geometry
FROM validation.record_outcomes AS ro
JOIN validation.validation_runs AS vr
    ON vr.run_id = ro.run_id
JOIN staging.park_records AS pr
    ON pr.record_id = ro.record_id
WHERE vr.status = 'completed'
  AND ro.status = 'accepted';

COMMIT;
