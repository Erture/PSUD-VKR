"""Разведочный анализ исходной выгрузки парков OSM.

Исходные данные не изменяются. Скрипт не нормализует геометрию,
не выполняет бизнес-правила и не исключает объекты из датасета.
Зависимости: стандартная библиотека Python 3.10+.
"""

import csv
import json
from collections import Counter
from pathlib import Path

BASE_DIR = Path(__file__).resolve().parent
RAW_FILE = BASE_DIR / "data" / "raw" / "osm_parks_raw.json"
METADATA_FILE = BASE_DIR / "data" / "raw" / "metadata.json"
OUTPUT_DIR = BASE_DIR / "data" / "analysis"

FLAG_DESCRIPTIONS = {
    "element_malformed": "Запись не является JSON-объектом",
    "osm_type_missing_or_unknown": "Тип OSM отсутствует или неизвестен",
    "osm_id_missing_or_invalid": "Идентификатор OSM отсутствует или некорректен",
    "duplicate_osm_identity": "Повторяется пара (osm_type, osm_id)",
    "tags_missing_or_invalid": "Теги отсутствуют или имеют неверную структуру",
    "tags_empty": "Словарь тегов пуст",
    "tag_value_not_string": "Значение тега не является строкой",
    "name_tag_missing": "Ключ name отсутствует",
    "name_tag_empty": "Значение name пустое",
    "leisure_not_park": "Тег leisure не равен park",
    "node_coordinates_missing_or_invalid": "Координаты точки отсутствуют или некорректны",
    "way_nodes_missing": "Список узлов линии отсутствует или пуст",
    "way_node_ids_not_closed": "Начальный и конечный узлы линии не совпадают",
    "way_geometry_missing": "Координаты линии отсутствуют",
    "way_node_coordinate_count_mismatch": "Числа узлов и координат не совпадают",
    "way_coordinates_missing_or_invalid": "Координаты линии отсутствуют или некорректны",
    "way_coordinates_not_closed": "Координаты начала и конца линии не совпадают",
    "way_fewer_than_three_distinct_points": "Меньше трёх различных координат линии",
    "relation_members_missing": "Список участников отношения отсутствует или пуст",
    "relation_member_malformed": "Участник отношения имеет неверную структуру",
    "relation_has_nested_relation": "Есть вложенные отношения",
    "relation_non_way_boundary_member": "В контуре есть участник, не являющийся way",
    "relation_way_geometry_missing": "У линии в составе отношения нет координат",
    "relation_way_coordinates_missing_or_invalid": "Координаты линии отношения неполные или некорректные",
    "relation_way_role_not_outer_or_inner": "У линии роль отличается от outer и inner",
    "relation_closed_member_too_few_points": "В замкнутой линии отношения меньше трёх различных точек",
    "relation_outer_members_missing": "Нет участников с ролью outer",
}
for role, label in (("outer", "внешнего"), ("inner", "внутреннего")):
    FLAG_DESCRIPTIONS.update({
        f"relation_{role}_endpoint_check_incomplete":
            f"Проверка концов {label} контура неполная",
        f"relation_{role}_unpaired_endpoints":
            f"У фрагментов {label} контура есть неспаренные концы",
        f"relation_{role}_branching_endpoints":
            f"У фрагментов {label} контура есть разветвления",
    })


def read_json(path):
    with path.open(encoding="utf-8") as file:
        return json.load(file)


def write_csv(filename, fields, rows):
    # BOM и разделитель ";" удобны для просмотра в табличных редакторах.
    with (OUTPUT_DIR / filename).open("w", encoding="utf-8-sig",
                                      newline="") as file:
        writer = csv.DictWriter(
            file,
            fieldnames=fields,
            delimiter=";",
            lineterminator="\n"
        )
        writer.writeheader()
        writer.writerows(rows)


def filled(value):
    """Есть ли непустое значение тега (без проверки его смысла)."""
    return value is not None and (
        not isinstance(value, str) or bool(value.strip())
    )


def valid_osm_id(value):
    return type(value) is int and value > 0


