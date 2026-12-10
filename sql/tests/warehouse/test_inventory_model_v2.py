"""Тесты эталонной модели склада v2 и векторов v2 (миграции 19–22; БЕЗ базы данных). Запуск:  python3 -m unittest -v test_inventory_model_v2  (из sql/tests/warehouse/)
Числа сравниваются по значению (Decimal), а не по строке. Эти же векторы превращаются в SQL-тесты генератором gen_vector_sql.py."""

import hashlib
import json
import random
import sys
import unittest
from decimal import Decimal as D
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import inventory_model_v2 as im  # noqa: E402

V2 = json.loads((HERE / "inventory_vectors_v2.json").read_text(encoding="utf-8"))
AMENDED_BY_D8 = {4, 13}     # индексы исходных сценариев, изменённых решением D8 (ключ идемпотентности привязан к содержимому)
V1 = json.loads((HERE.parents[2] / "docs" / "contracts" / "inventory_vectors.json").read_text(encoding="utf-8"))   # исходные векторы (v1) лежат в репозитории


def same(got, want, path="") -> None:
    """Сравнение по значению: числа-строки с Decimal, словари — по набору ключей, списки — поэлементно."""
    if isinstance(want, dict):
        assert isinstance(got, dict), f"{path}: ожидался словарь, получено {got!r}"
        assert set(got) == set(want), f"{path}: ключи {sorted(got)} != {sorted(want)}"
        for k in want:
            same(got[k], want[k], f"{path}.{k}")
    elif isinstance(want, list):
        assert list(got) == want, f"{path}: {got!r} != {want!r}"
    elif isinstance(want, str) and isinstance(got, D):
        assert got == D(want), f"{path}: {got} != {want}"
    elif isinstance(want, bool) or want is None:
        assert got is want, f"{path}: {got!r} is not {want!r}"
    else:
        assert got == want, f"{path}: {got!r} != {want!r}"


def run_scenario(test, V, sc):
    products = sc.get("products") or V["common"]["products"]
    recipes = sc["recipes"] if "recipes" in sc else V["common"]["recipes"]
    w = im.Warehouse(products)
    for st in sc["steps"]:
        exp, role = st["expect"], st.get("role", "cashier")
        ops = {
            "sell": lambda: w.sell(st["order_id"], st["items"], recipes, role),
            "cancel": lambda: w.cancel_order(st["order_id"], st.get("cooking")),
            "cook": lambda: w.mark_cooking(st["order_id"], st.get("via", "station")),
            "order_info": lambda: w.order_info(st["order_id"]),
            "return": lambda: w.return_selected(st["order_id"], st["ref"], st["lines"], st["reason"]),
            "writeoff": lambda: w.write_off(st["ref"], st["product_id"], st["qty"], st["reason"]),
            "status": lambda: w.dish_status(st["dish_id"], recipes, st["qty"], role),
            "receipt": lambda: w.confirm_receipt(st["id"], st["lines"]),
            "count": lambda: w.confirm_count(st["id"], st["lines"]),
            "count_open": lambda: w.count_open(st["id"]),
            "count_set": lambda: w.count_set(st["id"], st["product_id"], st["actual"], st.get("reason")),
            "count_confirm": lambda: w.count_confirm(st["id"]),
            "recipe": lambda: {"per_portion": im.check_recipe(st["lines"], products)},
            "cancel_receipt": lambda: w.cancel_receipt(st["id"], st["reason"]),
            "adjust": lambda: w.adjust(st["key"], st["product_id"], st["delta"], st["reason"]),
            "advance": lambda: w.advance(st["order_id"], st["to"]),
        }
        call = ops[st["op"]]
        if "error" in exp:
            with test.assertRaises(im.StockError) as cm:
                call()
            test.assertEqual(cm.exception.code, exp["error"], st)
            if "short" in exp:
                test.assertEqual([s["product_id"] for s in cm.exception.data["short"]], exp["short"])
            if "short_fields" in exp:
                for s in cm.exception.data["short"]:
                    test.assertEqual(sorted(s), exp["short_fields"])
            continue
        res = call()
        for k, v in exp.items():
            if k == "short":
                test.assertEqual([s["product_id"] for s in res["short"]], v)
            elif k == "short_fields":
                for s in res["short"]:
                    test.assertEqual(sorted(s), v)
            else:
                same(res[k], v, k)
        if st["op"] in ("count_set",) and exp == {}:
            pass
    same(w.stock, sc["stock"], "stock")
    test.assertEqual(len(w.ledger), sc["ledger_len"], sc["name"])
    test.assertTrue(w.verify(), sc["name"])
    return w


