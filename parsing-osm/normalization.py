"""Нормализация выгрузки парков OSM для staging.park_records.

Python 3.10+, только стандартная библиотека.
Запуск: python3 normalization.py
Исходные JSON не изменяются. Валидация и исправление топологии не выполняются.
"""

import csv
import hashlib
import json
from collections import Counter, defaultdict
from pathlib import Path

BASE_DIR = Path(__file__).resolve().parent
RAW_FILE = BASE_DIR / "data" / "raw" / "osm_parks_raw.json"
METADATA_FILE = BASE_DIR / "data" / "raw" / "metadata.json"
OUTPUT_DIR = BASE_DIR / "data" / "normalized"
SRID = 4326

# Единый набор базовых атрибутов для будущих правил валидации.
# Остальные OSM-теги также сохраняются в attributes без изменений.
BASE_ATTRIBUTES = (
    "name", "leisure", "name:ru", "name:en", "operator",
    "opening_hours", "website", "contact:website", "wikidata",
    "wikipedia", "access", "description", "start_date", "type",
)

FIELDS = (
    "row_number", "osm_type", "osm_id",
    "raw_payload", "attributes", "geometry_wkt",
)


class GeometryError(ValueError):
    """По имеющимся данным геометрию нельзя однозначно представить."""


def json_text(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"),
                      allow_nan=False)


def read_json(path):
    with path.open(encoding="utf-8") as file:
        return json.load(file)


def point_from_osm(point):
    if not isinstance(point, dict):
        raise GeometryError("Отсутствует объект координат")
    lon, lat = point.get("lon"), point.get("lat")
    if (type(lon) not in (int, float) or type(lat) not in (int, float)
            or not (-180 <= lon <= 180 and -90 <= lat <= 90)):
        raise GeometryError("Координаты отсутствуют или вне допустимого диапазона")
    # OSM: lon/lat; в WKT порядок X Y, то есть долгота, широта.
    return lon, lat


def points_from_osm(geometry):
    if not isinstance(geometry, list) or len(geometry) < 2:
        raise GeometryError("Нет достаточного числа координат линии")
    return [point_from_osm(point) for point in geometry]


def ring_structure(ring):
    # Минимум для структурного представления кольца WKT.
    # Самопересечения, ориентация и топология здесь не исправляются.
    return len(ring) >= 4 and ring[0] == ring[-1]


def assemble_rings(segments, role):
    """Собрать кольца из исходных фрагментов без добавления координат.

    Концы соединяются только при точном совпадении lon/lat.
    Разрешается изменить порядок фрагментов или развернуть их.
    """
    rings, open_segments = [], []
    for segment in segments:
        if segment[0] == segment[-1]:
            if not ring_structure(segment):
                raise GeometryError(f"{role}: слишком короткое замкнутое кольцо")
            rings.append(segment)
        else:
            open_segments.append(segment)

    endpoints = defaultdict(list)
    for index, segment in enumerate(open_segments):
        endpoints[segment[0]].append(index)
        endpoints[segment[-1]].append(index)

    if any(len(indices) != 2 for indices in endpoints.values()):
        raise GeometryError(
            f"{role}: концы фрагментов не образуют однозначные замкнутые кольца"
        )

    used = set()
    for start_index, segment in enumerate(open_segments):
        if start_index in used:
            continue
        ring = list(segment)
        used.add(start_index)
        while ring[-1] != ring[0]:
            candidates = [i for i in endpoints[ring[-1]] if i not in used]
            if len(candidates) != 1:
                raise GeometryError(f"{role}: не удалось соединить фрагменты")
            index = candidates[0]
            following = open_segments[index]
            if following[0] != ring[-1]:
                following = following[::-1]
            ring.extend(following[1:])
            used.add(index)
        if not ring_structure(ring):
            raise GeometryError(f"{role}: слишком короткое собранное кольцо")
        rings.append(ring)

    return rings


def point_in_ring(point, ring):
    """Положение точки: 1 внутри, 0 на границе, -1 снаружи.

    Используется только для распределения отверстий между оболочками,
    а не для проверки топологической корректности.
    """
    x, y = point
    inside = False
    for (ax, ay), (bx, by) in zip(ring, ring[1:]):
        if (min(ax, bx) <= x <= max(ax, bx)
                and min(ay, by) <= y <= max(ay, by)
                and (bx - ax) * (y - ay) == (by - ay) * (x - ax)):
            return 0
        if (ay > y) != (by > y):
            intersection = ax + (y - ay) * (bx - ax) / (by - ay)
            if x < intersection:
                inside = not inside
    return 1 if inside else -1


