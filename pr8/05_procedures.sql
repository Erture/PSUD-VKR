-- ПР 8. Хранимые процедуры. FR-04–10, FR-16.
BEGIN;

-- Создать правило с первой версией или добавить новую версию существующего.
-- Активность уже существующего правила не меняется этой операцией.
CREATE OR REPLACE PROCEDURE validation.save_rule_version(
    p_code TEXT, p_check_type TEXT, p_parameters JSONB, p_applicability JSONB,
    p_mandatory BOOLEAN, p_severity TEXT, p_active BOOLEAN DEFAULT FALSE
) LANGUAGE plpgsql AS $$
DECLARE rid BIGINT; next_version INTEGER;
BEGIN
    PERFORM validation.assert_rule_definition(p_check_type,p_parameters,p_applicability);
    IF NULLIF(btrim(p_code),'') IS NULL OR p_mandatory IS NULL OR p_active IS NULL
       OR p_severity IS NULL OR p_severity NOT IN ('error','warning') THEN
        RAISE EXCEPTION 'Некорректные данные правила' USING ERRCODE='22023';
    END IF;
    INSERT INTO validation.validation_rules(code,active) VALUES(p_code,p_active)
    ON CONFLICT(code) DO NOTHING;
    SELECT rule_id INTO STRICT rid FROM validation.validation_rules WHERE code=p_code FOR UPDATE;
    SELECT coalesce(max(version_no),0)+1 INTO next_version
    FROM validation.rule_versions WHERE rule_id=rid;
    INSERT INTO validation.rule_versions(rule_id,version_no,check_type,parameters,applicability,mandatory,severity)
        VALUES(rid,next_version,p_check_type,p_parameters,p_applicability,p_mandatory,p_severity);
END;
$$;

-- FR-07: включение/выключение правила влияет только на будущие запуски.
CREATE OR REPLACE PROCEDURE validation.set_rule_active(p_rule_id BIGINT,p_active BOOLEAN)
LANGUAGE plpgsql AS $$
BEGIN
    IF p_active IS NULL THEN RAISE EXCEPTION 'Активность не может быть NULL' USING ERRCODE='22023'; END IF;
    UPDATE validation.validation_rules SET active=p_active WHERE rule_id=p_rule_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'Правило не найдено: %',p_rule_id USING ERRCODE='22023'; END IF;
END;
$$;

-- FR-06: удаление неиспользованного правила; FK защищает историю.
CREATE OR REPLACE PROCEDURE validation.delete_rule(p_rule_id BIGINT)
LANGUAGE plpgsql AS $$
BEGIN
    DELETE FROM validation.validation_rules WHERE rule_id=p_rule_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'Правило не найдено: %',p_rule_id USING ERRCODE='22023'; END IF;
END;
$$;

-- FR-08–10,16: выполнить полный запуск на зарегистрированном датасете,
-- сохранить зафиксированные версии правил, результаты и нарушения.
-- CALL validation.run_validation(dataset_id,'analyst',NULL);
-- Операция атомарна; внутренние ошибки отдельных проверок фиксируются,
-- а структурная ошибка откатывает всю операцию.
CREATE OR REPLACE PROCEDURE validation.run_validation(
    IN p_dataset_id BIGINT, IN p_initiator_role TEXT, INOUT p_run_id BIGINT DEFAULT NULL
) LANGUAGE plpgsql AS $$
BEGIN
    IF p_initiator_role IS DISTINCT FROM 'analyst' THEN
        RAISE EXCEPTION 'Запуск валидации разрешён роли analyst' USING ERRCODE='22023';
    END IF;
    -- Реальная авторизация и права EXECUTE будут настроены в ПР 9.
    PERFORM 1 FROM staging.datasets WHERE dataset_id=p_dataset_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Датасет не найден: %',p_dataset_id USING ERRCODE='22023'; END IF;
    IF NOT EXISTS (SELECT 1 FROM staging.park_records WHERE dataset_id=p_dataset_id) THEN
        RAISE EXCEPTION 'Датасет не содержит записей' USING ERRCODE='22023';
    END IF;
    -- На время регистрации и выполнения используем единый снимок правил.
    LOCK TABLE validation.validation_rules, validation.rule_versions IN SHARE MODE;
    IF EXISTS (
        SELECT 1 FROM validation.validation_rules r WHERE r.active
        AND NOT EXISTS (SELECT 1 FROM validation.rule_versions v WHERE v.rule_id=r.rule_id)
    ) THEN RAISE EXCEPTION 'Активное правило не имеет версии' USING ERRCODE='22023'; END IF;
    IF NOT EXISTS (
        SELECT 1 FROM validation.validation_rules r
        JOIN LATERAL (SELECT mandatory FROM validation.rule_versions v WHERE v.rule_id=r.rule_id ORDER BY version_no DESC LIMIT 1) v ON true
        WHERE r.active AND v.mandatory
    ) THEN RAISE EXCEPTION 'Нужна хотя бы одна активная обязательная проверка' USING ERRCODE='22023'; END IF;

    INSERT INTO validation.validation_runs(dataset_id,initiator_role,started_at,finished_at,status,engine_version)
        VALUES(p_dataset_id,p_initiator_role,clock_timestamp(),NULL,'running','pr8-sql-v1')
        RETURNING run_id INTO p_run_id;
    INSERT INTO validation.run_rules(run_id,version_id)
        SELECT p_run_id,v.version_id FROM validation.validation_rules r
        JOIN LATERAL (SELECT version_id FROM validation.rule_versions
                      WHERE rule_id=r.rule_id ORDER BY version_no DESC LIMIT 1) v ON true WHERE r.active;
    INSERT INTO validation.record_outcomes(run_id,record_id,dataset_id,status)
        SELECT p_run_id,record_id,p_dataset_id,'pending' FROM staging.park_records
        WHERE dataset_id=p_dataset_id;
    INSERT INTO validation.validation_results(outcome_id,run_rule_id,run_id,status,diagnostic)
        SELECT o.outcome_id,rr.run_rule_id,p_run_id,x.status,x.diagnostic
        FROM validation.record_outcomes o JOIN validation.run_rules rr ON rr.run_id=o.run_id
        CROSS JOIN LATERAL validation.evaluate_rule(o.record_id,rr.version_id) x
        WHERE o.run_id=p_run_id;
    INSERT INTO validation.validation_issues(result_id,reason,severity)
        SELECT res.result_id,res.diagnostic,v.severity
        FROM validation.validation_results res
        JOIN validation.run_rules rr ON rr.run_rule_id=res.run_rule_id AND rr.run_id=res.run_id
        JOIN validation.rule_versions v ON v.version_id=rr.version_id
        WHERE res.run_id=p_run_id AND res.status='failed';
    UPDATE validation.record_outcomes o SET status=validation.derive_outcome_status(o.outcome_id)
        WHERE o.run_id=p_run_id;
    UPDATE validation.validation_runs SET finished_at=clock_timestamp(),
        status=CASE WHEN EXISTS (SELECT 1 FROM validation.record_outcomes WHERE run_id=p_run_id AND status='pending')
                    THEN 'failed' ELSE 'completed' END WHERE run_id=p_run_id;
END;
$$;
COMMIT;