class VectorsV2(unittest.TestCase):
    def test_units(self):
        for u in V2["units"]:
            with self.subTest(u=u):
                if "error" in u:
                    with self.assertRaises(im.StockError) as cm:
                        im.convert(u["qty"], u["from"], u["to"])
                    self.assertEqual(cm.exception.code, u["error"])
                else:
                    self.assertEqual(im.convert(u["qty"], u["from"], u["to"]), D(u["expect"]))

    def test_all_scenarios(self):
        for sc in V2["scenarios"]:
            with self.subTest(sc["name"]):
                run_scenario(self, V2, sc)

    def test_original_19_scenarios_kept_with_same_inputs(self):
        """Первые 19 сценариев v2 — исходные: имена и входы шагов не изменены (меняются только форма чисел и необязательные поля)."""
        self.assertEqual(V2["original_scenarios_count"], 19)
        self.assertEqual(len(V1["scenarios"]), 19)

        def inputs(sc):
            return [{k: v for k, v in st.items() if k != "expect"} for st in sc["steps"]], sc.get("products")

        def reuse(st):
            return st["expect"].get("error") == "IDEMPOTENCY_KEY_REUSED"
        for i, (a, b) in enumerate(zip(V1["scenarios"], V2["scenarios"][:19])):
            with self.subTest(a["name"]):
                self.assertEqual(a["name"], b["name"])
                if i in AMENDED_BY_D8:
                    # D8: повтор ключа с ДРУГИМ содержимым теперь отклоняется. Здесь отличаются только (1) содержимое повторного шага, ставшее идентичным первому,
                    # и (2) добавленные шаги с ожиданием IDEMPOTENCY_KEY_REUSED. Остальное — как в исходном контракте.
                    kept = [st for st in b["steps"] if not reuse(st)]
                    self.assertEqual(len(kept), len(a["steps"]))
                    for old, new in zip(a["steps"], kept):
                        strip = lambda st: {k: v for k, v in st.items() if k not in ("expect", "lines")}
                        self.assertEqual(strip(old), strip(new))
                        if "lines" in old and old["lines"] != new["lines"]:
                            self.assertTrue(new["expect"].get("duplicate") is True, "содержимое повторного шага менялось не у повтора")
                    self.assertTrue(any(reuse(st) for st in b["steps"]), "нет шага с IDEMPOTENCY_KEY_REUSED")
                else:
                    self.assertEqual(inputs(a), inputs(b))
                self.assertEqual(a["ledger_len"], b["ledger_len"])
        self.assertEqual(sorted(V2["d8_amended"]), sorted(V1["scenarios"][i]["name"] for i in AMENDED_BY_D8))
        self.assertEqual([u.get("qty") for u in V1["units"]], [u.get("qty") for u in V2["units"][:len(V1["units"])]])

    def test_original_v1_vectors_pass_on_v2_model(self):
        """Обратная совместимость: исходные векторы (3 знака) дают те же значения на модели v2; v1 не знает ролей — кассир ничего не теряет."""
        for u in V1["units"]:
            if "expect" in u:
                self.assertEqual(im.convert(u["qty"], u["from"], u["to"]), D(u["expect"]))
        for i, sc in enumerate(V1["scenarios"]):
            if i in AMENDED_BY_D8:
                continue                      # эти два исходных сценария повторяли ключ с другим содержимым: на модели v2 их заменяют исправленные версии (см. test_legacy_...)
            with self.subTest(sc["name"]):
                run_scenario(self, V1, sc)

    def test_legacy_repeat_with_different_content_is_now_rejected(self):
        """D8: исходные сценарии 4 и 13 ждали duplicate при повторе ключа с другим содержимым; модель v2 (как SQL) отвечает IDEMPOTENCY_KEY_REUSED. Идентичный повтор по-прежнему duplicate."""
        for i in sorted(AMENDED_BY_D8):
            with self.subTest(V1["scenarios"][i]["name"]):
                with self.assertRaises(im.StockError) as cm:
                    run_scenario(self, V1, V1["scenarios"][i])
                self.assertEqual(cm.exception.code, "IDEMPOTENCY_KEY_REUSED")
                run_scenario(self, V2, V2["scenarios"][i])      # исправленная версия проходит: повтор идентичен, другое содержимое отклонено

    def test_v2_adds_new_scenarios(self):
        self.assertEqual(len(V2["scenarios"]), 19 + 13 + 5 + 1)