def assign_holes(outers, inners):
    polygons = [[ring] for ring in outers]
    for inner in inners:
        if len(outers) == 1:
            # При единственной оболочке принадлежность по роли однозначна.
            # Даже некорректное отверстие остаётся для последующей валидации.
            polygons[0].append(inner)
            continue

        candidates = []
        for i, outer in enumerate(outers):
            # Проверка вершин нужна лишь для выбора оболочки.
            positions = [point_in_ring(p, outer) for p in inner[:-1]]
            if all(p >= 0 for p in positions) and any(p == 1 for p in positions):
                candidates.append(i)
        if len(candidates) != 1:
            raise GeometryError("inner: невозможно однозначно выбрать внешний контур")
        polygons[candidates[0]].append(inner)
    return polygons


def relation_polygons(element):
    members = element.get("members")
    if not isinstance(members, list) or not members:
        raise GeometryError("Нет участников отношения")

    segments = {"outer": [], "inner": []}
    for member in members:
        if not isinstance(member, dict):
            raise GeometryError("Некорректная структура участника отношения")
        role, member_type = member.get("role"), member.get("type")

        # subarea, label и admin_centre не описывают границу.
        if role in ("subarea", "label", "admin_centre"):
            continue
        if role not in segments:
            raise GeometryError(f"Неизвестная роль участника: {role!r}")
        if member_type != "way":
            # В этой выгрузке геометрия вложенных boundary relations
            # не предоставлена. Нельзя молча пропускать такой контур.
            raise GeometryError(
                f"{role}: не поддержан участник {member_type} "
                f"с ref={member.get('ref')}; требуется полная геометрия"
            )
        try:
            segment = points_from_osm(member.get("geometry"))
        except GeometryError as exc:
            raise GeometryError(f"{role}, way {member.get('ref')}: {exc}") from exc
        segments[role].append(segment)

    if not segments["outer"]:
        raise GeometryError("Нет внешних контуров")

    outers = assemble_rings(segments["outer"], "outer")
    inners = assemble_rings(segments["inner"], "inner")
    return assign_holes(outers, inners)


def wkt_coordinates(points):
    # repr сохраняет точность считанных чисел без дополнительного округления.
    return ", ".join(f"{x!r} {y!r}" for x, y in points)


def wkt_polygon_body(polygon):
    return "(" + ", ".join(
        "(" + wkt_coordinates(ring) + ")" for ring in polygon
    ) + ")"


def normalize_geometry(element):
    osm_type = element.get("type")
    if osm_type == "node":
        point = point_from_osm(element)
        return "Point", "POINT (" + wkt_coordinates([point]) + ")", ""

    if osm_type == "way":
        points = points_from_osm(element.get("geometry"))
        nodes = element.get("nodes")
        # Если доступны ID концов, учитываем их, а не только координаты.
        ids_closed = (not isinstance(nodes, list) or not nodes
                      or (len(nodes) >= 2 and nodes[0] == nodes[-1]))
        if ring_structure(points) and ids_closed:
            return "Polygon", "POLYGON " + wkt_polygon_body([points]), ""
        return (
            "LineString", "LINESTRING (" + wkt_coordinates(points) + ")",
            "Линия не представима замкнутым кольцом; сохранена как линия",
        )

    if osm_type == "relation":
        polygons = relation_polygons(element)
        if len(polygons) == 1:
            return "Polygon", "POLYGON " + wkt_polygon_body(polygons[0]), ""
        return (
            "MultiPolygon",
            "MULTIPOLYGON (" + ", ".join(
                wkt_polygon_body(polygon) for polygon in polygons
            ) + ")",
            "",
        )
    raise GeometryError("Неизвестный или отсутствующий тип OSM")


def normalize_record(raw_element, row_number):
    element = raw_element if isinstance(raw_element, dict) else {}
    osm_type = element.get("type")
    osm_id = element.get("id")
    notes = []

    # Непредставимые значения переводятся в NULL; оригинал в raw_payload.
    # Не подменяем ошибочные значения фиктивными идентификаторами.
    if not isinstance(osm_type, str) or "\x00" in osm_type:
        osm_type = None
        notes.append("Тип OSM не представим строкой PostgreSQL")
    if type(osm_id) is not int or not -(2**63) <= osm_id < 2**63:
        osm_id = None
        notes.append("ID OSM не представим типом BIGINT")

    tags = element.get("tags")
    if isinstance(tags, dict):
        attributes = dict.fromkeys(BASE_ATTRIBUTES)
        attributes.update(tags)
    else:
        attributes = None
        notes.append("Словарь тегов отсутствует или некорректен")

    try:
        geometry_type, wkt, note = normalize_geometry(element)
        if note:
            notes.append(note)
    except GeometryError as exc:
        geometry_type, wkt = None, None
        notes.append(str(exc))

    row = {
        "row_number": row_number,
        "osm_type": osm_type,
        "osm_id": osm_id,
        "raw_payload": json_text(raw_element),
        "attributes": json_text(attributes) if attributes is not None else None,
        "geometry_wkt": wkt,
    }
    log = {
        "row_number": row_number,
        "osm_type": osm_type,
        "osm_id": osm_id,
        "geometry_type": geometry_type,
        "normalization_status": (
            "geometry_unavailable" if wkt is None
            else "represented_with_notes" if notes
            else "represented"
        ),
        "notes": " | ".join(notes),
    }
    return row, log


