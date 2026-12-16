-- ПР 8. Триггеры автоматического контроля событий.
BEGIN;

-- FR-05, FR-06. Неизменяемость версий и последовательная нумерация.
-- Каскадное удаление неиспользованного правила разрешено.
CREATE OR REPLACE FUNCTION validation.guard_rule_version()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
DECLARE expected INTEGER;
BEGIN
    IF TG_OP='UPDATE' THEN RAISE EXCEPTION 'Версию правила нельзя изменять; создайте новую'; END IF;
    IF TG_OP='DELETE' THEN
        IF EXISTS (SELECT 1 FROM validation.validation_rules WHERE rule_id=OLD.rule_id) THEN
            RAISE EXCEPTION 'Отдельное удаление версии запрещено';
        END IF;
        RETURN OLD;
    END IF;
    PERFORM validation.assert_rule_definition(NEW.check_type,NEW.parameters,NEW.applicability);
    PERFORM 1 FROM validation.validation_rules WHERE rule_id=NEW.rule_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Родительское правило не найдено' USING ERRCODE='23503'; END IF;
    SELECT coalesce(max(version_no),0)+1 INTO expected FROM validation.rule_versions WHERE rule_id=NEW.rule_id;
    IF NEW.version_no IS DISTINCT FROM expected THEN RAISE EXCEPTION 'Ожидался номер версии %',expected; END IF;
    RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS trg_guard_rule_version ON validation.rule_versions;
CREATE TRIGGER trg_guard_rule_version BEFORE INSERT OR UPDATE OR DELETE ON validation.rule_versions
FOR EACH ROW EXECUTE FUNCTION validation.guard_rule_version();

-- FR-12,16,17. Жизненный цикл запуска: running -> completed/failed.
-- Завершённые запуски не редактируются, completion требует полного набора
-- исходных записей, результатов и непротиворечивых итоговых статусов.
CREATE OR REPLACE FUNCTION validation.guard_run_state()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP='INSERT' THEN
        IF NEW.status IS DISTINCT FROM 'running' THEN RAISE EXCEPTION 'Новый запуск должен иметь статус running'; END IF;
        PERFORM 1 FROM staging.datasets WHERE dataset_id=NEW.dataset_id FOR UPDATE;
        RETURN NEW;
    END IF;
    IF OLD.status <> 'running' THEN RAISE EXCEPTION 'История завершённого запуска неизменяема'; END IF;
    IF TG_OP='DELETE' THEN RAISE EXCEPTION 'Удаление запуска запрещено'; END IF;
    IF (NEW.run_id,NEW.dataset_id,NEW.initiator_role,NEW.started_at,NEW.engine_version)
       IS DISTINCT FROM (OLD.run_id,OLD.dataset_id,OLD.initiator_role,OLD.started_at,OLD.engine_version) THEN
        RAISE EXCEPTION 'Идентификаторы и контекст запуска неизменяемы';
    END IF;
    IF NEW.status='completed' THEN
        IF NOT EXISTS (SELECT 1 FROM validation.run_rules WHERE run_id=NEW.run_id)
            OR NOT EXISTS (SELECT 1 FROM staging.park_records WHERE dataset_id=NEW.dataset_id)
            OR (SELECT count(*) FROM validation.record_outcomes WHERE run_id=NEW.run_id)
               <> (SELECT count(*) FROM staging.park_records WHERE dataset_id=NEW.dataset_id)
            OR EXISTS (SELECT 1 FROM validation.record_outcomes o WHERE o.run_id=NEW.run_id
                AND (o.status='pending' OR o.status IS DISTINCT FROM validation.derive_outcome_status(o.outcome_id)))
            OR EXISTS (SELECT 1 FROM validation.validation_results res WHERE res.run_id=NEW.run_id
                 AND res.status='failed' AND NOT EXISTS
                      (SELECT 1 FROM validation.validation_issues i WHERE i.result_id=res.result_id)) THEN
            RAISE EXCEPTION 'Нельзя завершить запуск: неполные или противоречивые результаты';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS trg_guard_run_state ON validation.validation_runs;