class PrecisionD14(unittest.TestCase):
    def test_six_decimals_everywhere(self):
        self.assertEqual(im.dec("0.0000005"), D("0.000001"))
        self.assertEqual(im.dec("0.0000004"), D("0"))
        self.assertEqual(im.Warehouse({"p": {"unit": "кг", "stock": "1.2345678"}}).stock["p"], D("1.234568"))

    def test_sum_exact_then_convert_once(self):
        products = {"flour": {"unit": "кг", "stock": "1"}}
        recipes = {"a": [{"product_id": "flour", "qty": "0.3335", "unit": "г"}]}
        need, _ = im.consumption([{"dish_id": "a", "qty": 3}], recipes, products)
        self.assertEqual(need["flour"], D("0.001001"))
        per_line = 3 * im.convert("0.3335", "г", "кг")                      # округление на каждой порции дало бы другое число
        self.assertEqual(per_line, D("0.001002"))
        self.assertNotEqual(per_line, need["flour"])

    def test_mixed_units_of_one_product_are_summed_then_converted_once(self):
        products = {"x": {"unit": "кг", "stock": "5"}}
        recipes = {"a": [{"product_id": "x", "qty": "0.3335", "unit": "г"}], "b": [{"product_id": "x", "qty": "0.0001", "unit": "кг"}]}
        need, _ = im.consumption([{"dish_id": "a", "qty": 3}, {"dish_id": "b", "qty": 1}], recipes, products)
        self.assertEqual(need["x"], D("0.001101"))                            # 1.0005 г + 0.1 г = 1.1005 г = 0.0011005 кг → 0.001101

    def test_zero_consumption_creates_no_movement(self):
        w = im.Warehouse({"p": {"unit": "кг", "stock": "1"}})
        res = w.sell(1, [{"dish_id": "d", "qty": 1}], {"d": [{"product_id": "p", "qty": "0.0004", "unit": "г"}]})     # в обход проверки карты
        self.assertEqual(res["deducted"], {})
        self.assertEqual(w.ledger, [])
        self.assertTrue(w.verify())

    def test_recipe_check_blocks_what_would_round_to_zero(self):
        products = {"p": {"unit": "кг", "stock": "1"}}
        for qty, code in (("0.0004", "RECIPE_QTY_TOO_SMALL"), ("0", "INVALID_LINE"), ("-1", "INVALID_LINE")):
            with self.assertRaises(im.StockError) as cm:
                im.check_recipe([{"product_id": "p", "qty": qty, "unit": "г"}], products)
            self.assertEqual(cm.exception.code, code)
        self.assertEqual(im.check_recipe([{"product_id": "p", "qty": "0.0005", "unit": "г"}], products), {"p": D("0.000001")})
        with self.assertRaises(im.StockError):
            im.check_recipe([{"product_id": "p", "qty": "1", "unit": "г"}, {"product_id": "p", "qty": "1", "unit": "г"}], products)   # дубль продукта в карте


class RolesQ8(unittest.TestCase):
    def setUp(self):
        self.w = im.Warehouse({"meat": {"unit": "кг", "stock": "0.1", "name": "Мясо"}, "cheese": {"unit": "г", "stock": "5", "name": "Сыр"}})
        self.recipes = {"b": [{"product_id": "meat", "qty": "150", "unit": "г"}, {"product_id": "cheese", "qty": "20", "unit": "г"}]}

    def test_cashier_default_has_no_amounts(self):
        for call in (lambda: self.w.sell(1, [{"dish_id": "b", "qty": 1}], self.recipes), lambda: self.w.sell(2, [{"dish_id": "b", "qty": 1}], self.recipes, "cashier")):
            with self.assertRaises(im.StockError) as cm:
                call()
            for s in cm.exception.data["short"]:
                self.assertEqual(sorted(s), ["name", "product_id"])
            self.assertEqual([s["name"] for s in cm.exception.data["short"]], ["Сыр", "Мясо"])
            self.assertNotIn("0.1", str(cm.exception.data) + str(cm.exception))
        self.assertEqual(self.w.ledger, [])

    def test_admin_sees_amounts(self):
        with self.assertRaises(im.StockError) as cm:
            self.w.sell(1, [{"dish_id": "b", "qty": 1}], self.recipes, "admin")
        meat = next(s for s in cm.exception.data["short"] if s["product_id"] == "meat")
        self.assertEqual((meat["need"], meat["have"]), (D("0.15"), D("0.1")))

    def test_write_off_error_is_admin_function_with_amounts(self):
        with self.assertRaises(im.StockError) as cm:
            self.w.write_off("w", "meat", "5", "порча")
        self.assertEqual(sorted(cm.exception.data["short"][0]), ["have", "name", "need", "product_id"])

    def test_unknown_role_rejected(self):
        with self.assertRaises(ValueError):
            self.w.dish_status("b", self.recipes, 1, "kitchen")


