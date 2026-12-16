-- 1. Паспорт зарегистрированного датасета.
SELECT d.dataset_id, s.code, s.name, d.version, d.received_at, d.loaded_at,
       count(p.record_id) AS record_count
FROM staging.datasets d
JOIN staging.data_sources s USING (source_id)
LEFT JOIN staging.park_records p USING (dataset_id)
WHERE s.code = 'osm'
  AND d.version = 'osm-moscow-2026-12-15T21:24:17Z'
GROUP BY d.dataset_id, s.code, s.name
ORDER BY d.dataset_id;

-- 2. Распределение по типам OSM.
SELECT p.osm_type, count(*) AS record_count
FROM staging.park_records p
JOIN staging.datasets d USING (dataset_id)
JOIN staging.data_sources s USING (source_id)
WHERE s.code = 'osm'
  AND d.version = 'osm-moscow-2026-12-15T21:24:17Z'
GROUP BY p.osm_type
ORDER BY record_count DESC, p.osm_type;

-- 3. Распределение по типам нормализованной геометрии.
SELECT coalesce(ST_GeometryType(p.geometry), 'NULL') AS geometry_type,
       count(*) AS record_count
FROM staging.park_records p
JOIN staging.datasets d USING (dataset_id)
JOIN staging.data_sources s USING (source_id)
WHERE s.code = 'osm'
  AND d.version = 'osm-moscow-2026-12-15T21:24:17Z'
GROUP BY coalesce(ST_GeometryType(p.geometry), 'NULL')
ORDER BY record_count DESC, geometry_type;

-- 4. Сохранность записей и значений JSON.
SELECT count(*) AS total,
       count(DISTINCT (p.osm_type, p.osm_id)) AS distinct_osm_identities,
       count(*) FILTER (WHERE p.attributes ->> 'name' IS NULL) AS missing_name,
       count(*) FILTER (WHERE p.raw_payload IS NULL) AS missing_raw,
       count(*) FILTER (WHERE p.geometry IS NULL) AS missing_geometry,
       count(*) FILTER (WHERE ST_SRID(p.geometry) <> 4326) AS wrong_srid
FROM staging.park_records p
JOIN staging.datasets d USING (dataset_id)
JOIN staging.data_sources s USING (source_id)
WHERE s.code = 'osm'
  AND d.version = 'osm-moscow-2026-12-15T21:24:17Z';

-- 5. Проверка объектов без восстановленной геометрии.
SELECT p.row_number, p.osm_type, p.osm_id,
       p.attributes ->> 'name' AS park_name
FROM staging.park_records p
JOIN staging.datasets d USING (dataset_id)
JOIN staging.data_sources s USING (source_id)
WHERE s.code = 'osm'
  AND d.version = 'osm-moscow-2026-12-15T21:24:17Z'
  AND p.geometry IS NULL
ORDER BY p.row_number;

-- 6. Точные ограничения CHECK для подготовки связанных тестовых данных.
-- Не изменяет структуру БД.
SELECT ns.nspname AS schema_name, cl.relname AS table_name,
       con.conname AS constraint_name,
       pg_get_constraintdef(con.oid) AS definition
FROM pg_constraint con
JOIN pg_class cl ON cl.oid = con.conrelid
JOIN pg_namespace ns ON ns.oid = cl.relnamespace
WHERE ns.nspname IN ('staging', 'validation')
  AND con.contype = 'c'
ORDER BY schema_name, table_name, constraint_name;
