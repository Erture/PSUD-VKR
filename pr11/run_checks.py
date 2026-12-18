"""Регрессия прикладного слоя на текущей БД. Запуск: python pr11/run_checks.py.
Все изменения в тестах откатываются. Пароли не выводятся. Identity могут продвинуться.
"""
from pathlib import Path
import sys
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import json
import csv
import tempfile
from datetime import datetime, timezone
from uuid import uuid4
import psycopg
from psycopg.rows import dict_row
from app.config import connection_params
from app.db import Database
from app.files import write_csv, write_json

VERSION = 'osm-moscow-2026-12-15T21:24:17Z'
PREFIX = 'pr11-' + uuid4().hex[:12]
results = []

class TransactionDB(Database):
    def __init__(self, role, conn):
        super().__init__(role)
        self.conn = conn
    def query(self, sql, params=()):
        with self.conn.cursor() as cur:
            cur.execute(sql, params)
            return cur.fetchall() if cur.description else []

def expect(condition, message):
    if not condition:
        raise AssertionError(message)

def rejected(db, action, expected):
    # Вложенная транзакция = SAVEPOINT: после ожидаемой ошибки можно читать БД.
    try:
        with db.conn.transaction():
            action()
            raise AssertionError('Операция неожиданно разрешена')
    except psycopg.Error as exc:
        expect(exc.sqlstate in expected, f'Ожидался {expected}, получен {exc.sqlstate}')
        return f'Отказ SQLSTATE {exc.sqlstate}'

def run_case(id, role, action):
    conn = None
    try:
        conn = psycopg.connect(**connection_params(role), row_factory=dict_row)
        db = TransactionDB(role, conn)
        message = action(db)
        status = 'Passed'
    except (psycopg.OperationalError, ValueError) as exc:
        status, message = 'Blocked', f'{type(exc).__name__}; проверьте конфигурацию/подключение'
    except Exception as exc:
        status, message = 'Failed', f'{type(exc).__name__}: {getattr(exc,"sqlstate",None) or str(exc)}'
    finally:
        if conn is not None:
            conn.rollback()
            conn.close()
    results.append(dict(id=id,result=status,details=message))
    print(f'{id} | {status} | {message}',flush=True)

def base(db):
    rows = [r for r in db.datasets() if r['version']==VERSION]
    expect(len(rows)==1,'Исходный датасет не найден или зарегистрирован неоднократно')
    return rows[0]['dataset_id']

def baseline_run(db):
    rows = [r for r in db.runs() if r['version']==VERSION and r['status']=='completed'
            and r['engine_version']=='pr8-sql-v1']
    expect(rows,'Нет завершённого запуска исходного датасета')
    return min(r['run_id'] for r in rows)

def sample(geometry=True, number=1):
    # Синтетические записи только для тестов, не являются новой выгрузкой OSM.
    return dict(row_number=number, osm_type='way', osm_id=500000000000+number,
                raw_payload={'test_fixture':True}, attributes={'leisure':'park','name':'Учебный парк'},
                geometry_wkt='POLYGON((37 55,37.001 55,37.001 55.001,37 55.001,37 55))' if geometry else None)

def identity(role):
    def test(db):
        result=db.identity()
        expect(result['account']=='psud_app_'+role and result['database']=='park_monitoring',str(result))
        return str(result)
    return test

def role_analyst(db):
    return rejected(db,lambda:db.save_rule(PREFIX+'-forbidden','geometry_present',{}, {},True,'error',False),{'42501'})

def role_admin(db):
    return rejected(db,lambda:db.validate(base(db)),{'42501'})

def atomic(db):
    version=PREFIX+'-duplicate'
    rows=[sample(number=1),sample(number=1)]
    msg=rejected(db,lambda:db.register(datetime.now(timezone.utc),version,rows),{'23505'})
    expect(not any(d['version']==version for d in db.datasets()),'Остался частичный датасет')
    return msg+'; частичных данных нет'

def absent(db):
    return rejected(db,lambda:db.validate(-1),{'22023'})

def malformed(db):
    return rejected(db,lambda:db.save_rule(PREFIX+'-bad','attribute_equals',{}, {},True,'error',False),{'22023'})

def pipeline(db):
    ds=db.register(datetime.now(timezone.utc),PREFIX+'-pipeline',[sample(True,1),sample(False,2)])
    expect(len(db.records(ds))==2,'Неполный импорт')
    run=db.validate(ds)
    summary=db.summary(run)[0]
    expect(summary['run_status']=='completed','Запуск не завершён')
    expect((summary['total_records'],summary['accepted'],summary['rejected'],summary['pending'])==(2,1,1,0),str(summary))
    outcomes=db.outcomes(run)
    expect(len(outcomes)==2,'Количество итогов не равно размеру датасета')
    accepted=db.accepted(run)
    expect(len(accepted)==1 and accepted[0]['osm_id']==500000000001,'Неверный экспорт допущенных')
    expect(any(r['status']=='rejected' and 'geometry_present' in (r.get('rejection_reason') or '') for r in outcomes),'Нет причины отклонения')
    return f'Датасет {ds}, запуск {run}; 2 записи, 1 принята, 1 отклонена; причина доступна; откат'

