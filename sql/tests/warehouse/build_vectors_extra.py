"""Дополняет inventory_vectors_v2.json сценариями миграций 19–22 (старые 32 сценария и 11 проверок единиц не изменяются; запуск повторно ничего не дублирует).
Ожидаемые значения посчитаны вручную; их проверяет эталонная модель (test_inventory_model_v2.py) и SQL-тесты, сгенерированные gen_vector_sql.py."""
import json
from decimal import Decimal
from pathlib import Path

P = Path(__file__).resolve().parent / "inventory_vectors_v2.json"
V = json.loads(P.read_text(encoding="utf-8"))
six = lambda s: str(Decimal(s).quantize(Decimal("0.000001")))
common_stock = {"bun": "100", "meat": "10", "cheese": "2000", "sauce": "5000"}
burger_items = [{"dish_id": "burger", "qty": 1}]


def S(name, steps, stock, ledger_len, **extra):
    return {"name": name, "steps": steps, "stock": {p: six(v) for p, v in stock.items()}, "ledger_len": ledger_len, **extra}


NEW = [
    S("19–22: отмена поступления возвращает остаток, если товар не израсходован; повторная отмена ничего не меняет",
      [{"op": "receipt", "id": 10, "lines": [{"product_id": "meat", "qty": "5", "unit": "кг", "unit_price": "2500"}], "expect": {"duplicate": False, "total": "12500.00"}},
       {"op": "cancel_receipt", "id": 10, "reason": "ошибочная накладная", "expect": {"duplicate": False, "status": "cancelled"}},
       {"op": "cancel_receipt", "id": 10, "reason": "ошибочная накладная", "expect": {"duplicate": True, "status": "cancelled"}}],
      common_stock, 2),
    S("19–22: отмена поступления отклоняется, если товар уже израсходован (RECEIPT_CANNOT_CANCEL)",
      [{"op": "receipt", "id": 10, "lines": [{"product_id": "meat", "qty": "5", "unit": "кг", "unit_price": "2500"}], "expect": {"duplicate": False, "total": "12500.00"}},
       {"op": "sell", "order_id": 70, "items": [{"dish_id": "burger", "qty": 30}], "expect": {"duplicate": False}},
       {"op": "cancel_receipt", "id": 10, "reason": "ошибочная накладная", "expect": {"error": "RECEIPT_CANNOT_CANCEL", "short": ["meat"]}}],
      {"bun": "70", "meat": "0.6", "cheese": "1400", "sauce": "4100"}, 5, products={"bun": {"unit": "шт", "stock": "100"}, "meat": {"unit": "кг", "stock": "0.1"}, "cheese": {"unit": "г", "stock": "2000"}, "sauce": {"unit": "мл", "stock": "5000"}}),
    S("19–22: некорректная карта (несовместимые единицы, слишком малое количество) ничего не списывает и попадает в предупреждение invalid_recipe",
      [{"op": "sell", "order_id": 71, "items": [{"dish_id": "odd", "qty": 1}, {"dish_id": "tiny", "qty": 1}, {"dish_id": "burger", "qty": 1}],
        "expect": {"duplicate": False, "deducted": {"bun": "1", "meat": "0.15", "cheese": "20", "sauce": "30"}, "missing_recipe": [], "invalid_recipe": ["odd", "tiny"]}},
       {"op": "order_info", "order_id": 71, "expect": {"deducted": True, "warning": {"invalid_recipe": ["odd", "tiny"]}, "auto_cancelled": False, "voided": False, "manual_required": False}},
       {"op": "status", "dish_id": "odd", "qty": 1, "expect": {"status": "invalid_recipe", "short": []}}],
      {"bun": "99", "meat": "9.85", "cheese": "1980", "sauce": "4970"}, 4,
      recipes={"burger": [{"product_id": "bun", "qty": "1", "unit": "шт"}, {"product_id": "meat", "qty": "150", "unit": "г"}, {"product_id": "cheese", "qty": "20", "unit": "г"}, {"product_id": "sauce", "qty": "30", "unit": "мл"}],
               "odd": [{"product_id": "meat", "qty": "1", "unit": "шт"}], "tiny": [{"product_id": "meat", "qty": "0.0004", "unit": "г"}]}, raw_recipe=True),
    S("19–22: явная корректировка остатка (adjust): причина обязательна, не ниже нуля, повтор по ключу ничего не меняет",
      [{"op": "adjust", "key": "a1", "product_id": "bun", "delta": "-2", "reason": "бой при хранении", "expect": {"duplicate": False}},
       {"op": "adjust", "key": "a1", "product_id": "bun", "delta": "-2", "reason": "бой при хранении", "expect": {"duplicate": True}},
       {"op": "adjust", "key": "a2", "product_id": "bun", "delta": "-999", "reason": "ошибка ввода", "expect": {"error": "INSUFFICIENT_STOCK"}},
       {"op": "adjust", "key": "a3", "product_id": "bun", "delta": "0", "reason": "нулевая поправка", "expect": {"error": "INVALID_LINE"}},
       {"op": "adjust", "key": "a4", "product_id": "bun", "delta": "1", "reason": "", "expect": {"error": "REASON_REQUIRED"}},
       {"op": "adjust", "key": "a5", "product_id": "meat", "delta": "0.5", "reason": "излишек при пересчёте", "expect": {"duplicate": False}}],
      {"bun": "98", "meat": "10.5", "cheese": "2000", "sauce": "5000"}, 2),
    S("19–22: смена статуса станции (preparing, ready) не меняет склад; после начала приготовления отмена не возвращает продукты автоматически",
      [{"op": "sell", "order_id": 72, "items": [{"dish_id": "burger", "qty": 2}], "expect": {"duplicate": False}},
       {"op": "advance", "order_id": 72, "to": "preparing", "expect": {"stock_changed": False}},
       {"op": "advance", "order_id": 72, "to": "ready", "expect": {"stock_changed": False}},
       {"op": "sell", "order_id": 72, "items": [{"dish_id": "burger", "qty": 2}], "expect": {"duplicate": True}},
       {"op": "cancel", "order_id": 72, "expect": {"duplicate": False, "restored": {}, "manual_required": True}}],
      {"bun": "98", "meat": "9.7", "cheese": "1960", "sauce": "4940"}, 4),
]

