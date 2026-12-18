from pathlib import Path
import os
from dotenv import load_dotenv

ROOT = Path(__file__).resolve().parent.parent
load_dotenv(ROOT / '.env.app')

ROLES = {'analyst': ('Аналитик', 'psud_app_analyst', 'PSUD_ANALYST_PASSWORD'),
         'admin': ('Администратор', 'psud_app_admin', 'PSUD_ADMIN_PASSWORD')}


def connection_params(role):
    _, user, password_key = ROLES[role]
    password = os.getenv(password_key)
    if not password:
        raise ValueError(f'Укажите {password_key} в файле .env.app')
    return dict(host=os.getenv('PSUD_DB_HOST', '127.0.0.1'),
                port=int(os.getenv('PSUD_DB_PORT', '5433')),
                dbname=os.getenv('PSUD_DB_NAME', 'park_monitoring'),
                user=user, password=password, connect_timeout=5)