def rules(db):
    code=PREFIX+'-rule'
    db.save_rule(code,'attribute_present',{'key':'name','trim':True},{},False,'warning',False)
    row=next(r for r in db.rules() if r['code']==code)
    rid=row['rule_id']
    db.save_rule(code,'attribute_present',{'key':'name','trim':False},{},False,'warning',False)
    versions=db.versions(rid)
    expect([r['version_no'] for r in versions]==[2,1],'Неверная нумерация версий')
    expect(versions[0]['parameters']['trim'] is False and versions[1]['parameters']['trim'] is True,'Изменена старая версия')
    db.activate(rid,True)
    expect(next(r for r in db.rules() if r['rule_id']==rid)['active'],'Не активировано')
    db.activate(rid,False)
    expect(not next(r for r in db.rules() if r['rule_id']==rid)['active'],'Не отключено')
    db.delete_rule(rid)
    expect(not any(r['rule_id']==rid for r in db.rules()) and not db.versions(rid),'Правило или версии остались')
    return 'Версии 1/2 неизменяемы; активация, деактивация и удаление выполнены; откат'

def used_rule(db):
    rule=next(r for r in db.rules() if r['code']=='geometry_present')
    expect(rule['used'],'Нет использованного правила')
    msg=rejected(db,lambda:db.delete_rule(rule['rule_id']),{'23503'})
    expect(any(r['rule_id']==rule['rule_id'] for r in db.rules()),'История потеряна')
    return msg+'; правило сохранено'

def report(db):
    run=baseline_run(db)
    s=db.summary(run)[0]
    outcomes=db.outcomes(run)
    checks=db.checks(run)
    issues=db.issues(run)
    stats=db.rule_stats(run)
    expect((s['total_records'],s['accepted'],s['rejected'],s['pending'])==(1355,1350,5,0),str(s))
    expect(len(outcomes)==1355 and len({x['record_id'] for x in outcomes})==1355,'Дубли/потеря строк')
    expect(len(checks)==9485 and len(issues)==858 and len(stats)==7,'Неверная детализация')
    expect(sum(x['failed'] for x in stats)==858 and sum(x['passed'] for x in stats)==8621,'Неверное агрегирование')
    target=next(x for x in outcomes if x['osm_type']=='relation' and x['osm_id']==18111189)
    expect(target['status']=='rejected' and 'geometry_valid' in (target.get('rejection_reason') or '') and 'name_present' not in target['rejection_reason'],'Некорректная причина отклонения')
    expect(all(x.get('rejection_reason') is None for x in outcomes if x['status']=='accepted'),'Причина появилась у принятых')
    return f'run={run}; 1355 итогов, 9485 проверок, 858 нарушений; geometry_valid подтверждена'

def export(db):
    run=baseline_run(db)
    rows=db.accepted(run)
    accepted={r['osm_id'] for r in db.outcomes(run) if r['status']=='accepted'}
    expected={(r['osm_type'],r['osm_id']) for r in db.outcomes(run) if r['status']=='accepted'}
    expect(len(rows)==1350 and {(r['osm_type'],r['osm_id']) for r in rows}==expected,'Неверный состав выдачи')
    with tempfile.TemporaryDirectory() as directory:
        path=Path(directory)/'accepted.csv'
        write_csv(path,rows,list(rows[0]))
        csv.field_size_limit(64*1024*1024)
        with path.open(encoding='utf-8',newline='') as f:
            data=list(csv.DictReader(f,delimiter=';'))
        expect(len(data)==1350 and all(int(r['run_id'])==run and int(r['geometry_srid'])==4326 for r in data),'CSV повреждён')
        j=Path(directory)/'report.json'
        write_json(j,{'summary':db.summary(run),'issues':db.issues(run)})
        expect(json.loads(j.read_text())['summary'][0]['run_id']==run,'JSON не соответствует запуску')
    return f'run={run}; CSV: 1350 допущенных записей; JSON читается'

def history(db):
    old=baseline_run(db)
    before=db.summary(old)
    old_outcomes=db.outcomes(old)
    new=db.validate(base(db))
    expect(new!=old,'Повторный запуск перезаписал ID')
    expect(db.summary(old)==before and db.outcomes(old)==old_outcomes,'История изменилась')
    return f'Старый запуск {old} неизменен; создан новый {new} (откат)'

if __name__=='__main__':
    for args in [
        ('TC-007','analyst',identity('analyst')),
        ('TC-008','admin',identity('admin')),
        ('TC-009','analyst',role_analyst),
        ('TC-010','admin',role_admin),
        ('TC-011','analyst',atomic),
        ('TC-012','analyst',absent),
        ('TC-013','admin',malformed),
        ('TC-014','analyst',pipeline),
        ('TC-015','admin',rules),
        ('TC-016','admin',used_rule),
        ('TC-017','analyst',report),
        ('TC-018','analyst',export),
        ('TC-019','analyst',history),
    ]:
        run_case(*args)
    output=Path(__file__).resolve().parent/'automated_results.json'
    output.write_text(json.dumps(results,ensure_ascii=False,indent=2)+'\n',encoding='utf-8')
    print('Результаты:',output)
    print('Passed:',sum(r['result']=='Passed' for r in results),'из',len(results))
    sys.exit(0 if all(r['result']=='Passed' for r in results) else 1)
