
-- 1. Созданные схемы

SELECT schema_name
FROM information_schema.schemata
WHERE schema_name IN (
    'staging', 'validation', 'core'
)
ORDER BY schema_name;


-- 2. Созданные таблицы и представления

SELECT
    table_schema,
    table_name,
    table_type
FROM information_schema.tables
WHERE table_schema IN (
    'staging', 'validation', 'core'
)
ORDER BY table_schema, table_name;


-- 3. Количество таблиц в каждой схеме

SELECT
    table_schema,
    COUNT(*) AS table_count
FROM information_schema.tables
WHERE table_schema IN (
    'staging', 'validation', 'core'
)
AND table_type = 'BASE TABLE'
GROUP BY table_schema
ORDER BY table_schema;


-- 4. Физическая структура столбцов

SELECT
    table_schema,
    table_name,
    ordinal_position,
    column_name,
    data_type,
    udt_name,
    is_nullable,
    column_default,
    is_identity
FROM information_schema.columns
WHERE table_schema IN (
    'staging', 'validation', 'core'
)
ORDER BY
    table_schema,
    table_name,
    ordinal_position;


-- 5. Первичные и внешние ключи,
-- ограничения UNIQUE и CHECK

SELECT
    ns.nspname AS schema_name,
    cl.relname AS table_name,
    con.conname AS constraint_name,
    CASE con.contype
        WHEN 'p' THEN 'PRIMARY KEY'
        WHEN 'f' THEN 'FOREIGN KEY'
        WHEN 'u' THEN 'UNIQUE'
        WHEN 'c' THEN 'CHECK'
    END AS constraint_type,
    pg_get_constraintdef(con.oid) AS definition
FROM pg_constraint AS con
JOIN pg_class AS cl
    ON cl.oid = con.conrelid
JOIN pg_namespace AS ns
    ON ns.oid = cl.relnamespace
WHERE ns.nspname IN ('staging', 'validation')
AND con.contype IN ('p', 'f', 'u', 'c')
ORDER BY
    schema_name,
    table_name,
    constraint_type;


-- 6. Количество ограничений каждого типа

SELECT
    CASE con.contype
        WHEN 'p' THEN 'PRIMARY KEY'
        WHEN 'f' THEN 'FOREIGN KEY'
        WHEN 'u' THEN 'UNIQUE'
        WHEN 'c' THEN 'CHECK'
    END AS constraint_type,
    COUNT(*) AS constraint_count
FROM pg_constraint AS con
JOIN pg_class AS cl
    ON cl.oid = con.conrelid
JOIN pg_namespace AS ns
    ON ns.oid = cl.relnamespace
WHERE ns.nspname IN ('staging', 'validation')
AND con.contype IN ('p', 'f', 'u', 'c')
GROUP BY con.contype
ORDER BY constraint_type;


-- 7. Созданные индексы

SELECT
    schemaname,
    tablename,
    indexname,
    indexdef
FROM pg_indexes
WHERE schemaname IN ('staging', 'validation')
ORDER BY schemaname, tablename, indexname;


-- 8. Пространственные столбцы

SELECT
    f_table_schema AS schema_name,
    f_table_name AS table_name,
    f_geometry_column AS column_name,
    coord_dimension,
    srid,
    type
FROM public.geometry_columns
WHERE f_table_schema = 'staging';


-- 9. Определение представления

SELECT
    schemaname,
    viewname,
    definition
FROM pg_views
WHERE schemaname = 'core';


-- 10. Версии используемого ПО

SELECT
    current_database() AS database_name,
    current_setting('server_version') AS postgres_version,
    PostGIS_Lib_Version() AS postgis_version;
