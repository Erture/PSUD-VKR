--валидация
DO $$
DECLARE
    v_dataset_id BIGINT;
    v_run_id BIGINT;
BEGIN
    SELECT dataset_id
    INTO STRICT v_dataset_id
    FROM staging.datasets
    WHERE version = 'osm-moscow-2026-12-15T21:24:17Z';

    CALL validation.run_validation(
        v_dataset_id,
        'analyst',
        v_run_id
    );

    RAISE NOTICE 'Идентификатор запуска: %', v_run_id;
END;
$$;



--статистика последнего запуска
SELECT summary.*
FROM validation.validation_runs r
JOIN staging.datasets d USING (dataset_id)
CROSS JOIN LATERAL
    validation.run_summary(r.run_id) AS summary
WHERE d.version = 'osm-moscow-2026-12-15T21:24:17Z'
ORDER BY r.run_id DESC
LIMIT 1;



-- Анализ результатов валидации в разрезе правил
SELECT
    vr.code AS rule_code,
    rv.severity,
    COUNT(*) FILTER (
        WHERE res.status = 'passed'
    ) AS passed,
    COUNT(*) FILTER (
        WHERE res.status = 'failed'
    ) AS failed,
    COUNT(*) FILTER (
        WHERE res.status = 'not_applicable'
    ) AS not_applicable,
    COUNT(*) FILTER (
        WHERE res.status = 'error'
    ) AS execution_errors
FROM validation.validation_results res
JOIN validation.run_rules rr
    ON rr.run_rule_id = res.run_rule_id
JOIN validation.rule_versions rv
    ON rv.version_id = rr.version_id
JOIN validation.validation_rules vr
    ON vr.rule_id = rv.rule_id
WHERE res.run_id = (
    SELECT r.run_id
    FROM validation.validation_runs r
    JOIN staging.datasets d USING (dataset_id)
    WHERE d.version = 'osm-moscow-2026-12-15T21:24:17Z'
    ORDER BY r.run_id DESC
    LIMIT 1
)
GROUP BY vr.code, rv.severity
ORDER BY vr.code;



-- Получение отклонённых объектов с указанием причин отклонения
SELECT
    p.osm_type,
    p.osm_id,
    p.attributes ->> 'name' AS park_name,
    vr.code AS rule_code,
    vi.reason
FROM validation.record_outcomes o
JOIN staging.park_records p
    ON p.record_id = o.record_id
JOIN validation.validation_results res
    ON res.outcome_id = o.outcome_id
JOIN validation.validation_issues vi
    ON vi.result_id = res.result_id
JOIN validation.run_rules rr
    ON rr.run_rule_id = res.run_rule_id
JOIN validation.rule_versions rv
    ON rv.version_id = rr.version_id
JOIN validation.validation_rules vr
    ON vr.rule_id = rv.rule_id
WHERE o.run_id = (
    SELECT r.run_id
    FROM validation.validation_runs r
    JOIN staging.datasets d USING (dataset_id)
    WHERE d.version = 'osm-moscow-2026-12-15T21:24:17Z'
    ORDER BY r.run_id DESC
    LIMIT 1
)
    AND o.status = 'rejected'
    AND (rv.mandatory OR vi.severity = 'error')
ORDER BY p.osm_type, p.osm_id;

