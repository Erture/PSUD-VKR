-- ПР 8. Проверки функций, процедур и триггеров с откатом.
-- Реальный датасет не изменяется. Тестовые запуски выполняются
-- на отдельной 12-строчной выборке ПР 7.
BEGIN;
CREATE TEMP TABLE pr8_tests(test_name TEXT PRIMARY KEY, result TEXT, details TEXT) ON COMMIT DROP;

DO $test$
DECLARE ds BIGINT; main_id BIGINT; rid BIGINT; ver BIGINT; run BIGINT;
    record_with_null BIGINT; result_status TEXT; result_message TEXT;
    n BIGINT; versions_before BIGINT; versions_after BIGINT;
    total BIGINT; admitted BIGINT; rejected_count BIGINT; pending_count BIGINT;
    run_state TEXT; old_run BIGINT; temp_rule BIGINT; error_count BIGINT;
BEGIN
    SELECT dataset_id INTO STRICT ds FROM staging.datasets WHERE version='pr7-fixture-osm-moscow-v1';
    SELECT dataset_id INTO STRICT main_id FROM staging.datasets WHERE version='osm-moscow-2026-12-15T21:24:17Z';
    SELECT rule_id INTO STRICT rid FROM validation.validation_rules WHERE code='geometry_present';
    SELECT version_id INTO STRICT ver FROM validation.rule_versions WHERE rule_id=rid ORDER BY version_no DESC LIMIT 1;
    SELECT record_id INTO STRICT record_with_null FROM staging.park_records WHERE dataset_id=ds AND geometry IS NULL ORDER BY row_number LIMIT 1;

    SELECT status,diagnostic INTO result_status,result_message FROM validation.evaluate_rule(record_with_null,ver);
    IF result_status IS DISTINCT FROM 'failed' THEN RAISE EXCEPTION 'Тест отсутствующей геометрии не пройден'; END IF;
    INSERT INTO pr8_tests VALUES('01. evaluate_rule: отсутствие геометрии','PASS',result_message);

    SELECT status INTO result_status FROM validation.evaluate_rule(
        (SELECT record_id FROM staging.park_records WHERE dataset_id=ds AND geometry IS NOT NULL ORDER BY row_number LIMIT 1),ver);
    IF result_status IS DISTINCT FROM 'passed' THEN RAISE EXCEPTION 'Тест существующей геометрии не пройден'; END IF;
    INSERT INTO pr8_tests VALUES('02. evaluate_rule: наличие геометрии','PASS',result_status);

    SELECT status INTO result_status FROM validation.evaluate_rule(record_with_null,
        (SELECT v.version_id FROM validation.rule_versions v JOIN validation.validation_rules r USING(rule_id)
        WHERE r.code='geometry_valid' ORDER BY v.version_no DESC LIMIT 1));
    IF result_status IS DISTINCT FROM 'not_applicable' THEN RAISE EXCEPTION 'Тест применимости не пройден'; END IF;
    INSERT INTO pr8_tests VALUES('03. evaluate_rule: неприменимость топологии','PASS',result_status);

    CALL validation.run_validation(ds,'analyst',run);
    SELECT s.total_records,s.accepted,s.rejected,s.pending,s.run_status,s.execution_errors
        INTO total,admitted,rejected_count,pending_count,run_state,error_count FROM validation.run_summary(run) s;
    IF total<>12 OR run_state<>'completed' OR pending_count<>0 OR error_count<>0
       OR admitted+rejected_count<>12 OR rejected_count<3 THEN RAISE EXCEPTION 'Некорректный итог запуска'; END IF;
    SELECT count(*) INTO n FROM validation.validation_results WHERE run_id=run;
    IF n<>84 THEN RAISE EXCEPTION 'Ожидалось 84 результата на 7 правил: %',n; END IF;
    INSERT INTO pr8_tests VALUES('04. run_validation: полный запуск','PASS',
        format('run=%s; принято=%s; отклонено=%s; результатов=%s',run,admitted,rejected_count,n));

    -- Ошибочные сценарии: вложенный блок откатывается при исключении.
    SELECT count(*) INTO n FROM validation.validation_runs;
    BEGIN
        CALL validation.run_validation(ds,'admin',run);
        RAISE EXCEPTION 'Тест не пройден: admin запустил проверку';
    EXCEPTION WHEN SQLSTATE '22023' THEN
        INSERT INTO pr8_tests VALUES('05. run_validation: неподходящая роль','PASS','Операция отклонена');
    END;
    IF (SELECT count(*) FROM validation.validation_runs)<>n THEN RAISE EXCEPTION 'Остался частичный запуск'; END IF;

    BEGIN
        CALL validation.run_validation(-1,'analyst',run);
        RAISE EXCEPTION 'Тест не пройден: неизвестный датасет';
    EXCEPTION WHEN SQLSTATE '22023' THEN
        INSERT INTO pr8_tests VALUES('06. run_validation: отсутствующий датасет','PASS','Операция отклонена');
    END;
    IF (SELECT count(*) FROM validation.validation_runs)<>n THEN RAISE EXCEPTION 'Остался частичный запуск'; END IF;

    SELECT count(*) INTO versions_before FROM validation.rule_versions WHERE rule_id=rid;
    CALL validation.save_rule_version('geometry_present','geometry_present','{}','{}',true,'error');
    SELECT count(*) INTO versions_after FROM validation.rule_versions WHERE rule_id=rid;
    IF versions_after<>versions_before+1 THEN RAISE EXCEPTION 'Версия не создана'; END IF;
    INSERT INTO pr8_tests VALUES('07. save_rule_version: новая версия','PASS',format('версий до=%s, после=%s',versions_before,versions_after));

    BEGIN
        CALL validation.save_rule_version('pr8_invalid_test','arbitrary_sql','{}','{}',true,'error');
        RAISE EXCEPTION 'Тест не пройден: неизвестный тип правила';
    EXCEPTION WHEN SQLSTATE '22023' THEN
        INSERT INTO pr8_tests VALUES('08. save_rule_version: неизвестный тип','PASS','Операция отклонена');
    END;
    IF EXISTS (SELECT 1 FROM validation.validation_rules WHERE code='pr8_invalid_test') THEN RAISE EXCEPTION 'Осталось ошибочное правило'; END IF;

    BEGIN
        UPDATE validation.rule_versions SET severity='warning' WHERE version_id=ver;
        RAISE EXCEPTION 'Тест не пройден: версия изменена';
    EXCEPTION WHEN raise_exception THEN
        IF SQLERRM NOT LIKE 'Версию правила нельзя%' THEN RAISE; END IF;
        INSERT INTO pr8_tests VALUES('09. Триггер: изменение версии','PASS','История защищена');
    END;

    SELECT run_id INTO STRICT old_run FROM validation.validation_runs
    WHERE dataset_id=ds AND engine_version='pr7-fixture-v1' AND status='completed';
    BEGIN
        UPDATE validation.validation_runs SET finished_at=clock_timestamp() WHERE run_id=old_run;
        RAISE EXCEPTION 'Тест не пройден: история изменена';
    EXCEPTION WHEN raise_exception THEN
        IF SQLERRM NOT LIKE 'История завершённого запуска%' THEN RAISE; END IF;
        INSERT INTO pr8_tests VALUES('10. Триггер: завершённый запуск','PASS','История защищена');
    END;
    BEGIN
        UPDATE validation.record_outcomes SET status='pending' WHERE run_id=old_run;
        RAISE EXCEPTION 'Тест не пройден: результат изменён';
    EXCEPTION WHEN raise_exception THEN
        IF SQLERRM NOT LIKE 'Дочерние данные завершённого запуска%' THEN RAISE; END IF;
        INSERT INTO pr8_tests VALUES('11. Триггер: дочерние результаты','PASS','История защищена');
    END;
    BEGIN
        UPDATE staging.park_records SET attributes='{}' WHERE record_id=record_with_null;
        RAISE EXCEPTION 'Тест не пройден: исходная запись изменена';
    EXCEPTION WHEN raise_exception THEN
        IF SQLERRM NOT LIKE 'Исходные записи неизменяемы%' THEN RAISE; END IF;
        INSERT INTO pr8_tests VALUES('12. Триггер: исходная запись','PASS','Исходный датасет защищён');
    END;

    CALL validation.save_rule_version('pr8_unused_test','geometry_present','{}','{}',true,'error',false);
    SELECT rule_id INTO STRICT temp_rule FROM validation.validation_rules WHERE code='pr8_unused_test';
    CALL validation.set_rule_active(temp_rule,true);
    IF NOT (SELECT active FROM validation.validation_rules WHERE rule_id=temp_rule) THEN RAISE EXCEPTION 'Правило не активировано'; END IF;
    CALL validation.set_rule_active(temp_rule,false);
    CALL validation.delete_rule(temp_rule);
    IF EXISTS (SELECT 1 FROM validation.rule_versions WHERE rule_id=temp_rule)
       OR EXISTS (SELECT 1 FROM validation.validation_rules WHERE rule_id=temp_rule) THEN RAISE EXCEPTION 'Правило не удалено'; END IF;
    INSERT INTO pr8_tests VALUES('13. Управление неиспользованным правилом','PASS','Активировано, деактивировано, удалено с версиями');

    BEGIN
        CALL validation.delete_rule(rid);
        RAISE EXCEPTION 'Тест не пройден: использованное правило удалено';
    EXCEPTION WHEN foreign_key_violation THEN
        INSERT INTO pr8_tests VALUES('14. Удаление использованного правила','PASS','Отклонено внешним ключом');
    END;
    IF EXISTS (SELECT 1 FROM validation.run_summary(-1)) THEN
        RAISE EXCEPTION 'Неизвестный запуск не должен возвращать строку';
    END IF;
    INSERT INTO pr8_tests VALUES('15. run_summary: неизвестный запуск','PASS','Пустой результат');

    BEGIN
        INSERT INTO validation.validation_runs(dataset_id,initiator_role,started_at,finished_at,status,engine_version)
        VALUES(ds,'analyst',clock_timestamp(),NULL,'running','pr8-incomplete-test')
        RETURNING run_id INTO run;
        UPDATE validation.validation_runs SET status='completed',finished_at=clock_timestamp() WHERE run_id=run;
        RAISE EXCEPTION 'Тест не пройден: завершён неполный запуск';
    EXCEPTION WHEN raise_exception THEN
        IF SQLERRM NOT LIKE 'Нельзя завершить запуск:%' THEN RAISE; END IF;
        INSERT INTO pr8_tests VALUES('16. Триггер: неполный запуск','PASS','Завершение запрещено');
    END;
    IF EXISTS (SELECT 1 FROM validation.validation_runs WHERE engine_version='pr8-incomplete-test') THEN
        RAISE EXCEPTION 'Остался частичный запуск';
    END IF;
    IF (SELECT count(*) FROM staging.park_records WHERE dataset_id=main_id)<>1355 THEN
        RAISE EXCEPTION 'Реальный датасет изменён';
    END IF;
END;
$test$;

SELECT test_name,result,details FROM pr8_tests ORDER BY test_name;
-- Все испытанные изменения (запуски, версии, тестовые правила) откатываются.
ROLLBACK;
