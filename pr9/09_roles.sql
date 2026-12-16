-- ПР 9. Роли и разграничение доступа. Выполнять владельцем БД/суперпользователем.
-- После ПР 8. Прикладные роли не владеют таблицами, не изменяют их напрямую.
-- Пароли здесь отсутствуют: учебные login-учётки настраиваются локально в ПР 10.
BEGIN;
DO $$
DECLARE role_name TEXT; can_login BOOLEAN;
BEGIN
    IF current_database()<>'park_monitoring' THEN
        RAISE EXCEPTION 'Подключитесь к park_monitoring';
    END IF;
    IF NOT (SELECT rolsuper FROM pg_roles WHERE rolname=current_user) THEN
        RAISE EXCEPTION 'Скрипт настройки выполняется суперпользователем';
    END IF;
    FOREACH role_name IN ARRAY ARRAY['psud_analyst','psud_admin','psud_executor',
                                    'psud_app_analyst','psud_app_admin'] LOOP
        can_login := role_name IN ('psud_app_analyst','psud_app_admin');
        IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname=role_name) THEN
            EXECUTE format('CREATE ROLE %I %s INHERIT NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS',
                           role_name,CASE WHEN can_login THEN 'LOGIN' ELSE 'NOLOGIN' END);
        ELSE
            -- Не использовать неожиданно привилегированную роль с тем же именем.
            IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname=role_name AND
                (rolsuper OR rolcreatedb OR rolcreaterole OR rolreplication OR rolbypassrls
                 OR rolcanlogin IS DISTINCT FROM can_login OR NOT rolinherit)) THEN
                RAISE EXCEPTION 'Роль % имеет несовместимые атрибуты',role_name;
            END IF;
        END IF;
    END LOOP;
    -- Проверка отсутствия неожиданного членства, включая техническую роль.
    IF EXISTS (
        SELECT 1 FROM pg_auth_members m
        JOIN pg_roles member_role ON member_role.oid=m.member
        JOIN pg_roles parent_role ON parent_role.oid=m.roleid
        WHERE member_role.rolname IN ('psud_analyst','psud_admin','psud_executor',
                                      'psud_app_analyst','psud_app_admin')
          AND NOT ((member_role.rolname='psud_app_analyst' AND parent_role.rolname='psud_analyst'
                    AND NOT m.admin_option AND m.inherit_option)
                OR (member_role.rolname='psud_app_admin' AND parent_role.rolname='psud_admin'
                    AND NOT m.admin_option AND m.inherit_option))
    ) THEN RAISE EXCEPTION 'Обнаружено неожиданное наследование полномочий'; END IF;
    IF EXISTS (SELECT 1 FROM pg_auth_members m JOIN pg_roles p ON p.oid=m.roleid
               WHERE p.rolname='psud_executor') THEN
        RAISE EXCEPTION 'Техническая роль не должна выдаваться другим ролям';
    END IF;
END;
$$;

GRANT psud_analyst TO psud_app_analyst WITH INHERIT TRUE, SET TRUE, ADMIN FALSE;
GRANT psud_admin TO psud_app_admin WITH INHERIT TRUE, SET TRUE, ADMIN FALSE;

