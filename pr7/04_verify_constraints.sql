-- ПР 7. Проверки фактического отклонения некорректных операций.
-- Каждая попытка выполняется в под-транзакции PL/pgSQL.
-- Если нарушение не отклонено, скрипт аварийно завершается.
-- ROLLBACK оставляет содержимое таблиц неизменным (счётчики identity
-- PostgreSQL могут продвинуться, что не нарушает целостность).
BEGIN;
CREATE TEMP TABLE pr7_constraint_test(test_name TEXT, expected_sqlstate TEXT, result TEXT) ON COMMIT DROP;
DO $tests$
DECLARE
    ds BIGINT;
    source_code TEXT;
    sample_record BIGINT;
    fixture_run BIGINT;
BEGIN
    SELECT d.dataset_id,s.code INTO STRICT ds,source_code
    FROM staging.datasets d JOIN staging.data_sources s USING(source_id)
    WHERE d.version='osm-moscow-2026-12-15T21:24:17Z' AND s.code='osm';

    BEGIN
        INSERT INTO staging.data_sources(code,name) VALUES(source_code,'Duplicate test');
        RAISE EXCEPTION 'UNIQUE не отклонил дубликат';
    EXCEPTION WHEN unique_violation THEN
        INSERT INTO pr7_constraint_test VALUES('UNIQUE: код источника','23505','PASS');
    END;

    BEGIN
        INSERT INTO staging.datasets(source_id,received_at,loaded_at,version)
        VALUES(-1,clock_timestamp(),clock_timestamp(),'pr7-invalid-fk');
        RAISE EXCEPTION 'FK не отклонил ссылку';
    EXCEPTION WHEN foreign_key_violation THEN
        INSERT INTO pr7_constraint_test VALUES('FK: отсутствующий источник','23503','PASS');
    END;

    BEGIN
        INSERT INTO staging.data_sources(code,name) VALUES('','Invalid code');
        RAISE EXCEPTION 'CHECK допустил пустой код';
    EXCEPTION WHEN check_violation THEN
        INSERT INTO pr7_constraint_test VALUES('CHECK: пустой код','23514','PASS');
    END;

    BEGIN
        INSERT INTO staging.park_records(dataset_id,row_number,raw_payload) VALUES(ds,0,'{}');
        RAISE EXCEPTION 'CHECK допустил номер строки 0';
    EXCEPTION WHEN check_violation THEN
        INSERT INTO pr7_constraint_test VALUES('CHECK: номер строки 0','23514','PASS');
    END;

    BEGIN
        INSERT INTO staging.park_records(dataset_id,row_number,raw_payload) VALUES(ds,999999,NULL);
        RAISE EXCEPTION 'NOT NULL допустил пустой raw_payload';
    EXCEPTION WHEN not_null_violation THEN
        INSERT INTO pr7_constraint_test VALUES('NOT NULL: raw_payload','23502','PASS');
    END;

    BEGIN
        INSERT INTO validation.validation_runs(dataset_id,initiator_role,started_at,finished_at,status,engine_version)
        VALUES(ds,'analyst',clock_timestamp(),NULL,'completed','pr7-test');
        RAISE EXCEPTION 'CHECK допустил незаконченный completed';
    EXCEPTION WHEN check_violation THEN
        INSERT INTO pr7_constraint_test VALUES('CHECK: completed без finished_at','23514','PASS');
    END;

    SELECT record_id INTO STRICT sample_record FROM staging.park_records
    WHERE dataset_id=ds ORDER BY row_number LIMIT 1;
    SELECT r.run_id INTO STRICT fixture_run
    FROM validation.validation_runs r JOIN staging.datasets d USING(dataset_id)
    WHERE d.version='pr7-fixture-osm-moscow-v1' AND r.engine_version='pr7-fixture-v1'
      AND r.status='completed';

    BEGIN
        INSERT INTO validation.record_outcomes(run_id,record_id,dataset_id,status)
        VALUES(fixture_run,sample_record,ds,'pending');
        RAISE EXCEPTION 'Составной FK допустил чужой датасет';
    EXCEPTION WHEN foreign_key_violation THEN
        INSERT INTO pr7_constraint_test VALUES('Составной FK: запись чужого датасета','23503','PASS');
    END;
END;
$tests$;

SELECT test_name,expected_sqlstate,result FROM pr7_constraint_test ORDER BY test_name;
ROLLBACK;