# D8 (аудит): ключ идемпотентности привязан к СОДЕРЖИМОМУ. Тот же ключ и то же содержимое — повтор (duplicate: true); тот же ключ с другим содержимым — IDEMPOTENCY_KEY_REUSED.
NEW.append(S("19–22: ключ идемпотентности привязан к содержимому (D8): то же содержимое — повтор, другое — IDEMPOTENCY_KEY_REUSED",
      [{"op": "sell", "order_id": 80, "items": [{"dish_id": "burger", "qty": 2}], "expect": {"duplicate": False}},
       {"op": "cancel", "order_id": 80, "cooking": True, "expect": {"manual_required": True}},
       {"op": "return", "order_id": 80, "ref": "k1", "reason": "булочки не вскрыты", "lines": [{"product_id": "bun", "qty": 1}], "expect": {"duplicate": False, "restored": {"bun": "1.000000"}}},
       {"op": "return", "order_id": 80, "ref": "k1", "reason": "булочки не вскрыты", "lines": [{"product_id": "bun", "qty": 1}], "expect": {"duplicate": True}},
       {"op": "return", "order_id": 80, "ref": "k1", "reason": "булочки не вскрыты", "lines": [{"product_id": "bun", "qty": 2}], "expect": {"error": "IDEMPOTENCY_KEY_REUSED"}},
       {"op": "return", "order_id": 80, "ref": "k1", "reason": "другая причина", "lines": [{"product_id": "bun", "qty": 1}], "expect": {"error": "IDEMPOTENCY_KEY_REUSED"}},
       {"op": "return", "order_id": 80, "ref": "k1", "reason": "булочки не вскрыты", "lines": [{"product_id": "sauce", "qty": 10}], "expect": {"error": "IDEMPOTENCY_KEY_REUSED"}},
       {"op": "return", "order_id": 80, "ref": "k2", "reason": "слишком точно", "lines": [{"product_id": "bun", "qty": "0.0000004"}], "expect": {"error": "INVALID_LINE"}},
       {"op": "writeoff", "ref": "w1", "product_id": "meat", "qty": "0.1", "reason": "порча партии", "expect": {"duplicate": False, "written_off": "0.1"}},
       {"op": "writeoff", "ref": "w1", "product_id": "meat", "qty": "0.1", "reason": "порча партии", "expect": {"duplicate": True}},
       {"op": "writeoff", "ref": "w1", "product_id": "meat", "qty": "0.2", "reason": "порча партии", "expect": {"error": "IDEMPOTENCY_KEY_REUSED"}},
       {"op": "writeoff", "ref": "w1", "product_id": "cheese", "qty": "0.1", "reason": "порча партии", "expect": {"error": "IDEMPOTENCY_KEY_REUSED"}},
       {"op": "writeoff", "ref": "w1", "product_id": "meat", "qty": "0.1", "reason": "иная причина", "expect": {"error": "IDEMPOTENCY_KEY_REUSED"}},
       {"op": "adjust", "key": "a1", "product_id": "bun", "delta": "5", "reason": "найден остаток", "expect": {"duplicate": False}},
       {"op": "adjust", "key": "a1", "product_id": "bun", "delta": "5", "reason": "найден остаток", "expect": {"duplicate": True}},
       {"op": "adjust", "key": "a1", "product_id": "bun", "delta": "6", "reason": "найден остаток", "expect": {"error": "IDEMPOTENCY_KEY_REUSED"}},
       {"op": "adjust", "key": "a1", "product_id": "meat", "delta": "5", "reason": "найден остаток", "expect": {"error": "IDEMPOTENCY_KEY_REUSED"}},
       {"op": "receipt", "id": 10, "lines": [{"product_id": "meat", "qty": "1", "unit": "кг", "unit_price": "100"}], "expect": {"duplicate": False, "total": "100.00"}},
       {"op": "receipt", "id": 10, "lines": [{"product_id": "meat", "qty": "1", "unit": "кг", "unit_price": "100"}], "expect": {"duplicate": True}},
       {"op": "receipt", "id": 10, "lines": [{"product_id": "meat", "qty": "2", "unit": "кг", "unit_price": "100"}], "expect": {"error": "IDEMPOTENCY_KEY_REUSED"}}],
      {"bun": "104", "meat": "10.6", "cheese": "1960", "sauce": "4940"}, 8))

