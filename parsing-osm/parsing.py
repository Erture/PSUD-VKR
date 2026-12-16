
import json
from datetime import datetime, timezone
from pathlib import Path

import requests


BASE_DIR = Path(__file__).resolve().parent
RAW_DIR = BASE_DIR / "data" / "raw"

OVERPASS_URL = "https://overpass-api.de/api/interpreter"

CITY = "Москва"
REGION_CODE = "RU-MOW"
HEADERS = {
    "User-Agent": "PSUD-ParkMonitoring/1.0 (contact: erture2006@mail.ru)",
    "Accept": "application/json"
}
QUERY = f"""
[out:json][timeout:180];

area
  ["boundary"="administrative"]
  ["ISO3166-2"="{REGION_CODE}"]
  ->.searchArea;

nwr["leisure"="park"](area.searchArea);

out geom;
"""


def parse_osm():
    RAW_DIR.mkdir(parents=True, exist_ok=True)

    print(f"Источник: OpenStreetMap")
    print(f"Территория: {CITY}")
    print("Получение данных...")

    response = requests.post(
    OVERPASS_URL,
    data={"data": QUERY},
    headers=HEADERS,
    timeout=240
)

    if not response.ok:
        print(f"HTTP-статус: {response.status_code}")
        print(f"Ответ сервера:\n{response.text[:1000]}")

    response.raise_for_status()

    data = response.json()

    if data.get("remark"):
        raise RuntimeError(data["remark"])

    elements = data.get("elements")

    if not isinstance(elements, list) or not elements:
        raise RuntimeError(
            "Получена пустая или некорректная выгрузка"
        )

    raw_path = RAW_DIR / "osm_parks_raw.json"
    raw_path.write_bytes(response.content)

    metadata = {
        "source": "OpenStreetMap",
        "api": OVERPASS_URL,
        "territory": CITY,
        "region_code": REGION_CODE,
        "received_at": datetime.now(
            timezone.utc
        ).isoformat(),
        "osm_timestamp": data.get(
            "osm3s", {}
        ).get("timestamp_osm_base"),
        "record_count": len(elements),
        "query": QUERY
    }

    metadata_path = RAW_DIR / "metadata.json"

    metadata_path.write_text(
        json.dumps(
            metadata,
            ensure_ascii=False,
            indent=4
        ),
        encoding="utf-8"
    )

    print("\nПарсинг завершён.")
    print(f"Получено объектов: {len(elements)}")
    print(f"Размер выгрузки: {len(response.content) / 1024:.3f} КБ")
    print(f"Данные: {raw_path}")
    print(f"Метаданные: {metadata_path}")


if __name__ == "__main__":
    parse_osm()
