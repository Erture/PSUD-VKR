-- ПР 8. Пользовательские функции. FR-04, FR-09, FR-16.
BEGIN;

-- Проверить поддерживаемый тип правила и его параметры.
-- FR-04: произвольный SQL в параметрах не допускается.
CREATE OR REPLACE FUNCTION validation.assert_rule_definition(
    p_check_type TEXT, p_parameters JSONB, p_applicability JSONB
) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
    IF jsonb_typeof(p_parameters) IS DISTINCT FROM 'object'
       OR jsonb_typeof(p_applicability) IS DISTINCT FROM 'object' THEN
        RAISE EXCEPTION 'Параметры и применимость должны быть объектами JSON' USING ERRCODE='22023';
    END IF;
    IF p_applicability NOT IN ('{}'::jsonb, '{"geometry_present":true}'::jsonb) THEN
        RAISE EXCEPTION 'Неподдерживаемое условие применимости' USING ERRCODE='22023';
    END IF;
    CASE p_check_type
        WHEN 'geometry_present', 'geometry_valid', 'osm_identity', 'unique_osm_identity' THEN
            IF p_parameters <> '{}'::jsonb THEN
                RAISE EXCEPTION 'Тип % не принимает параметры', p_check_type USING ERRCODE='22023';
            END IF;
        WHEN 'attribute_present' THEN
            IF jsonb_typeof(p_parameters->'key') IS DISTINCT FROM 'string'
               OR NULLIF(btrim(p_parameters->>'key'),'') IS NULL
               OR p_parameters - ARRAY['key','trim'] <> '{}'::jsonb
               OR (p_parameters ? 'trim' AND jsonb_typeof(p_parameters->'trim') <> 'boolean') THEN
                RAISE EXCEPTION 'attribute_present: требуется key, необязательный trim (boolean)' USING ERRCODE='22023';
            END IF;
        WHEN 'attribute_equals' THEN
            IF jsonb_typeof(p_parameters->'key') IS DISTINCT FROM 'string'
               OR NULLIF(btrim(p_parameters->>'key'),'') IS NULL
               OR jsonb_typeof(p_parameters->'value') IS DISTINCT FROM 'string'
               OR p_parameters - ARRAY['key','value'] <> '{}'::jsonb THEN
                RAISE EXCEPTION 'attribute_equals: требуются строковые key и value' USING ERRCODE='22023';
            END IF;
        WHEN 'geometry_type' THEN
            IF jsonb_typeof(p_parameters->'allowed') IS DISTINCT FROM 'array'
               OR p_parameters - 'allowed' <> '{}'::jsonb THEN
                RAISE EXCEPTION 'geometry_type: требуется массив allowed' USING ERRCODE='22023';
            END IF;
            IF jsonb_array_length(p_parameters->'allowed')=0 OR EXISTS (
                SELECT 1 FROM jsonb_array_elements(p_parameters->'allowed') AS a(value)
                WHERE jsonb_typeof(a.value) <> 'string'
                   OR a.value #>> '{}' NOT IN ('Point','MultiPoint','LineString','MultiLineString','Polygon','MultiPolygon','GeometryCollection')
            ) THEN
                RAISE EXCEPTION 'geometry_type: некорректный список allowed' USING ERRCODE='22023';
            END IF;
        ELSE
            RAISE EXCEPTION 'Неподдерживаемый тип проверки: %',p_check_type USING ERRCODE='22023';
    END CASE;
END;
$$;

-- FR-09. Проверка одной записи одной неизменяемой версией правила.
-- Возвращает passed, failed, not_applicable либо error и диагностику.
CREATE OR REPLACE FUNCTION validation.evaluate_rule(
    p_record_id BIGINT, p_version_id BIGINT
) RETURNS TABLE(status TEXT, diagnostic TEXT)
LANGUAGE plpgsql STABLE AS $$
DECLARE
    rec staging.park_records%ROWTYPE;
    ver validation.rule_versions%ROWTYPE;
    ok BOOLEAN;
    msg TEXT;
    val TEXT;
    attr JSONB;