class CookingMarkAndInfoD16(unittest.TestCase):
    def test_mark_is_irreversible_and_cancel_respects_it(self):
        w = im.Warehouse(V2["common"]["products"])
        w.sell(1, [{"dish_id": "burger", "qty": 1}], V2["common"]["recipes"])
        self.assertEqual(w.mark_cooking(1), {"cooking_started": True, "first": True})
        self.assertEqual(w.mark_cooking(1, "force_ready"), {"cooking_started": True, "first": False})
        res = w.cancel_order(1, False)                                     # вызывающий передал «не начато» — отметка сильнее
        self.assertEqual((res["restored"], res["manual_required"]), ({}, True))
        self.assertTrue(w.order_info(1)["manual_required"])

    def test_explicit_cooking_true_also_sets_mark(self):
        w = im.Warehouse(V2["common"]["products"])
        w.sell(2, [{"dish_id": "burger", "qty": 1}], V2["common"]["recipes"])
        w.cancel_order(2, True)
        self.assertTrue(w.orders[2]["cooking_started"])

    def test_info_for_order_without_any_stock_operations(self):
        w = im.Warehouse(V2["common"]["products"])
        self.assertEqual(w.order_info(99), {"deducted": False, "warning": None, "auto_cancelled": False, "voided": False, "manual_required": False})


class CountD17(unittest.TestCase):
    def test_result_is_actual_plus_movements_after_entry(self):
        rnd = random.Random(1725)
        recipes = V2["common"]["recipes"]
        for run in range(60):
            w = im.Warehouse(V2["common"]["products"])
            w.count_open(1)
            actual = D(rnd.randint(0, 100))
            w.count_set(1, "bun", actual, "подсчёт")
            entry_stock = w.stock["bun"]
            for n in range(rnd.randint(0, 6)):
                if rnd.random() < 0.6:
                    try:
                        w.sell(100 + n, [{"dish_id": "burger", "qty": rnd.randint(1, 8)}], recipes)
                    except im.StockError:
                        pass
                else:
                    w.confirm_receipt(200 + n, [{"product_id": "bun", "qty": str(rnd.randint(1, 20)), "unit": "шт", "unit_price": "1"}])
            moved_after = w.stock["bun"] - entry_stock
            try:
                w.count_confirm(1)
            except im.StockError as e:
                self.assertEqual(e.code, "COUNT_CONFLICT")
                self.assertEqual(w.stock["bun"], entry_stock + moved_after)             # отказ ничего не провёл
                continue
            self.assertEqual(w.stock["bun"], actual + moved_after, f"прогон {run}")
            self.assertTrue(w.verify())

    def test_rejected_one_shot_count_leaves_no_draft(self):
        w = im.Warehouse(V2["common"]["products"])
        with self.assertRaises(im.StockError):
            w.confirm_count(7, [{"product_id": "bun", "actual": "90"}])
        self.assertNotIn(7, w.counts)
        w.confirm_count(7, [{"product_id": "bun", "actual": "90", "reason": "бой"}])      # тот же номер можно использовать повторно
        self.assertEqual(w.stock["bun"], D(90))

    def test_closed_and_missing_documents(self):
        w = im.Warehouse(V2["common"]["products"])
        with self.assertRaises(im.StockError) as cm:
            w.count_set(5, "bun", 1)
        self.assertEqual(cm.exception.code, "COUNT_NOT_FOUND")
        w.count_open(5)
        w.count_set(5, "bun", 100)
        w.count_confirm(5)
        with self.assertRaises(im.StockError) as cm:
            w.count_set(5, "bun", 1)
        self.assertEqual(cm.exception.code, "COUNT_CLOSED")
        with self.assertRaises(im.StockError):
            w.count_confirm(404)


