-- ПР 8. Исходная конфигурация правил, основанная на EDA.
-- Предварительная предметная политика: точка и отсутствие названия
-- предупреждают, но не блокируют. Отсутствие/невалидность геометрии,
-- ошибочная идентичность, дубли и отсутствие leisure=park блокируют.
-- Тестовые pr7_demo_* правила остаются неактивными.
BEGIN;
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM validation.validation_rules WHERE code IN
        ('osm_identity','osm_identity_unique','park_category','geometry_present',
         'geometry_valid','polygonal_geometry','name_present')) THEN
        RAISE EXCEPTION 'Исходные правила уже были созданы; повторная регистрация отменена';
    END IF;
END;
$$;
CALL validation.save_rule_version('osm_identity','osm_identity','{}','{}',true,'error',true);
CALL validation.save_rule_version('osm_identity_unique','unique_osm_identity','{}','{}',true,'error',true);
CALL validation.save_rule_version('park_category','attribute_equals','{"key":"leisure","value":"park"}','{}',true,'error',true);
CALL validation.save_rule_version('geometry_present','geometry_present','{}','{}',true,'error',true);
CALL validation.save_rule_version('geometry_valid','geometry_valid','{}','{"geometry_present":true}',true,'error',true);
CALL validation.save_rule_version('polygonal_geometry','geometry_type','{"allowed":["Polygon","MultiPolygon"]}','{"geometry_present":true}',false,'warning',true);
CALL validation.save_rule_version('name_present','attribute_present','{"key":"name","trim":true}','{}',false,'warning',true);
COMMIT;