BEGIN
    SELECT * INTO STRICT rec FROM staging.park_records WHERE record_id=p_record_id;
    SELECT * INTO STRICT ver FROM validation.rule_versions WHERE version_id=p_version_id;
    BEGIN
        PERFORM validation.assert_rule_definition(ver.check_type,ver.parameters,ver.applicability);
        IF ver.applicability @> '{"geometry_present":true}'::jsonb
           AND (rec.geometry IS NULL OR ST_IsEmpty(rec.geometry)) THEN
            RETURN QUERY SELECT 'not_applicable'::text,'Геометрия отсутствует или пуста'::text;
            RETURN;
        END IF;

        CASE ver.check_type
            WHEN 'geometry_present' THEN
                ok := rec.geometry IS NOT NULL AND NOT coalesce(ST_IsEmpty(rec.geometry),true);
                msg := 'Геометрия отсутствует или пуста';
            WHEN 'geometry_valid' THEN
                ok := coalesce(ST_IsValid(rec.geometry,0),false);
                msg := CASE WHEN rec.geometry IS NULL THEN 'Геометрия отсутствует'
                            ELSE ST_IsValidReason(rec.geometry) END;
            WHEN 'geometry_type' THEN
                ok := rec.geometry IS NOT NULL
                      AND (ver.parameters->'allowed') ? replace(ST_GeometryType(rec.geometry),'ST_','');
                msg := 'Тип геометрии не входит в допустимый набор';
            WHEN 'osm_identity' THEN
                ok := rec.osm_type IN ('node','way','relation') AND rec.osm_id > 0;
                msg := 'Некорректный идентификатор или тип объекта OSM';
            WHEN 'unique_osm_identity' THEN
                IF rec.osm_type IS NULL OR rec.osm_type NOT IN ('node','way','relation')
                   OR rec.osm_id IS NULL OR rec.osm_id <= 0 THEN
                    RETURN QUERY SELECT 'not_applicable'::text,'Некорректный идентификатор; отдельная проверка'::text;
                    RETURN;
                END IF;
                ok := NOT EXISTS (SELECT 1 FROM staging.park_records p
                    WHERE p.dataset_id=rec.dataset_id AND p.osm_type=rec.osm_type
                      AND p.osm_id=rec.osm_id AND p.record_id<>rec.record_id);
                msg := 'В датасете повторяется пара (osm_type, osm_id)';
            WHEN 'attribute_present' THEN
                attr := rec.attributes->(ver.parameters->>'key');
                val := rec.attributes->>(ver.parameters->>'key');
                IF coalesce((ver.parameters->>'trim')::boolean,true) THEN val := btrim(val); END IF;
                ok := jsonb_typeof(attr)='string' AND NULLIF(val,'') IS NOT NULL;
                msg := 'Атрибут отсутствует, пуст или не является строкой: ' || (ver.parameters->>'key');
            WHEN 'attribute_equals' THEN
                attr := rec.attributes->(ver.parameters->>'key');
                ok := jsonb_typeof(attr)='string' AND attr=ver.parameters->'value';
                msg := 'Атрибут не соответствует требуемому значению: ' || (ver.parameters->>'key');
            ELSE RAISE EXCEPTION 'Неизвестный тип проверки';
        END CASE;
        RETURN QUERY SELECT CASE WHEN coalesce(ok,false) THEN 'passed' ELSE 'failed' END,
                            CASE WHEN coalesce(ok,false) THEN NULL::text ELSE msg END;
    EXCEPTION WHEN OTHERS THEN
        RETURN QUERY SELECT 'error'::text, ('Ошибка выполнения проверки: '||SQLERRM)::text;
    END;
END;
$$;

-- FR-16. Единый алгоритм допуска для процедуры и контрольного триггера.
-- Отсутствие хотя бы одного результата либо ошибка выполнения => pending.
-- Блокируют failed обязательной проверки или failed с критичностью error.
CREATE OR REPLACE FUNCTION validation.derive_outcome_status(p_outcome_id BIGINT)
RETURNS TEXT LANGUAGE sql STABLE AS $$
WITH aggregate_checks AS (
    SELECT count(rr.run_rule_id) AS expected,
           count(res.result_id) AS actual,
           count(*) FILTER (WHERE res.status='error') AS execution_errors,
           count(*) FILTER (WHERE res.status='failed' AND (v.mandatory OR v.severity='error')) AS blockers
    FROM validation.record_outcomes o
    LEFT JOIN validation.run_rules rr ON rr.run_id=o.run_id
    LEFT JOIN validation.rule_versions v ON v.version_id=rr.version_id
    LEFT JOIN validation.validation_results res
        ON res.outcome_id=o.outcome_id AND res.run_rule_id=rr.run_rule_id AND res.run_id=o.run_id
    WHERE o.outcome_id=p_outcome_id
)
SELECT CASE WHEN expected=0 OR expected<>actual OR execution_errors>0 THEN 'pending'
            WHEN blockers>0 THEN 'rejected' ELSE 'accepted' END
FROM aggregate_checks;
$$;

-- FR-14. Сводка по выбранному запуску, без интегрального процента пригодности.
CREATE OR REPLACE FUNCTION validation.run_summary(p_run_id BIGINT)
RETURNS TABLE(run_id BIGINT, run_status TEXT, total_records BIGINT,
    accepted BIGINT, rejected BIGINT, pending BIGINT, passed_checks BIGINT,
    failed_checks BIGINT, not_applicable BIGINT, execution_errors BIGINT,
    critical_issues BIGINT, warnings BIGINT)
LANGUAGE sql STABLE AS $$
SELECT r.run_id,r.status,
       (SELECT count(*) FROM staging.park_records p WHERE p.dataset_id=r.dataset_id),
       o.accepted,o.rejected,o.pending,c.passed,c.failed,c.na,c.errors,i.critical,i.warnings
FROM validation.validation_runs r
CROSS JOIN LATERAL (
    SELECT count(*) FILTER (WHERE status='accepted') AS accepted,
           count(*) FILTER (WHERE status='rejected') AS rejected,
           count(*) FILTER (WHERE status='pending') AS pending
    FROM validation.record_outcomes oo WHERE oo.run_id=r.run_id
) o
CROSS JOIN LATERAL (
    SELECT count(*) FILTER (WHERE status='passed') AS passed,
           count(*) FILTER (WHERE status='failed') AS failed,
           count(*) FILTER (WHERE status='not_applicable') AS na,
           count(*) FILTER (WHERE status='error') AS errors
    FROM validation.validation_results cc WHERE cc.run_id=r.run_id
) c
CROSS JOIN LATERAL (
    SELECT count(*) FILTER (WHERE x.severity='error') AS critical,
           count(*) FILTER (WHERE x.severity='warning') AS warnings
    FROM validation.validation_issues x JOIN validation.validation_results res USING(result_id)
    WHERE res.run_id=r.run_id
) i
WHERE r.run_id=p_run_id;
$$;
COMMIT;