CREATE TRIGGER trg_guard_run_state BEFORE INSERT OR UPDATE OR DELETE ON validation.validation_runs
FOR EACH ROW EXECUTE FUNCTION validation.guard_run_state();

-- FR-10,12. Защита всех дочерних записей истории.
-- Блокировка родителя не позволяет менять дочерние данные параллельно
-- с завершением запуска. Для нарушений принадлежность определяется по result_id.
CREATE OR REPLACE FUNCTION validation.guard_run_child()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
DECLARE old_run BIGINT; new_run BIGINT; actual_state TEXT; parent_status TEXT;
BEGIN
    IF TG_TABLE_NAME='validation_issues' THEN
        IF TG_OP<>'INSERT' THEN
            SELECT run_id INTO STRICT old_run FROM validation.validation_results WHERE result_id=OLD.result_id;
        END IF;
        IF TG_OP<>'DELETE' THEN
            SELECT run_id,status INTO STRICT new_run,parent_status FROM validation.validation_results WHERE result_id=NEW.result_id;
            IF parent_status<>'failed' THEN RAISE EXCEPTION 'Нарушение связывается только с failed-проверкой'; END IF;
        END IF;
    ELSE
        IF TG_OP<>'INSERT' THEN old_run:=OLD.run_id; END IF;
        IF TG_OP<>'DELETE' THEN new_run:=NEW.run_id; END IF;
    END IF;
    IF TG_OP='UPDATE' AND old_run IS DISTINCT FROM new_run THEN
        RAISE EXCEPTION 'Перенос данных между запусками запрещён';
    END IF;
    SELECT status INTO STRICT actual_state FROM validation.validation_runs
        WHERE run_id=coalesce(new_run,old_run) FOR SHARE;
    IF actual_state<>'running' THEN RAISE EXCEPTION 'Дочерние данные завершённого запуска неизменяемы'; END IF;
    IF TG_OP='DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_guard_run_rules ON validation.run_rules;
CREATE TRIGGER trg_guard_run_rules BEFORE INSERT OR UPDATE OR DELETE ON validation.run_rules
FOR EACH ROW EXECUTE FUNCTION validation.guard_run_child();
DROP TRIGGER IF EXISTS trg_guard_outcomes ON validation.record_outcomes;
CREATE TRIGGER trg_guard_outcomes BEFORE INSERT OR UPDATE OR DELETE ON validation.record_outcomes
FOR EACH ROW EXECUTE FUNCTION validation.guard_run_child();
DROP TRIGGER IF EXISTS trg_guard_results ON validation.validation_results;
CREATE TRIGGER trg_guard_results BEFORE INSERT OR UPDATE OR DELETE ON validation.validation_results
FOR EACH ROW EXECUTE FUNCTION validation.guard_run_child();
DROP TRIGGER IF EXISTS trg_guard_issues ON validation.validation_issues;
CREATE TRIGGER trg_guard_issues BEFORE INSERT OR UPDATE OR DELETE ON validation.validation_issues
FOR EACH ROW EXECUTE FUNCTION validation.guard_run_child();

-- DR-03. Исходные записи нельзя исправлять после загрузки.
-- Добавление записей допустимо до первого запуска для этого датасета.
CREATE OR REPLACE FUNCTION staging.guard_park_record()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP<>'INSERT' THEN RAISE EXCEPTION 'Исходные записи неизменяемы; зарегистрируйте новый датасет'; END IF;
    PERFORM 1 FROM staging.datasets WHERE dataset_id=NEW.dataset_id FOR UPDATE;
    IF EXISTS (SELECT 1 FROM validation.validation_runs WHERE dataset_id=NEW.dataset_id) THEN
        RAISE EXCEPTION 'Нельзя добавлять записи в датасет с историей запусков';
    END IF;
    RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS trg_guard_park_record ON staging.park_records;
CREATE TRIGGER trg_guard_park_record BEFORE INSERT OR UPDATE OR DELETE ON staging.park_records
FOR EACH ROW EXECUTE FUNCTION staging.guard_park_record();
COMMIT;
