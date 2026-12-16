-- ПР 7. Прикладные SQL-запросы, только чтение.
-- Реальный датасет и учебные результаты явно разделены.

-- 1. Поиск именованных объектов в реальном датасете (WHERE, ORDER BY).
-- Ожидание: список 20 имён с идентификаторами.
SELECT p.osm_type, p.osm_id, p.attributes->>'name' AS park_name
FROM staging.park_records p JOIN staging.datasets d USING (dataset_id)
WHERE d.version='osm-moscow-2026-12-15T21:24:17Z'
  AND NULLIF(btrim(p.attributes->>'name'),'') IS NOT NULL
ORDER BY park_name, p.osm_type, p.osm_id LIMIT 20;

-- 2. Реестр датасетов с объёмом (JOIN трёх таблиц, агрегирование).
-- Ожидание: реальный 1355, учебный 12.
SELECT d.dataset_id, s.name AS source, d.version, d.received_at,
       count(p.record_id) AS record_count
FROM staging.datasets d JOIN staging.data_sources s USING (source_id)
LEFT JOIN staging.park_records p USING (dataset_id)
WHERE d.version IN ('osm-moscow-2026-12-15T21:24:17Z','pr7-fixture-osm-moscow-v1')
GROUP BY d.dataset_id, s.name ORDER BY d.dataset_id;

-- 3. Реальное распределение объектов по представлению геометрии.
-- Ожидание: 1300 Polygon, 51 MultiPolygon, 1 Point, 3 NULL.
SELECT coalesce(ST_GeometryType(p.geometry),'NULL') AS geometry_type, count(*) AS records
FROM staging.park_records p JOIN staging.datasets d USING (dataset_id)
WHERE d.version='osm-moscow-2026-12-15T21:24:17Z'
GROUP BY 1 ORDER BY records DESC, geometry_type;

-- 4. Реальные объекты, которым требуется восстановление геометрии.
-- Ожидание: 3 записи.
SELECT p.row_number, p.osm_type, p.osm_id, p.attributes->>'name' AS park_name
FROM staging.park_records p JOIN staging.datasets d USING (dataset_id)
WHERE d.version='osm-moscow-2026-12-15T21:24:17Z' AND p.geometry IS NULL
ORDER BY p.row_number;

-- 5. Часто встречающиеся исходные теги для выбора правил (HAVING).
-- Учитываются именно исходные теги, не добавленные NULL при нормализации.
SELECT t.key AS tag, count(*) AS records
FROM staging.park_records p JOIN staging.datasets d USING (dataset_id)
CROSS JOIN LATERAL jsonb_each(p.raw_payload->'tags') t
WHERE d.version='osm-moscow-2026-12-15T21:24:17Z'
GROUP BY t.key HAVING count(*) >= 30
ORDER BY records DESC, tag;

-- 6. Текущая версия каждого учебного правила (CTE).
-- Ожидание: 3 правила, версия 2 у name_present; все неактивны.
WITH latest AS (
    SELECT rule_id, max(version_no) AS version_no
    FROM validation.rule_versions GROUP BY rule_id
)
SELECT r.code, r.active, v.version_no, v.check_type, v.parameters,
       v.applicability, v.mandatory, v.severity
FROM validation.validation_rules r JOIN latest l USING (rule_id)
JOIN validation.rule_versions v ON v.rule_id=l.rule_id AND v.version_no=l.version_no
WHERE r.code IN ('pr7_demo_geometry_present','pr7_demo_name_present','pr7_demo_polygonal_geometry')
ORDER BY r.code;

-- 7. История тестовых запусков и абсолютные итоги по статусам.
-- Ожидание: failed — 1 pending; completed — 9 accepted, 3 rejected.
SELECT r.run_id, d.version, r.status, r.engine_version, r.started_at, r.finished_at,
       count(o.outcome_id) FILTER (WHERE o.status='accepted') AS accepted,
       count(o.outcome_id) FILTER (WHERE o.status='rejected') AS rejected,
       count(o.outcome_id) FILTER (WHERE o.status='pending') AS pending
FROM validation.validation_runs r JOIN staging.datasets d USING (dataset_id)
LEFT JOIN validation.record_outcomes o USING (run_id)
WHERE d.version='pr7-fixture-osm-moscow-v1' AND r.engine_version='pr7-fixture-v1'
GROUP BY r.run_id,d.version ORDER BY r.started_at,r.run_id;

-- 8. Подробный журнал нарушений завершённого учебного запуска.
-- Ожидание: 8 строк, каждая связана с записью и версией правила.
SELECT r.run_id,p.osm_type,p.osm_id,p.attributes->>'name' AS park_name,
       rules.code,v.version_no,i.severity,i.reason
