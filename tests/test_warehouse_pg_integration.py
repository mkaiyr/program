"""Сквозная проверка склада: настоящий слой `db.py` против настоящих SQL-функций миграций 18–22 на ЛОКАЛЬНОЙ одноразовой базе PostgreSQL.

По умолчанию ПРОПУСКАЕТСЯ. Включение (только для одноразовой базы с именем `lab_*`: тест КОММИТИТ данные и неизменяемые складские журналы):
  BISTRO_LAB_PG="<путь к psql>|<каталог сокета>|<порт>|<пользователь>|<база>"  BISTRO_LAB_CONFIRM=throwaway
База — копия схемы с применёнными миграциями 01–16 и 18–22 (эмуляция Supabase: роли anon/authenticated, auth.uid() из request.jwt.claims).
Запрос идёт как у PostgREST: транзакция, request.jwt.claims, роль authenticated; результат и ошибки — через tests/pg_lab_client.py.
Production и Supabase не используются.

Цикл: категория → единица → товары → поставщик → накладная → проведение → рецепт → продажа → списание → аннулирование (автовозврат) → ручной возврат →
потери → инвентаризация и корректировка → история и сверка журнала; права кассира; граничные случаи.
"""

import os
import sys
import unittest
import uuid
from datetime import datetime, timedelta, timezone
from decimal import Decimal
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
sys.path.insert(0, str(Path(__file__).resolve().parent))

import db as dbm  # noqa: E402
from pg_lab_client import LabClient, LabPg  # noqa: E402

D = Decimal
CONFIG = os.environ.get("BISTRO_LAB_PG", "")
ENABLED = bool(CONFIG) and os.environ.get("BISTRO_LAB_CONFIRM") == "throwaway" and CONFIG.split("|")[-1].startswith("lab_")
ADM = "00000000-0000-4000-8000-0000000000a1"
CAS = "00000000-0000-4000-8000-0000000000c1"
KIT = "00000000-0000-4000-8000-0000000000d1"
S = {}   # состояние между шагами


def new_db(uid):
    pg = S["pg"]
    d = dbm.Database.__new__(dbm.Database)
    d.client = LabClient(pg, uid)
    return d