def coordinates(point):
    """Вернуть пару (долгота, широта), если координаты читаются."""
    if not isinstance(point, dict):
        return None
    lon, lat = point.get("lon"), point.get("lat")
    if type(lon) not in (int, float) or type(lat) not in (int, float):
        return None
    if not (-180 <= lon <= 180 and -90 <= lat <= 90):
        return None
    return lon, lat


def inspect_geometry(element, flags, member_counts):
    """Диагностика структуры координат, без построения полигонов."""
    osm_type = element.get("type")
    point_count = 0

    if osm_type == "node":
        if coordinates(element) is None:
            flags.add("node_coordinates_missing_or_invalid")
        else:
            point_count = 1

    elif osm_type == "way":
        nodes = element.get("nodes")
        geometry = element.get("geometry")
        if not isinstance(nodes, list) or not nodes:
            flags.add("way_nodes_missing")
        elif len(nodes) < 2 or nodes[0] != nodes[-1]:
            flags.add("way_node_ids_not_closed")

        if not isinstance(geometry, list) or not geometry:
            flags.add("way_geometry_missing")
        else:
            points = [coordinates(p) for p in geometry]
            point_count = sum(p is not None for p in points)

            if isinstance(nodes, list) and len(nodes) != len(points):
                flags.add("way_node_coordinate_count_mismatch")
            if None in points:
                flags.add("way_coordinates_missing_or_invalid")
            else:
                if len(points) < 2 or points[0] != points[-1]:
                    flags.add("way_coordinates_not_closed")
                if len(set(points)) < 3:
                    flags.add("way_fewer_than_three_distinct_points")

    elif osm_type == "relation":
        members = element.get("members")
        if not isinstance(members, list) or not members:
            flags.add("relation_members_missing")
            return point_count

        # Незамкнутые фрагменты контуров могут соединяться друг с другом.
        # Проверяем только степени их концов, не топологию полигонов.
        endpoints = {"outer": Counter(), "inner": Counter()}
        outer_count = 0
        complete_role = {"outer": True, "inner": True}

        for member in members:
            if not isinstance(member, dict):
                flags.add("relation_member_malformed")
                complete_role = dict.fromkeys(complete_role, False)
                continue

            member_type = member.get("type")
            role = member.get("role")
            member_type = member_type if isinstance(member_type, str) else "(нет типа)"
            role = role if isinstance(role, str) else "(нет роли)"
            geometry = member.get("geometry")
            member_counts[(member_type, role)] += 1

            if role == "outer":
                outer_count += 1

            if member_type == "relation":
                flags.add("relation_has_nested_relation")

            if role in endpoints and member_type != "way":
                flags.add("relation_non_way_boundary_member")
                complete_role[role] = False

            if member_type != "way":
                continue

            if not isinstance(geometry, list) or not geometry:
                flags.add("relation_way_geometry_missing")
                if role in endpoints:
                    complete_role[role] = False
                continue

            points = [coordinates(p) for p in geometry]
            point_count += sum(p is not None for p in points)

            if None in points or len(points) < 2:
                flags.add("relation_way_coordinates_missing_or_invalid")
                if role in endpoints:
                    complete_role[role] = False
                continue

            if role not in endpoints:
                flags.add("relation_way_role_not_outer_or_inner")
                continue

            if points[0] == points[-1]:
                if len(set(points)) < 3:
                    flags.add("relation_closed_member_too_few_points")
            else:
                endpoints[role][points[0]] += 1
                endpoints[role][points[-1]] += 1

        if outer_count == 0:
            flags.add("relation_outer_members_missing")

        for role, degrees in endpoints.items():
            if not complete_role[role]:
                flags.add(f"relation_{role}_endpoint_check_incomplete")
                continue
            if any(degree % 2 for degree in degrees.values()):
                flags.add(f"relation_{role}_unpaired_endpoints")
            if any(degree > 2 for degree in degrees.values()):
                flags.add(f"relation_{role}_branching_endpoints")

    return point_count


