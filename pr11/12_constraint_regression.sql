-- ПР 11. Выполнить весь скрипт в DBeaver под postgres.
-- Все тестовые строки откатываются, identity-счётчики могут увеличиться.
BEGIN;
CREATE TEMP TABLE pr11_results (
    id TEXT PRIMARY KEY,
    result TEXT,
    details TEXT
) ON COMMIT DROP;
DO $$
DECLARE
    sid BIGINT;
    ds BIGINT;
    rid BIGINT;
    code_test TEXT := 'pr11-' || md5(random()::text || clock_timestamp()::text);
    state TEXT;
    version_test BIGINT;
    run_test BIGINT;
BEGIN
    INSERT INTO staging.data_sources(code,name)
    VALUES(code_test,'Учебная проверка ПР 11') RETURNING source_id INTO sid;
    INSERT INTO staging.datasets(source_id,received_at,loaded_at,version)
    VALUES(sid,clock_timestamp(),clock_timestamp(),code_test) RETURNING dataset_id INTO ds;
    INSERT INTO staging.park_records(dataset_id,row_number,raw_payload)
    VALUES(ds,1,'{}') RETURNING record_id INTO rid;
    INSERT INTO pr11_results VALUES('TC-001','Passed','Минимальный допустимый row_number=1; запись создана');
    BEGIN
        INSERT INTO staging.park_records(dataset_id,row_number,raw_payload) VALUES(ds,0,'{}');
        RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='Ожидался CHECK';
    EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS state=RETURNED_SQLSTATE;
        INSERT INTO pr11_results VALUES('TC-002',CASE WHEN state='23514' THEN 'Passed' ELSE 'Failed' END,state);
    END;
    BEGIN
        INSERT INTO staging.data_sources(source_id,code,name) OVERRIDING SYSTEM VALUE
        VALUES(sid,code_test||'-pk','Повтор PK');
        RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='Ожидался PRIMARY KEY';
    EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS state=RETURNED_SQLSTATE;
        INSERT INTO pr11_results VALUES('TC-003',CASE WHEN state='23505' THEN 'Passed' ELSE 'Failed' END,state);
    END;
    BEGIN
        INSERT INTO staging.data_sources(code,name) VALUES(code_test,'Повтор кода');
        RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='Ожидался UNIQUE';
    EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS state=RETURNED_SQLSTATE;
        INSERT INTO pr11_results VALUES('TC-004',CASE WHEN state='23505' THEN 'Passed' ELSE 'Failed' END,state);
    END;
    BEGIN
        INSERT INTO staging.datasets(source_id,received_at,loaded_at,version)
        VALUES(-1,clock_timestamp(),clock_timestamp(),code_test||'-fk');
        RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='Ожидался FOREIGN KEY';
    EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS state=RETURNED_SQLSTATE;
        INSERT INTO pr11_results VALUES('TC-005',CASE WHEN state='23503' THEN 'Passed' ELSE 'Failed' END,state);
    END;
    BEGIN
        INSERT INTO staging.park_records(dataset_id,row_number,raw_payload) VALUES(ds,2,NULL);
        RAISE EXCEPTION USING ERRCODE='P0001',MESSAGE='Ожидался NOT NULL';
    EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS state=RETURNED_SQLSTATE;
        INSERT INTO pr11_results VALUES('TC-006',CASE WHEN state='23502' THEN 'Passed' ELSE 'Failed' END,state);
    END;
    SELECT min(version_id) INTO version_test FROM validation.rule_versions;
    SELECT min(run_id) INTO run_test FROM validation.validation_runs WHERE status='completed';
    IF version_test IS NULL OR run_test IS NULL THEN
        INSERT INTO pr11_results VALUES('TC-020','Blocked','Нет версии правила или завершённого запуска'),
            ('TC-021','Blocked','Нет версии правила или завершённого запуска');
    ELSE
        BEGIN
            UPDATE validation.rule_versions SET parameters=parameters WHERE version_id=version_test;
            RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='Ожидался запрет изменения версии';
        EXCEPTION WHEN OTHERS THEN
            GET STACKED DIAGNOSTICS state=RETURNED_SQLSTATE;
            INSERT INTO pr11_results VALUES('TC-020',CASE WHEN state='P0001' THEN 'Passed' ELSE 'Failed' END,state);
        END;
        BEGIN
            UPDATE validation.validation_runs SET finished_at=finished_at WHERE run_id=run_test;
            RAISE EXCEPTION USING ERRCODE='P0002',MESSAGE='Ожидался запрет изменения истории';
        EXCEPTION WHEN OTHERS THEN
            GET STACKED DIAGNOSTICS state=RETURNED_SQLSTATE;
            INSERT INTO pr11_results VALUES('TC-021',CASE WHEN state='P0001' THEN 'Passed' ELSE 'Failed' END,state);
        END;
    END IF;
END;
$$;
SELECT * FROM pr11_results ORDER BY id;
ROLLBACK;