@unittest.skipUnless(ENABLED, "сквозная проверка на локальной одноразовой базе выключена (см. docstring)")
class WarehouseEndToEndTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        psql, sock, port, user, name = CONFIG.split("|")
        pg = S["pg"] = LabPg(psql, sock, port, user, name)
        pg.sql(f"""insert into auth.users (id, aud, role, email, encrypted_password, email_confirmed_at, created_at, updated_at, confirmation_token, recovery_token, email_change_token_new, email_change)
          values ('{ADM}','authenticated','authenticated','it-admin@bistro.local','x',now(),now(),now(),'','','',''),
                 ('{CAS}','authenticated','authenticated','it-cashier@bistro.local','x',now(),now(),now(),'','','',''),
                 ('{KIT}','authenticated','authenticated','it-kitchen@bistro.local','x',now(),now(),now(),'','','','') on conflict do nothing;
          insert into public.profiles (id, full_name, role, is_active, employee_code) values ('{ADM}','IT Админ','admin',true,'7001'),('{CAS}','IT Кассир','cashier',true,'7002'),
                 ('{KIT}','IT Повар','kitchen',true,'7003') on conflict do nothing;
          insert into public.menu_categories (name) values ('IT-тест') on conflict do nothing;
          insert into public.menu_items (name, category, price, station) values ('IT Блюдо с рецептом','IT-тест',1000,'kitchen'),('IT Блюдо без рецепта','IT-тест',500,'kitchen') on conflict do nothing;""")
        S["adm"], S["cas"], S["kit"] = new_db(ADM), new_db(CAS), new_db(KIT)
        S["dish"] = int(pg.sql("select id from public.menu_items where name='IT Блюдо с рецептом' and rejected_at is null"))
        S["plain"] = int(pg.sql("select id from public.menu_items where name='IT Блюдо без рецепта' and rejected_at is null"))

    def stock(self, pid):
        return next(p["stock"] for p in S["adm"].load_stock_products() if p["id"] == pid)

    # ---------- 1. справочники и товары ----------
    def test_01_category_unit_products(self):
        adm = S["adm"]
        S["cat"] = adm.save_stock_category(None, "IT Бакалея")
        self.assertIn("IT Бакалея", [c["name"] for c in adm.load_stock_categories()])
        with self.assertRaises(dbm.AppError) as ctx:
            adm.save_stock_category(None, "IT Бакалея")
        self.assertEqual(str(ctx.exception), dbm.RPC_ERRORS["CATEGORY_NAME_TAKEN"][1])
        # единица измерения: в приложении нет окна «Новая единица», вызов функции напрямую (админ)
        added = adm.client.rpc("admin_add_unit", {"p_code": "пачка", "p_dimension": "count", "p_to_base": 10}).execute().data
        self.assertEqual(added, {"code": "пачка"})
        self.assertIn("пачка", [u["code"] for u in adm.load_stock_units()])
        S["flour"] = adm.add_stock_product("IT Мука", "кг", S["cat"], "1", "")
        S["oil"] = adm.add_stock_product("IT Масло", "л", S["cat"], "0", "")
        with self.assertRaises(dbm.AppError) as ctx:
            adm.add_stock_product("IT Мука", "кг", S["cat"], "0", "")
        self.assertEqual(str(ctx.exception), dbm.RPC_ERRORS["PRODUCT_NAME_TAKEN"][1])
        prod = {p["id"]: p for p in adm.load_stock_products()}
        self.assertEqual((prod[S["flour"]]["stock"], prod[S["flour"]]["unit"], prod[S["flour"]]["min_stock"]), (D("0"), "кг", D("1")))
        self.assertIs(prod[S["flour"]]["active"], True)
        self.assertEqual(adm.update_stock_product(S["flour"], "IT Мука", S["cat"], "2", "заметка"), S["flour"])
        self.assertEqual({p["id"]: p for p in adm.load_stock_products()}[S["flour"]]["min_stock"], D("2"))

    # ---------- 2. поставщик и накладная ----------
    def test_02_supplier_and_receipt(self):
        adm = S["adm"]
        S["sup"] = adm.save_supplier(None, "IT Поставщик", "тест")
        self.assertIn("IT Поставщик", [s["name"] for s in adm.load_suppliers()])
        adm.save_supplier_contact(S["sup"], None, "phone", "+7 700 000 00 00", "")
        rid = uuid.uuid4()
        lines = [{"product_id": S["flour"], "qty": D("10"), "unit": "кг", "unit_price": D("400")}, {"product_id": S["oil"], "qty": D("500"), "unit": "мл", "unit_price": D("1.5")}]
        r = adm.create_receipt(rid, S["sup"], "IT-1", "", "", lines)
        S["receipt"] = r["receipt_id"]
        self.assertEqual((r["status"], r["duplicate"]), ("draft", False))
        self.assertEqual(r["total"], D("4750.00"))                                   # 10 × 400 + 500 × 1.5
        self.assertTrue(adm.create_receipt(rid, S["sup"], "IT-1", "", "", lines)["duplicate"])      # повтор с тем же ключом и содержимым
        with self.assertRaises(dbm.AppError) as ctx:                                  # тот же ключ, другое содержимое
            adm.create_receipt(rid, S["sup"], "IT-1", "", "", lines[:1])
        self.assertEqual(str(ctx.exception), dbm.RPC_ERRORS["IDEMPOTENCY_KEY_REUSED"][1])
        self.assertEqual(self.stock(S["flour"]), D("0"))                              # черновик остатки не меняет

    def test_03_confirm_receipt_increases_stock(self):
        adm = S["adm"]
        r = adm.confirm_receipt(S["receipt"])
        self.assertEqual((r["status"], r["duplicate"]), ("confirmed", False))
        self.assertEqual(self.stock(S["flour"]), D("10"))
        self.assertEqual(self.stock(S["oil"]), D("0.5"))                              # 500 мл → 0,5 л (единица хранения — литр)
        self.assertTrue(adm.confirm_receipt(S["receipt"])["duplicate"])               # повторное проведение ничего не меняет
        self.assertEqual(self.stock(S["flour"]), D("10"))
        with self.assertRaises(dbm.AppError) as ctx:                                  # проведённую накладную менять нельзя
            adm.update_receipt_draft(S["receipt"], S["sup"], "IT-1", "", "", [{"product_id": S["flour"], "qty": D("1"), "unit": "кг", "unit_price": D("1")}])
        self.assertEqual(str(ctx.exception), dbm.RPC_ERRORS["RECEIPT_NOT_DRAFT"][1])
        price = {p["id"]: p for p in adm.load_stock_products()}[S["flour"]]["purchase_price"]
        self.assertEqual(price, D("400"))                                              # закупочная цена обновилась из накладной
        mv = adm.load_stock_movements(S["flour"])
        self.assertEqual((mv[0]["kind"], mv[0]["delta"], mv[0]["balance_after"], mv[0]["ref_id"]), ("receipt", D("10"), D("10"), S["receipt"]))

    def test_04_receipt_edge_cases(self):
        adm = S["adm"]
        bad = [("отрицательное количество", {"product_id": S["flour"], "qty": D("-1"), "unit": "кг", "unit_price": D("1")}),
               ("нулевое количество", {"product_id": S["flour"], "qty": D("0"), "unit": "кг", "unit_price": D("1")}),
               ("единица другой величины", {"product_id": S["flour"], "qty": D("1"), "unit": "л", "unit_price": D("1")})]
        for name, line in bad:
            with self.subTest(name), self.assertRaises(dbm.AppError):
                adm.create_receipt(uuid.uuid4(), S["sup"], "IT-X", "", "", [line])
        raw = {"p_request_id": str(uuid.uuid4()), "p_supplier_id": S["sup"], "p_doc_number": None, "p_doc_date": None, "p_comment": None,
               "p_lines": [{"product_id": S["flour"], "qty": -1, "unit": "кг", "unit_price": 1}]}           # минуя клиентскую проверку: отказ даёт сам сервер
        with self.assertRaises(dbm.AppError) as ctx:
            adm._rpc("admin_create_receipt", raw, "Накладная не сохранена", dbm.WAREHOUSE_MISSING)
        self.assertNotRegex(str(ctx.exception), r"P000\d|22023|[A-Z_]{6,}")
        raw["p_lines"][0].update(qty=1, unit="л")
        with self.assertRaises(dbm.AppError) as ctx:
            adm._rpc("admin_create_receipt", {**raw, "p_request_id": str(uuid.uuid4())}, "Накладная не сохранена", dbm.WAREHOUSE_MISSING)
        self.assertEqual(str(ctx.exception), dbm.RPC_ERRORS["UNIT_MISMATCH"][1])

    # ---------- 3. рецепт, продажа, списание ----------
    def test_05_recipe_and_cost(self):
        adm = S["adm"]
        self.assertEqual(adm.load_recipe(S["dish"])["state"], "none")
        res = adm.set_recipe(S["dish"], [{"product_id": S["flour"], "qty": D("200"), "unit": "г"}, {"product_id": S["oil"], "qty": D("50"), "unit": "мл"}])
        self.assertEqual(res, {"item_id": S["dish"], "lines": 2})
        rec = adm.load_recipe(S["dish"])
        self.assertEqual(rec["state"], "ok")
        self.assertEqual(sorted((l["product"], l["qty"], l["unit"], l["qty_storage"], l["storage_unit"]) for l in rec["lines"]),
                         [("IT Масло", D("50"), "мл", D("0.05"), "л"), ("IT Мука", D("200"), "г", D("0.2"), "кг")])
        cost = adm.load_recipe_cost(S["dish"])
        self.assertEqual((cost["state"], cost["complete"]), ("ok", True))
        self.assertEqual(cost["cost"], D("155"))                                       # 0,2 кг × 400 + 0,05 л × 1500 (1,5 за мл = 1500 за литр)
        with self.assertRaises(dbm.AppError) as ctx:                                  # дубль товара и единицы другой величины отклоняет сервер
            adm._rpc("admin_set_recipe", {"p_item_id": S["dish"], "p_lines": [{"product_id": S["flour"], "qty": 1, "unit": "л"}]}, "x", dbm.WAREHOUSE_MISSING)
        self.assertEqual(str(ctx.exception), dbm.RPC_ERRORS["UNIT_MISMATCH"][1])

    def test_06_sale_deducts_and_old_flow_works(self):
        cas, adm = S["cas"], S["adm"]
        # блюдо без рецепта продаётся как раньше, ничего не списывает
        key = uuid.uuid4()
        r0 = cas.create_order(key, [(S["plain"], 1, D("500"))], D("550"))
        self.assertEqual((r0["subtotal"], r0["service_amount"], r0["total"]), (D("500.00"), D("50.00"), D("550.00")))   # надбавка 10%
        S["plain_order"] = r0["order_id"]
        self.assertEqual(self.stock(S["flour"]), D("10"))
        # блюдо с рецептом: 3 порции списывают 0,6 кг муки и 0,15 л масла
        r = cas.create_order(uuid.uuid4(), [(S["dish"], 3, D("1000"))], D("3300"))
        S["order"] = r["order_id"]
        self.assertEqual((r["total"], r["service_amount"], r["duplicate"]), (D("3300.00"), D("300.00"), False))
        self.assertEqual(self.stock(S["flour"]), D("9.4"))
        self.assertEqual(self.stock(S["oil"]), D("0.35"))
        mv = [m for m in adm.load_stock_movements(S["flour"]) if m["kind"] == "sale"]
        self.assertEqual((mv[0]["delta"], mv[0]["order_id"], mv[0]["actor_name"]), (D("-0.6"), S["order"], "IT Кассир"))
        info = cas.load_order_stock_info(S["order"])
        self.assertEqual((info["deducted"], info["auto_cancelled"], info["voided"], info["manual_required"]), (True, False, False, False))
        # повтор того же запроса: заказ не создаётся и не списывается второй раз
        again = cas.create_order(key, [(S["plain"], 1, D("500"))], D("550"))
        self.assertTrue(again["duplicate"])
        self.assertEqual(self.stock(S["flour"]), D("9.4"))

    def test_07_shortage_blocks_order_whole(self):
        cas, adm = S["cas"], S["adm"]
        before = (self.stock(S["flour"]), self.stock(S["oil"]), S["pg"].sql("select count(*) from public.orders"))
        with self.assertRaises(dbm.AppError) as ctx:
            cas.create_order(uuid.uuid4(), [(S["dish"], 100, D("1000"))], D("110000"))
        self.assertEqual(ctx.exception.code, "stock")
        self.assertIn("недостаточно продуктов на складе", str(ctx.exception))
        self.assertIn("IT Масло", str(ctx.exception))                                  # названия недостающих товаров
        self.assertTrue(str(ctx.exception).endswith("Заказ не сохранён."))
        after = (self.stock(S["flour"]), self.stock(S["oil"]), S["pg"].sql("select count(*) from public.orders"))
        self.assertEqual(before, after)                                                # заказ не создан, остатки целы, частичного списания нет

    # ---------- 4. отмена и возврат ----------
    def test_08_void_before_cooking_returns_everything_once(self):
        cas = S["cas"]
        res = cas.void_order(S["order"], "ошибка кассира")
        self.assertEqual((res["voided"], res["changed"]), (True, True))
        self.assertEqual(self.stock(S["flour"]), D("10"))
        self.assertEqual(self.stock(S["oil"]), D("0.5"))
        info = cas.load_order_stock_info(S["order"])
        self.assertEqual((info["deducted"], info["auto_cancelled"], info["voided"], info["manual_required"]), (True, True, True, False))
        self.assertFalse(cas.void_order(S["order"], "повтор")["changed"])              # повторное аннулирование ничего не возвращает второй раз
        self.assertEqual(self.stock(S["flour"]), D("10"))
        kinds = [m["kind"] for m in S["adm"].load_stock_movements(S["flour"])][:3]
        self.assertEqual(kinds, ["cancel", "sale", "receipt"])

    def test_09_void_after_cooking_needs_manual_return(self):
        cas, adm, pg = S["cas"], S["adm"], S["pg"]
        r = cas.create_order(uuid.uuid4(), [(S["dish"], 2, D("1000"))], D("2200"))
        oid = r["order_id"]
        self.assertEqual(self.stock(S["flour"]), D("9.6"))
        pg.sql(f"update public.order_stations set status = 'preparing' where order_id = {oid}")   # начало приготовления (как набор кухни)
        cas.void_order(oid, "гость отказался")
        info = cas.load_order_stock_info(oid)
        self.assertEqual((info["cooking_started"], info["auto_cancelled"], info["manual_required"]), (True, False, True))
        self.assertEqual(self.stock(S["flour"]), D("9.6"))                             # автовозврата нет
        # кассир вернуть продукты не может
        with self.assertRaises(dbm.AppError) as ctx:
            cas.return_stock(uuid.uuid4(), oid, S["flour"], "0,1", "не вскрыто")
        self.assertEqual(ctx.exception.code, "forbidden")
        # администратор: частичный возврат, повтор по ключу, превышение
        key = uuid.uuid4()
        self.assertEqual(adm.return_stock(key, oid, S["flour"], "0,2", "не вскрыто"), {"order_id": oid, "duplicate": False})
        self.assertEqual(self.stock(S["flour"]), D("9.8"))
        self.assertTrue(adm.return_stock(key, oid, S["flour"], "0,2", "не вскрыто")["duplicate"])
        self.assertEqual(self.stock(S["flour"]), D("9.8"))
        with self.assertRaises(dbm.AppError) as ctx:
            adm.return_stock(uuid.uuid4(), oid, S["flour"], "5", "лишнее")
        self.assertIn("Нельзя вернуть больше, чем списано", str(ctx.exception))
        with self.assertRaises(dbm.AppError) as ctx:
            adm.return_stock(key, oid, S["flour"], "0,3", "не вскрыто")                # тот же ключ, другое содержимое
        self.assertEqual(str(ctx.exception), dbm.RPC_ERRORS["IDEMPOTENCY_KEY_REUSED"][1])
        self.assertEqual(adm.return_stock(uuid.uuid4(), oid, S["flour"], "0,2", "остаток")["duplicate"], False)   # второй частичный возврат
        self.assertEqual(self.stock(S["flour"]), D("10"))

    # ---------- 5. потери, инвентаризация, корректировка ----------
    def test_10_write_off(self):
        adm = S["adm"]
        key = uuid.uuid4()
        self.assertEqual(adm.write_off_stock(key, S["flour"], "0,5", "порча"), {"duplicate": False, "written_off": D("0.5")})
        self.assertEqual(self.stock(S["flour"]), D("9.5"))
        self.assertTrue(adm.write_off_stock(key, S["flour"], "0,5", "порча")["duplicate"])      # повтор не списывает второй раз
        self.assertEqual(self.stock(S["flour"]), D("9.5"))
        with self.assertRaises(dbm.AppError) as ctx:
            adm.write_off_stock(uuid.uuid4(), S["flour"], "100", "слишком много")
        self.assertIn("недостаточно продуктов", str(ctx.exception))
        self.assertIn("Не хватает", str(ctx.exception))
        for qty in ("0", "-1"):
            with self.assertRaises(dbm.AppError):                                      # отрицательное и нулевое количество отсекает клиент
                adm.write_off_stock(uuid.uuid4(), S["flour"], qty, "причина")
        with self.assertRaises(dbm.AppError) as ctx:                                  # а если обойти клиента — сервер
            adm._rpc("stock_write_off", {"p_op_key": str(uuid.uuid4()), "p_product_id": S["flour"], "p_qty": -1, "p_reason": "причина"}, "x", dbm.WAREHOUSE_MISSING)
        self.assertEqual(str(ctx.exception), dbm.RPC_ERRORS["INVALID_LINE"][1])
        self.assertEqual(self.stock(S["flour"]), D("9.5"))

    def test_11_stock_count_and_adjust(self):
        adm = S["adm"]
        rpc = lambda n, p: adm.client.rpc(n, p).execute().data           # noqa: E731  (в приложении окон инвентаризации пока нет)
        c = rpc("admin_create_count", {"p_request_id": str(uuid.uuid4()), "p_note": "IT инвентаризация"})
        cid = c["count_id"]
        rpc("admin_set_count_line", {"p_count_id": cid, "p_product_id": S["flour"], "p_actual": 9, "p_reason": "пересчёт"})
        done = rpc("admin_confirm_count", {"p_count_id": cid})
        self.assertEqual(self.stock(S["flour"]), D("9"))
        self.assertEqual(rpc("admin_confirm_count", {"p_count_id": cid})["duplicate"], True)    # повтор не меняет остаток
        self.assertEqual(self.stock(S["flour"]), D("9"))
        self.assertEqual(done["count_id"], cid)
        key = str(uuid.uuid4())
        rpc("admin_stock_adjust", {"p_op_key": key, "p_product_id": S["flour"], "p_delta": 1, "p_reason": "корректировка"})
        rpc("admin_stock_adjust", {"p_op_key": key, "p_product_id": S["flour"], "p_delta": 1, "p_reason": "корректировка"})     # тот же ключ
        self.assertEqual(self.stock(S["flour"]), D("10"))
        with self.assertRaises(dbm.AppError):                                          # ниже нуля скорректировать нельзя
            adm._rpc("admin_stock_adjust", {"p_op_key": str(uuid.uuid4()), "p_product_id": S["flour"], "p_delta": -1000, "p_reason": "ошибка"}, "x", dbm.WAREHOUSE_MISSING)

    def test_12_history_and_ledger(self):
        adm = S["adm"]
        mv = adm.load_stock_movements(S["flour"])
        kinds = [m["kind"] for m in mv]
        for k in ("receipt", "sale", "cancel", "return", "loss", "count", "adjust"):
            self.assertIn(k, kinds)
        self.assertEqual(sum(m["delta"] for m in mv), self.stock(S["flour"]))          # журнал сходится с остатком
        self.assertEqual(mv[0]["balance_after"], self.stock(S["flour"]))
        self.assertTrue(all(m["actor_kind"] in ("user", "system") and m["reason"] for m in mv))
        self.assertEqual(adm.check_stock_ledger(), [])                                  # сверка журнала: расхождений нет

    # ---------- 6. безопасность ----------
    def test_13_cashier_and_kitchen_have_no_admin_access(self):
        cas, kit = S["cas"], S["kit"]
        calls = [lambda d: d.load_stock_products(), lambda d: d.load_suppliers(), lambda d: d.load_receipts(), lambda d: d.load_recipe(S["dish"]),
                 lambda d: d.load_stock_movements(S["flour"]), lambda d: d.check_stock_ledger(), lambda d: d.write_off_stock(uuid.uuid4(), S["flour"], "1", "причина"),
                 lambda d: d.set_recipe(S["dish"], []), lambda d: d.confirm_receipt(S["receipt"]), lambda d: d.save_stock_category(None, "Взлом")]
        for who, d in (("кассир", cas), ("кухня", kit)):
            for i, call in enumerate(calls):
                with self.subTest(who=who, call=i), self.assertRaises(dbm.AppError) as ctx:
                    call(d)
                self.assertIn(ctx.exception.code, ("forbidden", "auth"))
        self.assertEqual(self.stock(S["flour"]), D("10"))
        # кухня не получает и сведения склада по заказу (только кассир и администратор)
        with self.assertRaises(dbm.AppError):
            kit.load_order_stock_info(S["order"])
        # кассир видит только свои заказы; администратор — любой
        self.assertTrue(S["adm"].load_order_stock_info(S["order"])["deducted"])

    def test_14_injection_is_harmless(self):
        adm = S["adm"]
        evil = "x'); drop table public.stock_products; --"
        pid = adm.add_stock_product("IT " + evil, "кг", None, "0", evil)
        self.assertIn("IT " + evil, [p["name"] for p in adm.load_stock_products()])
        self.assertEqual(adm.write_off_stock(uuid.uuid4(), S["flour"], "0,001", evil)["duplicate"], False)
        self.assertEqual(len(adm.load_stock_products()), 3)                           # таблица на месте, ничего не удалено
        self.assertTrue(pid)

    def test_15_sales_history_and_reports_not_broken(self):
        pg = S["pg"]
        self.assertEqual(pg.sql("select count(*) from public.orders where id in (%s, %s)" % (S["order"], S["plain_order"])), "2")
        self.assertEqual(pg.sql("select count(*) from public.order_items where order_id = %s" % S["order"]), "1")
        self.assertEqual(pg.sql("select (voided_at is not null)::text from public.orders where id = %s" % S["order"]), "true")
        now = datetime.now(timezone.utc)
        rep = S["adm"].client.rpc("admin_report", {"p_from": (now - timedelta(days=30)).isoformat(), "p_to": (now + timedelta(days=1)).isoformat()}).execute().data
        self.assertGreaterEqual(rep["orders_count"], 1)


