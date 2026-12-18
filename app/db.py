"""Все запросы к PostgreSQL. Изменения выполняются только через процедуры ПР 8–9."""
import psycopg
from psycopg.rows import dict_row
from psycopg.types.json import Jsonb
from .config import connection_params


class Database:
    def __init__(self, role):
        self.role = role

    def query(self, sql, params=()):
        # Контекст завершает успешную транзакцию, откатывает ошибочную и закрывает соединение.
        with psycopg.connect(**connection_params(self.role), row_factory=dict_row) as conn:
            with conn.cursor() as cur:
                cur.execute(sql, params)
                return cur.fetchall() if cur.description else []

    def identity(self):
        return self.query('SELECT current_user AS account, current_database() AS database')[0]

    def datasets(self):
        return self.query('''SELECT d.dataset_id, s.name AS source, d.version, d.received_at,
            d.loaded_at, count(p.record_id) AS record_count FROM staging.datasets d
            JOIN staging.data_sources s USING(source_id) LEFT JOIN staging.park_records p USING(dataset_id)
            GROUP BY d.dataset_id,s.name ORDER BY d.dataset_id DESC''')

    def records(self, dataset):
        return self.query('''SELECT record_id,row_number,osm_type,osm_id,attributes->>'name' AS name,
            attributes->>'leisure' AS leisure,public.ST_GeometryType(geometry) AS geometry_type
            FROM staging.park_records WHERE dataset_id=%s ORDER BY row_number''', (dataset,))

    def record_detail(self, record):
        return self.query('''SELECT record_id,dataset_id,row_number,osm_type,osm_id,attributes,raw_payload,
            public.ST_AsText(geometry) AS geometry_wkt FROM staging.park_records WHERE record_id=%s''', (record,))[0]

    def register(self, received, version, rows):
        return self.query('CALL staging.register_osm_dataset(%s::timestamptz,%s::text,%s::jsonb,NULL::bigint)',
                          (received,version,Jsonb(rows)))[0]['p_dataset_id']

    def rules(self):
        return self.query('''SELECT r.rule_id,r.code,r.active,v.version_no,v.check_type,v.parameters,v.applicability,
            v.mandatory,v.severity,EXISTS(SELECT 1 FROM validation.run_rules rr JOIN validation.rule_versions h
            USING(version_id) WHERE h.rule_id=r.rule_id) AS used
            FROM validation.validation_rules r JOIN LATERAL (SELECT * FROM validation.rule_versions v
            WHERE v.rule_id=r.rule_id ORDER BY version_no DESC LIMIT 1) v ON true ORDER BY r.code''')

    def versions(self, rule):
        return self.query('''SELECT version_no,check_type,parameters,applicability,mandatory,severity
            FROM validation.rule_versions WHERE rule_id=%s ORDER BY version_no DESC''', (rule,))

    def save_rule(self, code, check_type, params, applicability, mandatory, severity, active):
        self.query('CALL validation.save_rule_version(%s::text,%s::text,%s::jsonb,%s::jsonb,%s::boolean,%s::text,%s::boolean)',
                   (code,check_type,Jsonb(params),Jsonb(applicability),mandatory,severity,active))

    def activate(self, rule, state):
        self.query('CALL validation.set_rule_active(%s::bigint,%s::boolean)', (rule,state))

    def delete_rule(self, rule):
        self.query('CALL validation.delete_rule(%s::bigint)', (rule,))

    def validate(self, dataset):
        return self.query('CALL validation.run_validation(%s::bigint,%s::text,NULL::bigint)', (dataset,self.role))[0]['p_run_id']

    def runs(self):
        return self.query('''SELECT r.run_id,d.version,r.status,r.initiator_role,r.started_at,r.finished_at,r.engine_version
            FROM validation.validation_runs r JOIN staging.datasets d USING(dataset_id) ORDER BY r.run_id DESC''')

    def summary(self, run):
        return self.query('SELECT * FROM validation.run_summary(%s::bigint)', (run,))

    def outcomes(self, run):
        # Причины берутся из сохранённой истории выбранного запуска,
        # а не из текущих версий/активности правил.
        # Агрегация сохраняет одну строку на объект.
        return self.query('''
            SELECT
                p.record_id,
                p.osm_type,
                p.osm_id,
                p.attributes->>'name' AS name,
                o.status,
                CASE WHEN o.status = 'rejected' THEN (
                    SELECT string_agg(
                        vr.code || ': ' ||
                        COALESCE(i.reason, res.diagnostic, 'Причина не сохранена'),
                        ' | ' ORDER BY vr.code, rv.version_no, res.result_id, i.issue_id
                    )
                    FROM validation.validation_results res
                    JOIN validation.run_rules rr
                        ON rr.run_rule_id = res.run_rule_id
                        AND rr.run_id = res.run_id
                    JOIN validation.rule_versions rv
                        ON rv.version_id = rr.version_id
                    JOIN validation.validation_rules vr
                        ON vr.rule_id = rv.rule_id
                    LEFT JOIN validation.validation_issues i
                        ON i.result_id = res.result_id
                    WHERE res.outcome_id = o.outcome_id
                        AND res.run_id = o.run_id
                        AND res.status = 'failed'
                        AND (rv.mandatory OR rv.severity = 'error')
                ) END AS rejection_reason
            FROM validation.record_outcomes o
            JOIN staging.park_records p
                ON p.record_id = o.record_id
                AND p.dataset_id = o.dataset_id
            WHERE o.run_id = %s
            ORDER BY p.row_number
        ''', (run,))

    def checks(self, run):
        return self.query('''SELECT p.osm_type,p.osm_id,p.attributes->>'name' AS name,r.code,v.version_no,
            v.mandatory,v.severity,res.status,res.diagnostic FROM validation.validation_results res
            JOIN validation.record_outcomes o USING(outcome_id) JOIN staging.park_records p USING(record_id)
            JOIN validation.run_rules rr USING(run_rule_id) JOIN validation.rule_versions v USING(version_id)
            JOIN validation.validation_rules r USING(rule_id) WHERE res.run_id=%s ORDER BY p.row_number,r.code''', (run,))

    def issues(self, run):
        return self.query('''SELECT p.osm_type,p.osm_id,p.attributes->>'name' AS name,o.status AS outcome_status,
            r.code,v.version_no,v.mandatory,i.severity,i.reason FROM validation.validation_issues i
            JOIN validation.validation_results res USING(result_id) JOIN validation.record_outcomes o USING(outcome_id)
            JOIN staging.park_records p USING(record_id) JOIN validation.run_rules rr USING(run_rule_id)
            JOIN validation.rule_versions v USING(version_id) JOIN validation.validation_rules r USING(rule_id)
            WHERE res.run_id=%s ORDER BY p.row_number,r.code''', (run,))

    def rule_stats(self, run):
        return self.query('''SELECT r.code,v.version_no,v.severity,v.mandatory,v.check_type,v.parameters,v.applicability,
            count(res.result_id) FILTER(WHERE res.status='passed') AS passed,
            count(res.result_id) FILTER(WHERE res.status='failed') AS failed,
            count(res.result_id) FILTER(WHERE res.status='not_applicable') AS not_applicable,
            count(res.result_id) FILTER(WHERE res.status='error') AS execution_errors
            FROM validation.run_rules rr JOIN validation.rule_versions v USING(version_id)
            JOIN validation.validation_rules r USING(rule_id) LEFT JOIN validation.validation_results res USING(run_rule_id)
            WHERE rr.run_id=%s GROUP BY r.code,v.version_no,v.severity,v.mandatory,v.check_type,v.parameters,v.applicability ORDER BY r.code''', (run,))

    def accepted(self, run):
        return self.query('''SELECT r.run_id,d.dataset_id,s.code AS source,d.version,d.received_at,p.row_number,
            p.osm_type,p.osm_id,p.attributes,public.ST_AsText(p.geometry) AS geometry_wkt,4326 AS geometry_srid,
            'OpenStreetMap contributors (ODbL)'::text AS attribution
            FROM validation.record_outcomes o JOIN validation.validation_runs r USING(run_id)
            JOIN staging.park_records p ON p.record_id=o.record_id AND p.dataset_id=o.dataset_id
            JOIN staging.datasets d ON d.dataset_id=r.dataset_id JOIN staging.data_sources s USING(source_id)
            WHERE r.run_id=%s AND r.status='completed' AND o.status='accepted' ORDER BY p.row_number''', (run,))