FROM validation.validation_issues i
JOIN validation.validation_results res USING (result_id)
JOIN validation.record_outcomes o ON o.outcome_id=res.outcome_id AND o.run_id=res.run_id
JOIN staging.park_records p ON p.record_id=o.record_id AND p.dataset_id=o.dataset_id
JOIN validation.run_rules rr ON rr.run_rule_id=res.run_rule_id AND rr.run_id=res.run_id
JOIN validation.rule_versions v USING (version_id)
JOIN validation.validation_rules rules USING (rule_id)
JOIN validation.validation_runs r ON r.run_id=res.run_id
JOIN staging.datasets d ON d.dataset_id=r.dataset_id
WHERE d.version='pr7-fixture-osm-moscow-v1' AND r.engine_version='pr7-fixture-v1'
  AND r.status='completed'
ORDER BY CASE i.severity WHEN 'error' THEN 0 ELSE 1 END,p.row_number,rules.code;

-- 9. Правила с повторяющимися нарушениями (HAVING).
-- Ожидание: name_present — 4; geometry_present — 3.
SELECT rules.code,v.version_no,count(*) AS failed_checks
FROM validation.validation_results res
JOIN validation.run_rules rr ON rr.run_rule_id=res.run_rule_id AND rr.run_id=res.run_id
JOIN validation.rule_versions v USING (version_id)
JOIN validation.validation_rules rules USING (rule_id)
JOIN validation.validation_runs r ON r.run_id=res.run_id
JOIN staging.datasets d ON d.dataset_id=r.dataset_id
WHERE d.version='pr7-fixture-osm-moscow-v1' AND r.engine_version='pr7-fixture-v1'
  AND r.status='completed' AND res.status='failed'
GROUP BY rules.code,v.version_no HAVING count(*) >= 2
ORDER BY failed_checks DESC,rules.code;

-- 10. Допущенные записи выбранного завершённого учебного запуска.
-- Ожидание: 9 записей, только демонстрационные.
SELECT r.run_id,p.osm_type,p.osm_id,p.attributes->>'name' AS park_name,
       ST_GeometryType(p.geometry) AS geometry_type
FROM validation.record_outcomes o
JOIN validation.validation_runs r ON r.run_id=o.run_id AND r.dataset_id=o.dataset_id
JOIN staging.park_records p ON p.record_id=o.record_id AND p.dataset_id=o.dataset_id
JOIN staging.datasets d ON d.dataset_id=r.dataset_id
WHERE d.version='pr7-fixture-osm-moscow-v1' AND r.engine_version='pr7-fixture-v1'
  AND r.status='completed' AND o.status='accepted'
ORDER BY p.row_number;

-- 11. История версий, зафиксированных в отдельных учебных запусках.
-- Ожидание: 6 строк, у name_present разные версии.
SELECT r.run_id,r.status,rules.code,v.version_no
FROM validation.validation_runs r JOIN staging.datasets d USING (dataset_id)
JOIN validation.run_rules rr USING (run_id)
JOIN validation.rule_versions v USING (version_id)
JOIN validation.validation_rules rules USING (rule_id)
WHERE d.version='pr7-fixture-osm-moscow-v1' AND r.engine_version='pr7-fixture-v1'
ORDER BY r.run_id,rules.code;

-- 12. Сводный отчёт по результатам отдельных проверок.
-- Независимое агрегирование исключает размножение строк при JOIN.
WITH results AS (
    SELECT run_id,
           count(*) FILTER (WHERE status='passed') AS passed,
           count(*) FILTER (WHERE status='failed') AS failed,
           count(*) FILTER (WHERE status='not_applicable') AS not_applicable,
           count(*) FILTER (WHERE status='error') AS execution_errors
    FROM validation.validation_results GROUP BY run_id
), issues AS (
    SELECT res.run_id,
           count(*) FILTER (WHERE i.severity='error') AS critical_issues,
           count(*) FILTER (WHERE i.severity='warning') AS warnings
    FROM validation.validation_issues i JOIN validation.validation_results res USING(result_id)
    GROUP BY res.run_id
)
SELECT r.run_id,r.status,coalesce(res.passed,0) AS passed,
       coalesce(res.failed,0) AS failed,coalesce(res.not_applicable,0) AS not_applicable,
       coalesce(res.execution_errors,0) AS execution_errors,
       coalesce(i.critical_issues,0) AS critical_issues,coalesce(i.warnings,0) AS warnings
FROM validation.validation_runs r JOIN staging.datasets d USING (dataset_id)
LEFT JOIN results res USING (run_id) LEFT JOIN issues i USING (run_id)
WHERE d.version='pr7-fixture-osm-moscow-v1' AND r.engine_version='pr7-fixture-v1'
ORDER BY r.run_id;