@unittest.skipUnless(ENABLED, "сквозная проверка на локальной одноразовой базе выключена (см. docstring)")
class WarehouseUiOnRealServerTest(unittest.TestCase):
    """Настоящие окна раздела «Склад» (Tk) на настоящем `db.py` и настоящих ответах функций; запускается после WarehouseEndToEndTest (данные нужны от него)."""

    @classmethod
    def setUpClass(cls):
        if "dish" not in S:
            raise unittest.SkipTest("нужны данные сквозного теста (запускать весь модуль)")
        from _tk import get_root
        cls.root = get_root()

    def setUp(self):
        from unittest import mock
        import ui_base
        import ui_warehouse as W
        from test_warehouse_products import SyncThread
        self.W, self.errors, self.shown = W, [], []
        self.root.report_callback_exception = lambda *a: self.errors.append(a)
        for target, attr, value in ((ui_base.threading, "Thread", SyncThread), (ui_base.messagebox, "showerror", lambda *a, **k: self.shown.append(a))):
            p = mock.patch.object(target, attr, value)
            p.start()
            self.addCleanup(p.stop)
        self.auth = mock.Mock()
        self.panel = W.WarehousePanel(self.root, S["adm"], self.auth)
        self.panel.pack(fill="both", expand=True)
        self.addCleanup(lambda: self.panel.winfo_exists() and self.panel.destroy())
        self.pump()

    def tearDown(self):
        self.assertEqual(self.errors, [])
        self.assertEqual(self.shown, [])
        self.auth.assert_not_called()

    def pump(self):
        for _ in range(4):
            self.root.update()

    def rows(self, tree):
        return [tree.item(i, "values") for i in tree.get_children()]

    def test_panel_shows_tabs_on_the_real_schema(self):
        self.assertIsNotNone(self.panel.notebook, "панель показала «склад не развёрнут»: probe_warehouse не нашёл функции или столбцы")
        self.assertEqual(S["adm"].probe_warehouse(), {"19": True, "20": True, "21": True})

    def test_products_suppliers_receipts_tabs(self):
        names = {r[0]: r for r in self.rows(self.panel.products_tab.tree)}
        self.assertIn("IT Мука", names)
        self.assertEqual(names["IT Мука"][2], "кг")
        for tab, needle in ((self.panel.suppliers_tab, "IT Поставщик"), (self.panel.receipts_tab, "IT-1")):
            self.panel.notebook.select(tab)
            self.pump()
            self.assertTrue(any(needle in " ".join(map(str, r)) for r in self.rows(tab.tree)), f"{needle} не показан")

    def test_recipes_tab_shows_recipe_and_cost_from_the_server(self):
        tab = self.panel.recipes_tab
        self.panel.notebook.select(tab)
        self.pump()
        self.assertIn("IT Блюдо с рецептом", [r[1] for r in self.rows(tab.tree)])
        tab.tree.selection_set(str(S["dish"]))
        self.pump()
        lines = self.rows(tab.lines_tree)
        self.assertEqual(sorted(l[0] for l in lines), ["IT Масло", "IT Мука"])
        self.assertIn("155", tab.cost_label["text"])

    def test_movements_tab_labels_all_kinds_from_real_history(self):
        tab = self.panel.movements_tab
        self.panel.notebook.select(tab)
        self.pump()
        tab.product_box.set("IT Мука (кг)")
        tab._selection_changed()
        self.pump()
        kinds = {r[1] for r in self.rows(tab.tree)}
        for kind in ("receipt", "sale", "cancel", "return", "loss", "count", "adjust"):
            self.assertIn(self.W.KIND_LABELS[kind], kinds)
        real = next(p["stock"] for p in S["adm"].load_stock_products() if p["id"] == S["flour"])
        self.assertEqual(tab.stock_label["text"], f"Остаток: {dbm.fmt_decimal(real)} кг.")           # остаток на экране — как у сервера (9.999 после списания в test_14)
        tab.ledger()
        self.pump()
        self.assertIn("расхождений между журналом и остатками нет", tab.status["text"])


if __name__ == "__main__":
    unittest.main()