def write_csv(path, fields, records):
    # UTF-8 без BOM, ";" — тот же разделитель, что в таблицах EDA.
    # Пустые ячейки nullable полей означают SQL NULL при импорте.
    with path.open("w", encoding="utf-8", newline="") as file:
        writer = csv.DictWriter(
            file,
            fieldnames=fields,
            delimiter=";",
            lineterminator="\n"
        )
        writer.writeheader()
        writer.writerows(records)


def normalize():
    source = read_json(RAW_FILE)
    if not isinstance(source, dict) or not isinstance(source.get("elements"), list):
        raise ValueError("Ожидался JSON Overpass с массивом elements")
    elements = source["elements"]
    metadata = read_json(METADATA_FILE) if METADATA_FILE.exists() else {}
    if not isinstance(metadata, dict):
        raise ValueError("Некорректная структура metadata.json")

    records, logs = [], []
    for row_number, element in enumerate(elements, start=1):
        row, log = normalize_record(element, row_number)
        records.append(row)
        logs.append(log)

    assert len(records) == len(elements)
    geometry_counts = Counter(log["geometry_type"] or "NULL" for log in logs)
    status_counts = Counter(log["normalization_status"] for log in logs)

    OUTPUT_DIR.mkdir(parents=True, exist_ok=True)
    write_csv(OUTPUT_DIR / "osm_parks_normalized.csv", FIELDS, records)
    log_fields = ("row_number", "osm_type", "osm_id", "geometry_type",
                  "normalization_status", "notes")
    write_csv(OUTPUT_DIR / "normalization_log.csv", log_fields, logs)

    # Исходные метаданные остаются отдельным неизменным файлом.
    result_metadata = {
        "source_metadata": metadata,
        "source_sha256": hashlib.sha256(RAW_FILE.read_bytes()).hexdigest(),
        "source_record_count": len(elements),
        "normalized_record_count": len(records),
        "geometry_srid": SRID,
        "geometry_encoding": "WKT",
        "csv_encoding": "UTF-8",
        "csv_delimiter": ";",
        "geometry_counts": dict(geometry_counts),
        "normalization_status_counts": dict(status_counts),
        "base_attributes": list(BASE_ATTRIBUTES),
    }
    (OUTPUT_DIR / "normalization_metadata.json").write_text(
        json.dumps(result_metadata, ensure_ascii=False, indent=2) + "\n",
        encoding="utf-8",
    )

    lines = [
        "НОРМАЛИЗАЦИЯ ДАННЫХ OSM",
        "=" * 58,
        f"Источник: {metadata.get('source', 'OpenStreetMap')}",
        f"Территория: {metadata.get('territory', 'не указана')}",
        f"Получено записей: {len(elements)}",
        f"Нормализовано записей: {len(records)}",
        f"Удалено записей: {len(elements) - len(records)}",
        f"Система координат: EPSG:{SRID}",
        "",
        "Представление геометрии:",
    ]
    lines.extend(f"   {name}: {count}" for name, count in geometry_counts.most_common())
    lines += ["", "Записи без восстановленной геометрии:"]
    for log in logs:
        if log["geometry_type"] is None:
            lines.append(
                f"   Строка {log['row_number']}, {log['osm_type']}/{log['osm_id']}: "
                + log["notes"]
            )
    if not geometry_counts["NULL"]:
        lines.append("   Нет")
    lines += [
        "",
        "Исходные записи и теги сохранены.",
        "Геометрия NULL не означает удаление объекта.",
        "Топологическая корректность и бизнес-правила ещё не проверялись.",
        f"Результаты: {OUTPUT_DIR}",
    ]
    summary = "\n".join(lines)
    (OUTPUT_DIR / "summary.txt").write_text(summary + "\n", encoding="utf-8")
    print(summary)


if __name__ == "__main__":
    normalize()
