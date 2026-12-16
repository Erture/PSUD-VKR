-- ПР 9. Проверка реальных прав прикладных учётных записей через SET LOCAL ROLE.
-- Выполнять суперпользователем. Ошибочные сценарии должны давать SQLSTATE 42501.
-- Все тестовые изменения откатываются; значения identity могут продвинуться.
BEGIN;
CREATE TEMP TABLE pr9_tests(test_name TEXT PRIMARY KEY, result TEXT, details TEXT) ON COMMIT DROP;

DO $tests$
DECLARE
    base_id BIGINT;
    sample JSONB;
    new_dataset BIGINT;
    test_run BIGINT;
    test_rule BIGINT;
    known_run BIGINT;
    n BIGINT;
    st TEXT;
BEGIN
    IF NOT (SELECT rolsuper FROM pg_roles WHERE rolname=current_user) THEN
        RAISE EXCEPTION 'Тесты выполняются с административного подключения';
    END IF;
    SELECT dataset_id INTO STRICT base_id
    FROM staging.datasets WHERE version='osm-moscow-2026-12-15T21:24:17Z';
    SELECT max(run_id) INTO known_run FROM validation.validation_runs WHERE dataset_id=base_id AND status='completed';
    IF known_run IS NULL THEN RAISE EXCEPTION 'Сначала выполните рабочую валидацию ПР 8'; END IF;
    SELECT jsonb_build_array(jsonb_build_object(
        'row_number',1,'osm_type',p.osm_type,'osm_id',p.osm_id,
        'raw_payload',p.raw_payload,'attributes',p.attributes,'geometry_wkt',ST_AsText(p.geometry)
    )) INTO STRICT sample FROM staging.park_records p
    WHERE p.dataset_id=base_id AND p.osm_type='node' LIMIT 1;

    -- 1. Аналитик читает зарегистрированный датасет.
    EXECUTE 'SET LOCAL ROLE psud_app_analyst';
    SELECT count(*) INTO n FROM staging.park_records WHERE dataset_id=base_id;
    EXECUTE 'RESET ROLE';
    IF n<>1355 THEN RAISE EXCEPTION 'Неполная выборка'; END IF;
    INSERT INTO pr9_tests VALUES('01. Аналитик: чтение исходных записей','PASS',format('SELECT: %s записей',n));

    -- 2. Администратор читает историю и сводку результатов.
    EXECUTE 'SET LOCAL ROLE psud_app_admin';
    SELECT run_status INTO st FROM validation.run_summary(known_run);
    EXECUTE 'RESET ROLE';
    IF st IS DISTINCT FROM 'completed' THEN RAISE EXCEPTION 'Сводка недоступна'; END IF;
    INSERT INTO pr9_tests VALUES('02. Администратор: чтение результатов','PASS','run_summary доступна');

    -- 3. Аналитик регистрирует новый набор через разрешённую процедуру.
    EXECUTE 'SET LOCAL ROLE psud_app_analyst';
    CALL staging.register_osm_dataset(clock_timestamp(),'pr9-role-test',sample,new_dataset);
    SELECT count(*) INTO n FROM staging.park_records WHERE dataset_id=new_dataset;
    EXECUTE 'RESET ROLE';
    IF n<>1 THEN RAISE EXCEPTION 'Регистрация не завершена'; END IF;
    INSERT INTO pr9_tests VALUES('03. Аналитик: регистрация датасета','PASS',format('dataset=%s; записей=%s',new_dataset,n));

    -- 4. Аналитик запускает валидацию без прямого INSERT в таблицы validation.
    EXECUTE 'SET LOCAL ROLE psud_app_analyst';
    CALL validation.run_validation(new_dataset,'analyst',test_run);
    SELECT run_status INTO st FROM validation.run_summary(test_run);
    SELECT count(*) INTO n FROM validation.validation_results WHERE run_id=test_run;
    EXECUTE 'RESET ROLE';
    IF st IS DISTINCT FROM 'completed' OR n<>7 THEN RAISE EXCEPTION 'Валидация не завершена'; END IF;
    INSERT INTO pr9_tests VALUES('04. Аналитик: запуск и сохранение валидации','PASS',format('run=%s; %s проверок',test_run,n));

    -- 5. Администратор создаёт две версии правила, меняет активность и удаляет.
    EXECUTE 'SET LOCAL ROLE psud_app_admin';
    CALL validation.save_rule_version('pr9-access-test','geometry_present','{}','{}',true,'error',false);
    CALL validation.save_rule_version('pr9-access-test','geometry_present','{}','{}',true,'error',false);
    SELECT rule_id INTO STRICT test_rule FROM validation.validation_rules WHERE code='pr9-access-test';
    SELECT count(*) INTO n FROM validation.rule_versions WHERE rule_id=test_rule;
    CALL validation.set_rule_active(test_rule,true);
    IF NOT (SELECT active FROM validation.validation_rules WHERE rule_id=test_rule) THEN
        RAISE EXCEPTION 'Правило не активировано';
    END IF;
    CALL validation.set_rule_active(test_rule,false);
    CALL validation.delete_rule(test_rule);
    IF EXISTS (SELECT 1 FROM validation.validation_rules WHERE rule_id=test_rule) THEN
        RAISE EXCEPTION 'Правило не удалено';
    END IF;
    EXECUTE 'RESET ROLE';
    IF n<>2 THEN RAISE EXCEPTION 'Версионирование не выполнено'; END IF;
    INSERT INTO pr9_tests VALUES('05. Администратор: управление правилами','PASS','Созданы две версии, активация/деактивация, удаление');

    -- Отрицательные тесты ловят именно insufficient_privilege (42501).
    -- Исключение RAISE при нежелательном успехе не перехватывается.
    BEGIN
        EXECUTE 'SET LOCAL ROLE psud_app_analyst';
        CALL validation.save_rule_version('pr9-forbidden','geometry_present','{}','{}',true,'error',false);
        RAISE EXCEPTION 'Аналитик смог создать правило';
    EXCEPTION WHEN insufficient_privilege THEN
        EXECUTE 'RESET ROLE';
        INSERT INTO pr9_tests VALUES('06. Аналитик: создание правила','PASS','Отказ 42501');
    END;

    BEGIN
        EXECUTE 'SET LOCAL ROLE psud_app_admin';
        CALL validation.run_validation(new_dataset,'analyst',test_run);
        RAISE EXCEPTION 'Администратор смог запустить валидацию';
    EXCEPTION WHEN insufficient_privilege THEN
        EXECUTE 'RESET ROLE';
        INSERT INTO pr9_tests VALUES('07. Администратор: запуск с подменой роли','PASS','Отказ 42501');
    END;

    BEGIN
        EXECUTE 'SET LOCAL ROLE psud_app_admin';
        CALL staging.register_osm_dataset(clock_timestamp(),'pr9-forbidden',sample,new_dataset);
        RAISE EXCEPTION 'Администратор смог зарегистрировать датасет';
    EXCEPTION WHEN insufficient_privilege THEN
        EXECUTE 'RESET ROLE';
        INSERT INTO pr9_tests VALUES('08. Администратор: регистрация датасета','PASS','Отказ 42501');
    END;

    BEGIN
        EXECUTE 'SET LOCAL ROLE psud_app_analyst';
        UPDATE staging.park_records SET attributes='{}' WHERE FALSE;
        RAISE EXCEPTION 'Аналитик получил прямой UPDATE';
    EXCEPTION WHEN insufficient_privilege THEN
        EXECUTE 'RESET ROLE';
        INSERT INTO pr9_tests VALUES('09. Аналитик: прямое изменение исходных данных','PASS','Отказ 42501');
    END;

    BEGIN
        EXECUTE 'SET LOCAL ROLE psud_app_admin';
        UPDATE validation.validation_rules SET active=false WHERE FALSE;
        RAISE EXCEPTION 'Администратор получил прямой UPDATE';
    EXCEPTION WHEN insufficient_privilege THEN
        EXECUTE 'RESET ROLE';
        INSERT INTO pr9_tests VALUES('10. Администратор: обход процедуры управления правилами','PASS','Отказ 42501');
    END;

    BEGIN
        EXECUTE 'SET LOCAL ROLE psud_app_analyst';
        INSERT INTO validation.validation_runs(dataset_id,initiator_role,started_at,status,engine_version)
            SELECT base_id,'analyst',clock_timestamp(),'running','forbidden' WHERE FALSE;
        RAISE EXCEPTION 'Аналитик получил прямой INSERT в историю';
    EXCEPTION WHEN insufficient_privilege THEN
        EXECUTE 'RESET ROLE';
        INSERT INTO pr9_tests VALUES('11. Аналитик: прямое создание запуска','PASS','Отказ 42501');
    END;

    BEGIN
        EXECUTE 'SET LOCAL ROLE psud_app_admin';
        DELETE FROM validation.validation_results WHERE FALSE;
        RAISE EXCEPTION 'Администратор получил прямой DELETE';
    EXCEPTION WHEN insufficient_privilege THEN
        EXECUTE 'RESET ROLE';
        INSERT INTO pr9_tests VALUES('12. Администратор: удаление исторических результатов','PASS','Отказ 42501');
    END;

    -- Проверка атомарности регистрации: одинаковые row_number в двух строках.
    -- Здесь операция разрешена, но должна быть отклонена по UNIQUE.
    BEGIN
        EXECUTE 'SET LOCAL ROLE psud_app_analyst';
        CALL staging.register_osm_dataset(clock_timestamp(),'pr9-invalid-test',sample||sample,new_dataset);
        RAISE EXCEPTION 'Нарушение уникальности не отклонено';
    EXCEPTION WHEN unique_violation THEN
        EXECUTE 'RESET ROLE';
        IF EXISTS (SELECT 1 FROM staging.datasets WHERE version='pr9-invalid-test') THEN
            RAISE EXCEPTION 'Остался частично зарегистрированный датасет';
        END IF;
        INSERT INTO pr9_tests VALUES('13. Аналитик: атомарность ошибочной регистрации','PASS','Отказ 23505; частичных данных нет');
    END;

    -- SET ROLE под суперпользователем проверяет права операций, но не
    -- аутентификацию. Отсутствие лишнего членства проверяем по каталогам.
    IF pg_has_role('psud_app_analyst','psud_admin','MEMBER')
       OR pg_has_role('psud_app_admin','psud_analyst','MEMBER')
       OR pg_has_role('psud_app_analyst','psud_executor','MEMBER')
       OR pg_has_role('psud_app_admin','psud_executor','MEMBER')
       OR EXISTS (SELECT 1 FROM pg_roles WHERE rolname IN ('psud_app_admin','psud_app_analyst')
            AND (rolsuper OR rolcreaterole OR rolcreatedb OR rolbypassrls)) THEN
        RAISE EXCEPTION 'Обнаружено избыточное членство или полномочия';
    END IF;
    INSERT INTO pr9_tests VALUES('14. Отсутствие избыточного членства','PASS','Роли разделены, executor недоступен');

    IF EXISTS (
        SELECT 1 FROM information_schema.tables t
        CROSS JOIN (VALUES('psud_app_analyst'),('psud_app_admin')) a(role_name)
        WHERE t.table_schema IN ('staging','validation','core')
        AND has_table_privilege(a.role_name,format('%I.%I',t.table_schema,t.table_name),
            'INSERT,UPDATE,DELETE,TRUNCATE,TRIGGER,REFERENCES,MAINTAIN')
    ) OR EXISTS (
            SELECT 1 FROM information_schema.tables t
            CROSS JOIN (VALUES('psud_app_analyst'),('psud_app_admin')) a(role_name)
            WHERE t.table_schema IN ('staging','validation','core')
              AND has_any_column_privilege(a.role_name,format('%I.%I',t.table_schema,t.table_name),'INSERT,UPDATE,REFERENCES')
    ) THEN RAISE EXCEPTION 'Найдены избыточные права на таблицы или столбцы'; END IF;
    IF has_schema_privilege('psud_app_analyst','public','CREATE')
       OR has_schema_privilege('psud_app_admin','public','CREATE')
       OR has_schema_privilege('psud_app_analyst','staging','CREATE')
       OR has_schema_privilege('psud_app_admin','validation','CREATE') THEN
        RAISE EXCEPTION 'Найдены избыточные права на схемы';
    END IF;
    INSERT INTO pr9_tests VALUES('15. Отсутствие прямых прав записи и DDL','PASS','Найдены только разрешённые права');
END;
$tests$;

SELECT test_name,result,details FROM pr9_tests ORDER BY test_name;
ROLLBACK;