# D8: два исходных сценария (4 и 13 из docs/contracts/inventory_vectors.json) повторяли ключ с ДРУГИМ содержимым и ждали duplicate: true. Теперь повтор в них идентичен,
# а отдельный шаг проверяет отказ при другом содержимом. Исходный контракт (v1) не менялся; его повторы с другим содержимым объявлены устаревшими (поле d8_amended).
def amend():
    done = []
    sc = V["scenarios"][4]
    assert sc["name"].startswith("поступление увеличивает остаток один раз")
    if not any(st["expect"].get("error") == "IDEMPOTENCY_KEY_REUSED" for st in sc["steps"]):
        first = sc["steps"][0]
        sc["steps"][1]["lines"] = json.loads(json.dumps(first["lines"]))
        sc["steps"].insert(2, {"op": "receipt", "id": 10, "lines": [{"product_id": "meat", "qty": "6", "unit": "кг", "unit_price": "2500"}], "expect": {"error": "IDEMPOTENCY_KEY_REUSED"}})
    done.append(sc["name"])
    sc = V["scenarios"][13]
    assert sc["name"].startswith("после начала приготовления возвращаются только указанные")
    if not any(st["expect"].get("error") == "IDEMPOTENCY_KEY_REUSED" for st in sc["steps"]):
        first = sc["steps"][2]
        sc["steps"][3]["lines"] = json.loads(json.dumps(first["lines"]))
        sc["steps"].insert(4, {"op": "return", "order_id": 6, "ref": "r1", "reason": "булочки не вскрыты", "lines": [{"product_id": "bun", "qty": 2}], "expect": {"error": "IDEMPOTENCY_KEY_REUSED"}})
        sc["steps"].insert(5, {"op": "return", "order_id": 6, "ref": "r1", "reason": "другая причина", "lines": first["lines"], "expect": {"error": "IDEMPOTENCY_KEY_REUSED"}})
    done.append(sc["name"])
    V["d8_amended"] = done


amend()

have = {s["name"] for s in V["scenarios"]}
added = [s for s in NEW if s["name"] not in have]
V["scenarios"] += added
V["warehouse_19_22_added"] = sorted({s["name"] for s in NEW})
P.write_text(json.dumps(V, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
print("сценариев всего:", len(V["scenarios"]), "| добавлено сейчас:", len(added))
