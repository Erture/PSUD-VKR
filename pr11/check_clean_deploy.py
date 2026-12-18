"""Чистое развёртывание в ОТДЕЛЬНОМ временном контейнере. БД psud-db не изменяется.

python pr11/check_clean_deploy.py pr6/create_tables.sql
Порт 5434; после проверки GUI контейнер автоматически останавливается.
"""
import os
from pathlib import Path
import secrets
import subprocess
import sys
import time
from uuid import uuid4

ROOT = Path(__file__).resolve().parents[1]
NAME = 'psud-pr11-clean-' + uuid4().hex[:8]
PORT = '5434'

def command(args, *, data=None, env=None, quiet=False):
    result = subprocess.run(args, input=data, env=env, capture_output=True)
    if result.returncode:
        raise RuntimeError(result.stderr.decode(errors='replace') or result.stdout.decode(errors='replace'))
    if not quiet and result.stdout:
        print(result.stdout.decode(errors='replace').strip())
    return result.stdout

def sql(data):
    return command(['docker','exec','-i',NAME,'psql','-X','-v','ON_ERROR_STOP=1','-U','postgres','-d','park_monitoring'],data=data,quiet=True)

def main():
    if len(sys.argv)!=2:
        print('Укажите путь к первому DDL-скрипту ПР 6.')
        return 2
    ddl = Path(sys.argv[1]).resolve()
    scripts=[ddl]+[ROOT/p for p in [
        'pr7/02_insert_data.sql','pr7/02_check_load.sql','pr7/03_queries.sql','pr7/04_verify_constraints.sql',
        'pr8/04_functions.sql','pr8/05_procedures.sql','pr8/06_triggers.sql','pr8/07_initial_rules.sql','pr8/08_test_logic.sql',
        'pr9/09_roles.sql','pr9/10_test_access.sql','pr9/11_check_privileges.sql']]
    csv=ROOT/'parsing-osm/data/normalized/osm_parks_normalized.csv'
    for path in [*scripts,csv]:
        if not path.is_file():
            print('Файл не найден:',path)
            return 2
    env=dict(os.environ,POSTGRES_PASSWORD=secrets.token_hex(24))
    started=False
    try:
        print('Создаётся отдельный контейнер:',NAME,flush=True)
        command(['docker','run','--rm','-d','--platform','linux/amd64','--name',NAME,'-e','POSTGRES_PASSWORD',
                 '-e','POSTGRES_DB=park_monitoring','-p',f'127.0.0.1:{PORT}:5432','postgis/postgis:17-3.5'],env=env,quiet=True)
        started=True
        for attempt in range(90):
            # Проверяем именно TCP: временный локальный postmaster при init не слушает TCP.
            result=subprocess.run(['docker','exec',NAME,'pg_isready','-h','127.0.0.1','-U','postgres','-d','park_monitoring'],capture_output=True)
            if result.returncode==0:
                break
            time.sleep(1)
        else:
            raise RuntimeError('PostgreSQL не готов за 90 секунд')
        command(['docker','cp',str(csv),f'{NAME}:/tmp/osm_parks_normalized.csv'],quiet=True)
        for path in scripts:
            print('SQL:',path.name,flush=True)
            # PR9 role test requires an existing completed run on the real dataset.
            if path.name=='10_test_access.sql':
                sql(b"""DO $$ DECLARE ds bigint; rid bigint;
                BEGIN SELECT dataset_id INTO STRICT ds FROM staging.datasets
                WHERE version='osm-moscow-2026-12-15T21:24:17Z';
                CALL validation.run_validation(ds,'analyst',rid); END $$;""")
            sql(path.read_bytes())
        analyst=secrets.token_hex(24)
        admin=secrets.token_hex(24)
        sql(f"ALTER ROLE psud_app_analyst PASSWORD '{analyst}'; ALTER ROLE psud_app_admin PASSWORD '{admin}';".encode())
        child_env=dict(os.environ,PSUD_DB_HOST='127.0.0.1',PSUD_DB_PORT=PORT,PSUD_DB_NAME='park_monitoring',
                       PSUD_ANALYST_PASSWORD=analyst,PSUD_ADMIN_PASSWORD=admin)
        # Не меняем .env.app и не печатаем пароли.
        print('Проверка подключений к чистой БД:',flush=True)
        subprocess.run([sys.executable,'-c',"from app.db import Database; print(Database('analyst').identity()); print(Database('admin').identity())"],
                       cwd=ROOT,env=child_env,check=True)
        print('Открывается GUI на чистой БД (порт 5434). Проверьте реестр, отчёт и смену роли; затем закройте окно.',flush=True)
        subprocess.run([sys.executable,'-m','app'],cwd=ROOT,env=child_env,check=True)
        print('SQL и подключения проверены; GUI завершил работу. Визуальный результат отметьте вручную.')
        return 0
    except Exception as exc:
        print('Ошибка чистого развёртывания:',exc)
        return 1
    finally:
        if started:
            # Останавливаем только контейнер, который создали в этой сессии.
            subprocess.run(['docker','stop',NAME],capture_output=True)
            print('Временный контейнер остановлен. Основная БД psud-db не затронута.')

if __name__=='__main__':
    sys.exit(main())