class InvariantsV2(unittest.TestCase):
    def test_random_operations_keep_ledger_equal_to_stock(self):
        rnd = random.Random(20261125)
        recipes = {"burger": V2["common"]["recipes"]["burger"], "tea": []}
        for run in range(60):
            w = im.Warehouse(V2["common"]["products"])
            for n in range(80):
                op, oid = rnd.choice(["sell", "sell", "cook", "reverse", "receipt", "count", "cset", "cconf", "ret", "loss"]), rnd.randint(1, 12)
                try:
                    if op == "sell":
                        w.sell(oid, [{"dish_id": rnd.choice(["burger", "tea"]), "qty": rnd.randint(1, 30)}], recipes, rnd.choice(["cashier", "admin"]))
                    elif op == "cook":
                        w.mark_cooking(oid, rnd.choice(["station", "force_ready"]))
                    elif op == "reverse":
                        w.cancel_order(oid, rnd.choice([None, False, True]))
                    elif op == "receipt":
                        pid = rnd.choice(list(w.products))
                        w.confirm_receipt(rnd.randint(1, 8), [{"product_id": pid, "qty": str(rnd.randint(1, 500)), "unit": w.products[pid]["unit"], "unit_price": "1"}])
                    elif op == "count":
                        w.confirm_count(rnd.randint(1, 6), [{"product_id": rnd.choice(list(w.products)), "actual": str(rnd.randint(0, 120)), "reason": "пересчёт"}])
                    elif op == "cset":
                        w.count_open(rnd.randint(10, 14))
                        w.count_set(rnd.randint(10, 14), rnd.choice(list(w.products)), str(rnd.randint(0, 120)), "пересчёт")
                    elif op == "cconf":
                        w.count_confirm(rnd.randint(10, 14))
                    elif op == "ret":
                        w.return_selected(oid, str(rnd.randint(1, 4)), [{"product_id": rnd.choice(list(w.products)), "qty": str(rnd.randint(1, 60))}], "пригодно")
                    else:
                        w.write_off(str(rnd.randint(1, 9)), rnd.choice(list(w.products)), str(rnd.randint(1, 40)), "потери")
                except im.StockError:
                    pass
                self.assertTrue(w.verify(), f"прогон {run}, шаг {n}, {op}")
                self.assertTrue(all(v >= 0 for v in w.stock.values()))

    def test_returns_and_cancels_never_exceed_sales_per_order(self):
        rnd = random.Random(7)
        recipes = {"burger": V2["common"]["recipes"]["burger"]}
        for _ in range(60):
            w = im.Warehouse(V2["common"]["products"])
            for n in range(60):
                oid, r = rnd.randint(1, 6), rnd.random()
                try:
                    if r < 0.35:
                        w.sell(oid, [{"dish_id": "burger", "qty": rnd.randint(1, 5)}], recipes)
                    elif r < 0.5:
                        w.mark_cooking(oid)
                    elif r < 0.65:
                        arg = rnd.choice([None, True, False])
                        started = bool(arg) or w.orders.get(oid, {}).get("cooking_started", False)
                        res = w.cancel_order(oid, arg)
                        if started and not res["duplicate"]:
                            self.assertEqual(res["restored"], {}, "отметка начала сильнее аргумента: автовозврата нет")
                    elif r < 0.9:
                        w.return_selected(oid, str(rnd.randint(1, 4)), [{"product_id": rnd.choice(list(w.products)), "qty": str(rnd.randint(1, 60))}], "пригодно")
                    else:
                        w.write_off(str(rnd.randint(1, 9)), rnd.choice(list(w.products)), str(rnd.randint(1, 40)), "потери")
                except im.StockError:
                    pass
            for oid in range(1, 7):
                for pid in w.products:
                    sold = -sum((m["delta"] for m in w.ledger if m["ref"] == oid and m["kind"] == "sale" and m["product_id"] == pid), D(0))
                    back = sum((m["delta"] for m in w.ledger if m["ref"] == oid and m["kind"] in ("cancel", "return") and m["product_id"] == pid), D(0))
                    self.assertLessEqual(back, sold)
                if w.orders.get(oid, {}).get("auto_cancelled"):
                    self.assertLessEqual(sum(1 for m in w.ledger if m["kind"] == "cancel" and m["ref"] == oid and m["product_id"] == "bun"), 1, "автовозврат — не более одного раза")
            self.assertTrue(w.verify())

    def test_sale_then_cancel_before_cooking_restores_exactly_for_any_quantity(self):
        for q in (1, 2, 7, 33):
            w = im.Warehouse(V2["common"]["products"])
            before = dict(w.stock)
            w.sell(1, [{"dish_id": "burger", "qty": q}], V2["common"]["recipes"])
            w.cancel_order(1)
            self.assertEqual(w.stock, before)

    def test_duplicate_sale_after_cancel_does_not_deduct_again(self):
        w = im.Warehouse(V2["common"]["products"])
        w.sell(1, [{"dish_id": "burger", "qty": 2}], V2["common"]["recipes"])
        w.cancel_order(1)
        before, n = dict(w.stock), len(w.ledger)
        self.assertTrue(w.sell(1, [{"dish_id": "burger", "qty": 2}], V2["common"]["recipes"])["duplicate"])
        self.assertEqual((dict(w.stock), len(w.ledger)), (before, n))


if __name__ == "__main__":
    unittest.main()