def analyze():
    raw = read_json(RAW_FILE)
    if not isinstance(raw, dict) or not isinstance(raw.get("elements"), list):
        raise ValueError("Ожидался JSON Overpass с массивом elements.")

    elements = raw["elements"]
    total = len(elements)
    metadata = read_json(METADATA_FILE) if METADATA_FILE.exists() else {}
    if not isinstance(metadata, dict):
        raise ValueError("Некорректная структура metadata.json.")

    OUTPUT_DIR.mkdir(parents=True, exist_ok=True)

    # Идентификатор OSM уникален в пределах типа объекта.
    identities = Counter(
        (e["type"], e["id"]) for e in elements
        if isinstance(e, dict)
        and e.get("type") in ("node", "way", "relation")
        and valid_osm_id(e.get("id"))
    )
    duplicate_keys = {key for key, count in identities.items() if count > 1}

    tag_counts = Counter()
    tag_filled_counts = Counter()
    tag_non_string_counts = Counter()
    tag_values = Counter()
    object_types = Counter()
    relation_types = Counter()
    member_counts = Counter()
    flag_counts = Counter()
    row_profiles = []

    for row_number, raw_element in enumerate(elements, start=1):
        flags = set()
        element = raw_element if isinstance(raw_element, dict) else {}
        if not isinstance(raw_element, dict):
            flags.add("element_malformed")

        osm_type, osm_id = element.get("type"), element.get("id")
        valid_type = osm_type in ("node", "way", "relation")
        type_label = osm_type if valid_type else "(неизвестный тип)"
        object_types[type_label] += 1

        if not valid_type:
            flags.add("osm_type_missing_or_unknown")
        if not valid_osm_id(osm_id):
            flags.add("osm_id_missing_or_invalid")
        if valid_type and valid_osm_id(osm_id):
            if (osm_type, osm_id) in duplicate_keys:
                flags.add("duplicate_osm_identity")

        tags = element.get("tags")
        if not isinstance(tags, dict):
            flags.add("tags_missing_or_invalid")
            tags = {}
        elif not tags:
            flags.add("tags_empty")

        for tag, value in tags.items():
            tag_counts[tag] += 1
            if filled(value):
                tag_filled_counts[tag] += 1
            if not isinstance(value, str):
                tag_non_string_counts[tag] += 1
                flags.add("tag_value_not_string")

            # Для непустых значений сохраняем частоту исходных значений.
            if filled(value):
                serialized = json.dumps(value, ensure_ascii=False, sort_keys=True)
                tag_values[(tag, serialized)] += 1

        name = tags.get("name")
        if "name" not in tags:
            flags.add("name_tag_missing")
        elif not filled(name):
            flags.add("name_tag_empty")

        if tags.get("leisure") != "park":
            flags.add("leisure_not_park")

        if osm_type == "relation":
            relation_type = tags.get("type")
            relation_types[
                relation_type if isinstance(relation_type, str)
                else "(не указан)"
            ] += 1

        point_count = inspect_geometry(element, flags, member_counts)
        flag_counts.update(flags)

        row_profiles.append({
            "row_number": row_number,
            "osm_type": osm_type,
            "osm_id": osm_id,
            "name": name,
            "leisure": tags.get("leisure"),
            "relation_type": tags.get("type") if osm_type == "relation" else "",
            "tag_count": len(tags),
            "coordinate_count": point_count,
            "diagnostic_flags": "|".join(sorted(flags)),
        })

    # Полнота полей: знаменатель — все записи исходной выгрузки.
    ordered_tags = sorted(tag_counts, key=lambda tag: (-tag_counts[tag], tag))
    write_csv("tag_profile.csv",
              ["tag", "present", "missing", "filled", "empty",
               "non_string", "filled_percent"],
              ({
                  "tag": tag,
                  "present": tag_counts[tag],
                  "missing": total - tag_counts[tag],
                  "filled": tag_filled_counts[tag],
                  "empty": tag_counts[tag] - tag_filled_counts[tag],
                  "non_string": tag_non_string_counts[tag],
                  "filled_percent": (
                      round(100 * tag_filled_counts[tag] / total, 2)
                      if total else ""
                  ),
              } for tag in ordered_tags))

    write_csv("tag_values.csv", ["tag", "value_json", "count"],
              ({"tag": tag, "value_json": value, "count": count}
               for (tag, value), count in sorted(
                   tag_values.items(), key=lambda item: (
                       item[0][0], -item[1], item[0][1]
                   )
               )))
    write_csv("record_profile.csv",
              ["row_number", "osm_type", "osm_id", "name", "leisure",
               "relation_type", "tag_count", "coordinate_count",
               "diagnostic_flags"],
              row_profiles)
    write_csv("relation_members.csv", ["member_type", "role", "count"],
              ({"member_type": member_type, "role": role, "count": count}
               for (member_type, role), count in member_counts.most_common()))
    write_csv("diagnostics.csv", ["flag", "description", "record_count"],
              ({"flag": flag, "description": FLAG_DESCRIPTIONS[flag],
                "record_count": count}
               for flag, count in sorted(
                   flag_counts.items(),
                   key=lambda item: (-item[1], item[0])
               )))

    expected = metadata.get("record_count")
    identities_count = sum(identities.values())
    lines = [
        "РАЗВЕДОЧНЫЙ АНАЛИЗ ДАННЫХ OSM",
        "=" * 58,
        f"Источник: {metadata.get('source', 'OpenStreetMap')}",
        f"Территория: {metadata.get('territory', 'не указана')}",
        f"Время получения: {metadata.get('received_at', 'не указано')}",
        f"Количество записей: {total}",
        f"Количество по metadata.json: {expected}",
        "Соответствие метаданным: " + (
            "да" if expected == total else
            "не проверено" if expected is None else "нет"
        ),
        f"Размер JSON: {RAW_FILE.stat().st_size / 1024:.3f} КиБ",
        "",
        "1. Типы объектов OSM",
    ]
    lines.extend(f"   {key}: {value}" for key, value in object_types.most_common())
    lines += [
        "",
        "2. Идентификаторы",
        f"   Уникальных пар (osm_type, osm_id): {len(identities)}",
        f"   Записей с некорректной парой: {total - identities_count}",
        f"   Повторяющихся пар: {len(duplicate_keys)}",
        f"   Повторных записей сверх первой: {identities_count - len(identities)}",
        "",
        "3. Атрибуты",
        f"   Уникальных ключей тегов: {len(tag_counts)}",
        f"   Записей с заполненным name: {tag_filled_counts['name']}",
        f"   Записей без ключа name: {total - tag_counts['name']}",
        f"   Записей с пустым name: {tag_counts['name'] - tag_filled_counts['name']}",
        "   20 наиболее распространённых тегов:",
    ]
    lines.extend(f"      {tag}: {tag_counts[tag]}" for tag in ordered_tags[:20])
    lines += ["", "4. Структура отношений OSM", "   Типы relations:"]
    lines.extend(f"      {key}: {value}" for key, value in relation_types.most_common())
    lines.append("   Участники отношений (тип, роль):")
    lines.extend(f"      {key[0]}, {key[1]}: {value}"
                 for key, value in member_counts.most_common())
    lines += ["", "5. Диагностические наблюдения (число записей):"]
    lines.extend(f"   {FLAG_DESCRIPTIONS[flag]}: {count}"
                 for flag, count in sorted(
                     flag_counts.items(),
                     key=lambda item: (-item[1], item[0])
                     ))
    if not flag_counts:
        lines.append("   Наблюдений по проверенным признакам нет.")
    lines += [
        "",
        "Отсутствие name, наличие вложенных отношений и другие признаки",
        "не означают автоматически непригодность объекта.",
        "Проверка концов фрагментов не заменяет проверку топологии.",
        "Ни одна запись не удалена; процент пригодности не рассчитывается.",
        "coordinate_count — количество доступных координат, а не уникальных вершин.",
        "",
        f"Результаты: {OUTPUT_DIR}",
    ]
    report = "\n".join(lines)
    (OUTPUT_DIR / "summary.txt").write_text(report + "\n", encoding="utf-8")
    print(report)


if __name__ == "__main__":
    analyze()
