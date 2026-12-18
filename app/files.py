"""Проверка формата обмена; не выполняет бизнес-валидацию объектов."""
import csv
import json
from datetime import datetime, timezone
from pathlib import Path

FIELDS = ['row_number', 'osm_type', 'osm_id', 'raw_payload', 'attributes', 'geometry_wkt']
# У крупных отношений OSM поля JSON могут превышать стандартный лимит CSV.
csv.field_size_limit(64 * 1024 * 1024)


def load_dataset(csv_path, metadata_path):
    meta = json.loads(Path(metadata_path).read_text(encoding='utf-8-sig'))
    if not isinstance(meta, dict):
        raise ValueError('Метаданные должны быть объектом JSON')
    if meta.get('geometry_srid', 4326) != 4326 or meta.get('geometry_encoding', 'WKT') != 'WKT':
        raise ValueError('Ожидается геометрия WKT с SRID 4326')
    source = meta.get('source_metadata', meta)
    if not isinstance(source, dict) or source.get('source') != 'OpenStreetMap':
        raise ValueError('Ожидаются метаданные OpenStreetMap')
    try:
        received = datetime.fromisoformat(source['received_at'].replace('Z', '+00:00'))
        stamp = datetime.fromisoformat(source['osm_timestamp'].replace('Z', '+00:00'))
        if received.utcoffset() is None or stamp.utcoffset() is None:
            raise ValueError
    except (KeyError, TypeError, AttributeError, ValueError) as exc:
        raise ValueError('В метаданных нужны received_at и osm_timestamp с часовым поясом') from exc
    region = source.get('region_code')
    if not isinstance(region, str) or not region.strip():
        raise ValueError('В метаданных отсутствует region_code')
    region_slug = 'moscow' if region == 'RU-MOW' else region.strip().lower()
    stamp_utc = stamp.astimezone(timezone.utc).isoformat().replace('+00:00', 'Z')
    version = f'osm-{region_slug}-{stamp_utc}'
    rows = []
    seen = set()
    with open(csv_path, encoding='utf-8-sig', newline='') as stream:
        reader = csv.DictReader(stream, delimiter=';')
        if reader.fieldnames != FIELDS:
            raise ValueError('Неверные столбцы CSV. Ожидается: ' + ';'.join(FIELDS))
        for row in reader:
            try:
                if None in row or any(v is None for v in row.values()):
                    raise ValueError('Неверное количество полей')
                number = int(row['row_number'])
                if number < 1 or number in seen:
                    raise ValueError('row_number должен быть положительным и уникальным')
                seen.add(number)
                raw = json.loads(row['raw_payload'])
                attrs = json.loads(row['attributes']) if row['attributes'] else None
                if raw is None or (attrs is not None and not isinstance(attrs, dict)):
                    raise ValueError('Неверная структура JSON')
                rows.append(dict(row_number=number, osm_type=row['osm_type'] or None,
                                 osm_id=int(row['osm_id']) if row['osm_id'] else None,
                                 raw_payload=raw, attributes=attrs,
                                 geometry_wkt=row['geometry_wkt'] or None))
            except (TypeError, ValueError) as exc:
                raise ValueError(f'CSV, строка {reader.line_num}: {exc}') from exc
    if not rows:
        raise ValueError('Датасет пуст')
    for count in (source.get('record_count'), meta.get('normalized_record_count')):
        if count is not None and count != len(rows):
            raise ValueError('Количество записей не совпадает с метаданными')
    return received, version, rows


def write_json(path, data):
    Path(path).write_text(json.dumps(data, ensure_ascii=False, indent=2, default=str) + '\n', encoding='utf-8')


def write_csv(path, rows, fields):
    with open(path, 'w', encoding='utf-8', newline='') as f:
        writer = csv.DictWriter(f, fieldnames=fields, delimiter=';', lineterminator='\n')
        writer.writeheader()
        for row in rows:
            writer.writerow({k: json.dumps(row[k], ensure_ascii=False) if isinstance(row[k], (dict, list)) else row[k] for k in fields})
