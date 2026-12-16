-- ПР 9. Диагностика фактических привилегий для матрицы доступа и отчёта.
-- Выполняется после 09_roles.sql независимо от тестового сценария.

-- 1. Атрибуты ролей.
SELECT rolname,rolcanlogin,rolinherit,rolsuper,rolcreaterole,rolcreatedb,rolbypassrls
FROM pg_roles WHERE rolname IN ('psud_analyst','psud_admin','psud_executor','psud_app_analyst','psud_app_admin')
ORDER BY rolname;

-- 2. Членство прикладных учётных записей.
SELECT a.rolname AS account,r.rolname AS assigned_role,m.inherit_option,m.set_option,m.admin_option
FROM pg_auth_members m JOIN pg_roles a ON a.oid=m.member JOIN pg_roles r ON r.oid=m.roleid
WHERE a.rolname IN ('psud_app_analyst','psud_app_admin') ORDER BY a.rolname,r.rolname;

-- 3. Эффективные привилегии учётных записей на предметные таблицы и представления.
SELECT a.role_name,t.table_schema,t.table_name,
       has_table_privilege(a.role_name,format('%I.%I',t.table_schema,t.table_name),'SELECT') AS can_select,
       has_table_privilege(a.role_name,format('%I.%I',t.table_schema,t.table_name),'INSERT') AS can_insert,
       has_table_privilege(a.role_name,format('%I.%I',t.table_schema,t.table_name),'UPDATE') AS can_update,
       has_table_privilege(a.role_name,format('%I.%I',t.table_schema,t.table_name),'DELETE') AS can_delete
FROM information_schema.tables t CROSS JOIN (VALUES('psud_app_analyst'),('psud_app_admin')) a(role_name)
WHERE t.table_schema IN ('staging','validation','core')
ORDER BY a.role_name,t.table_schema,t.table_name;

-- 4. Эффективные привилегии и владельцы всех серверных объектов.
SELECT n.nspname AS schema_name,p.proname,pg_get_function_identity_arguments(p.oid) AS arguments,
       CASE p.prokind WHEN 'p' THEN 'procedure' ELSE 'function' END AS routine_type,
       pg_get_userbyid(p.proowner) AS owner,p.prosecdef AS security_definer,
       has_function_privilege('psud_app_analyst',p.oid,'EXECUTE') AS analyst_execute,
       has_function_privilege('psud_app_admin',p.oid,'EXECUTE') AS admin_execute
FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
WHERE n.nspname IN ('staging','validation','core') ORDER BY n.nspname,p.proname;

-- 5. Проверка сохранения реальных результатов ПР 8.
SELECT s.* FROM validation.validation_runs r JOIN staging.datasets d USING(dataset_id)
CROSS JOIN LATERAL validation.run_summary(r.run_id) s
WHERE d.version='osm-moscow-2026-12-15T21:24:17Z'
ORDER BY r.run_id DESC LIMIT 1;