-- FR-01,02: атомарная регистрация нового OSM-датасета.
-- p_records: массив объектов с полями нормализованного CSV.
-- raw_payload и attributes передаются как JSON, geometry_wkt как строка/NULL.
-- Не выполняет бизнес-валидацию и не требует корректной топологии.
CREATE OR REPLACE PROCEDURE staging.register_osm_dataset(
    IN p_received_at TIMESTAMPTZ,
    IN p_version TEXT,
    IN p_records JSONB,
    INOUT p_dataset_id BIGINT DEFAULT NULL
) LANGUAGE plpgsql AS $$
DECLARE sid BIGINT; inserted_count BIGINT;
BEGIN
    IF p_received_at IS NULL OR NULLIF(btrim(p_version),'') IS NULL
       OR jsonb_typeof(p_records) IS DISTINCT FROM 'array' THEN
        RAISE EXCEPTION 'Некорректные метаданные или структура датасета' USING ERRCODE='22023';
    END IF;
    IF jsonb_array_length(p_records)=0 THEN
        RAISE EXCEPTION 'Датасет не содержит записей' USING ERRCODE='22023';
    END IF;
    IF EXISTS (
        SELECT 1 FROM jsonb_array_elements(p_records) e(item)
        WHERE jsonb_typeof(item)<>'object' OR NOT (item ? 'row_number') OR NOT (item ? 'raw_payload')
           OR (item ? 'attributes' AND jsonb_typeof(item->'attributes') NOT IN ('object','null'))
    ) THEN RAISE EXCEPTION 'Некорректная структура записи' USING ERRCODE='22023'; END IF;
    INSERT INTO staging.data_sources(code,name) VALUES('osm','OpenStreetMap')
        ON CONFLICT(code) DO NOTHING;
    SELECT source_id INTO STRICT sid FROM staging.data_sources WHERE code='osm';
    LOCK TABLE staging.datasets IN SHARE ROW EXCLUSIVE MODE;
    IF EXISTS (SELECT 1 FROM staging.datasets WHERE source_id=sid AND version=p_version) THEN
        RAISE EXCEPTION 'Датасет с этой версией уже зарегистрирован' USING ERRCODE='22023';
    END IF;
    INSERT INTO staging.datasets(source_id,received_at,loaded_at,version)
        VALUES(sid,p_received_at,clock_timestamp(),p_version)
        RETURNING dataset_id INTO p_dataset_id;
    INSERT INTO staging.park_records(dataset_id,row_number,osm_type,osm_id,raw_payload,attributes,geometry)
    SELECT p_dataset_id,x.row_number,x.osm_type,x.osm_id,e.item->'raw_payload',x.attributes,
           public.ST_GeomFromText(NULLIF(x.geometry_wkt,''),4326)
    FROM jsonb_array_elements(p_records) e(item)
    CROSS JOIN LATERAL jsonb_to_record(e.item)
        AS x(row_number INTEGER,osm_type TEXT,osm_id BIGINT,attributes JSONB,geometry_wkt TEXT)
    ORDER BY x.row_number;
    GET DIAGNOSTICS inserted_count=ROW_COUNT;
    IF inserted_count<>jsonb_array_length(p_records) THEN
        RAISE EXCEPTION 'Неполная регистрация датасета';
    END IF;
END;
$$;

-- Удаляем ранее выданные права и PUBLIC EXECUTE по умолчанию.
REVOKE ALL PRIVILEGES ON SCHEMA staging,validation,core
    FROM PUBLIC,psud_analyst,psud_admin,psud_app_analyst,psud_app_admin,psud_executor;
REVOKE ALL PRIVILEGES ON ALL TABLES IN SCHEMA staging,validation,core
    FROM PUBLIC,psud_analyst,psud_admin,psud_app_analyst,psud_app_admin,psud_executor;
REVOKE ALL PRIVILEGES ON ALL SEQUENCES IN SCHEMA staging,validation,core
    FROM PUBLIC,psud_analyst,psud_admin,psud_app_analyst,psud_app_admin,psud_executor;
REVOKE ALL PRIVILEGES ON ALL ROUTINES IN SCHEMA staging,validation,core
    FROM PUBLIC,psud_analyst,psud_admin,psud_app_analyst,psud_app_admin,psud_executor;
-- Не доверяем объектам, созданным непривилегированными пользователями.
REVOKE CREATE ON SCHEMA public
    FROM PUBLIC,psud_analyst,psud_admin,psud_app_analyst,psud_app_admin,psud_executor;
REVOKE CREATE ON DATABASE park_monitoring
    FROM PUBLIC,psud_analyst,psud_admin,psud_app_analyst,psud_app_admin,psud_executor;
-- В этой БД новые создаваемые текущим владельцем функции закрыты по умолчанию.
ALTER DEFAULT PRIVILEGES REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC;

GRANT CONNECT ON DATABASE park_monitoring TO psud_analyst,psud_admin;
GRANT USAGE ON SCHEMA staging,validation,core,public TO psud_analyst,psud_admin;
GRANT SELECT ON ALL TABLES IN SCHEMA staging,validation,core TO psud_analyst,psud_admin;
GRANT EXECUTE ON FUNCTION validation.run_summary(BIGINT) TO psud_analyst,psud_admin;

-- Непривилегированный владелец процедур: доступ только к объектам проекта,
-- без LOGIN и без членства у каких-либо прикладных пользователей.
GRANT USAGE ON SCHEMA staging,validation,core,public TO psud_executor;
GRANT SELECT ON ALL TABLES IN SCHEMA staging,validation,core TO psud_executor;
GRANT INSERT ON staging.data_sources,staging.datasets,staging.park_records,
    validation.validation_rules,validation.rule_versions,validation.validation_runs,
    validation.run_rules,validation.record_outcomes,validation.validation_results,
    validation.validation_issues TO psud_executor;
-- UPDATE также требуется для SELECT FOR UPDATE/SHARE и LOCK TABLE,
-- при этом триггеры ПР 8 защищают историю версий и запусков.
GRANT UPDATE ON staging.datasets,validation.validation_rules,validation.rule_versions,
    validation.validation_runs,validation.record_outcomes TO psud_executor;
GRANT DELETE ON validation.validation_rules TO psud_executor;
GRANT USAGE,SELECT ON ALL SEQUENCES IN SCHEMA staging,validation TO psud_executor;
GRANT EXECUTE ON ALL ROUTINES IN SCHEMA staging,validation TO psud_executor;
-- Только на время передачи владения процедурами.
GRANT CREATE ON SCHEMA staging,validation TO psud_executor;

-- SECURITY DEFINER: операции выполняются с ограниченными правами executor.
-- public содержит PostGIS; разрешение CREATE у общих и прикладных ролей отозвано.
ALTER PROCEDURE staging.register_osm_dataset(TIMESTAMPTZ,TEXT,JSONB,BIGINT)
    SECURITY DEFINER;
ALTER PROCEDURE staging.register_osm_dataset(TIMESTAMPTZ,TEXT,JSONB,BIGINT)
    SET search_path TO pg_catalog,public,pg_temp;
ALTER PROCEDURE staging.register_osm_dataset(TIMESTAMPTZ,TEXT,JSONB,BIGINT)
    OWNER TO psud_executor;

ALTER PROCEDURE validation.save_rule_version(TEXT,TEXT,JSONB,JSONB,BOOLEAN,TEXT,BOOLEAN)
    SECURITY DEFINER;
ALTER PROCEDURE validation.save_rule_version(TEXT,TEXT,JSONB,JSONB,BOOLEAN,TEXT,BOOLEAN)
    SET search_path TO pg_catalog,public,pg_temp;
ALTER PROCEDURE validation.save_rule_version(TEXT,TEXT,JSONB,JSONB,BOOLEAN,TEXT,BOOLEAN)
    OWNER TO psud_executor;

ALTER PROCEDURE validation.set_rule_active(BIGINT,BOOLEAN) SECURITY DEFINER;
ALTER PROCEDURE validation.set_rule_active(BIGINT,BOOLEAN)
    SET search_path TO pg_catalog,public,pg_temp;
ALTER PROCEDURE validation.set_rule_active(BIGINT,BOOLEAN) OWNER TO psud_executor;

ALTER PROCEDURE validation.delete_rule(BIGINT) SECURITY DEFINER;
ALTER PROCEDURE validation.delete_rule(BIGINT)
    SET search_path TO pg_catalog,public,pg_temp;
ALTER PROCEDURE validation.delete_rule(BIGINT) OWNER TO psud_executor;

ALTER PROCEDURE validation.run_validation(BIGINT,TEXT,BIGINT) SECURITY DEFINER;
ALTER PROCEDURE validation.run_validation(BIGINT,TEXT,BIGINT)
    SET search_path TO pg_catalog,public,pg_temp;
ALTER PROCEDURE validation.run_validation(BIGINT,TEXT,BIGINT) OWNER TO psud_executor;

REVOKE CREATE ON SCHEMA staging,validation FROM psud_executor;

-- Только явные прикладные операции, без прямого INSERT/UPDATE/DELETE.
GRANT EXECUTE ON PROCEDURE staging.register_osm_dataset(TIMESTAMPTZ,TEXT,JSONB,BIGINT)
    TO psud_analyst;
GRANT EXECUTE ON PROCEDURE validation.run_validation(BIGINT,TEXT,BIGINT) TO psud_analyst;
GRANT EXECUTE ON PROCEDURE validation.save_rule_version(TEXT,TEXT,JSONB,JSONB,BOOLEAN,TEXT,BOOLEAN)
    TO psud_admin;
GRANT EXECUTE ON PROCEDURE validation.set_rule_active(BIGINT,BOOLEAN) TO psud_admin;
GRANT EXECUTE ON PROCEDURE validation.delete_rule(BIGINT) TO psud_admin;
COMMIT;
