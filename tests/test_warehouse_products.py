"""Этап B раздела «Склад» (docs/WAREHOUSE_UI_IMPLEMENTATION_PLAN.md, раздел 16): вкладка «Товары и остатки», цена и история цен, категории.

Запуск из папки проекта:  python3.12 -m unittest discover -s tests -p "test_warehouse_products.py" -v
Без подключения к Supabase и к любой базе: у Database подменён клиент (MagicMock), ошибки сервера — настоящие postgrest.exceptions.APIError,
вкладка получает заглушку базы, диалоги заменены записывающей заглушкой. Группа «сверка с SQL» только читает файлы миграций 19 и 20 и
сравнивает их с тем, что отправляет db.py. Поведение складских функций на PostgreSQL проверяют SQL-тесты в sql/tests/.
"""

import re
import sys
import unittest
from decimal import Decimal
from pathlib import Path
from types import SimpleNamespace
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

import httpx  # noqa: E402
from postgrest.exceptions import APIError  # noqa: E402

import db as dbm  # noqa: E402
import ui_base  # noqa: E402
import ui_warehouse as W  # noqa: E402
from _tk import get_root  # noqa: E402

D = Decimal
SQL19 = (ROOT / "sql" / "19_stock_core.sql").read_text(encoding="utf-8")
SQL20 = (ROOT / "sql" / "20_stock_receipts.sql").read_text(encoding="utf-8")


def api_error(message, code="P0001", details=""):
    return APIError({"message": message, "code": code, "details": details, "hint": ""})


class Rpc:
    """Клиент Supabase: имя RPC -> данные или исключение; все вызовы записываются в calls."""

    def __init__(self, answers=None):
        self.answers = answers or {}
        self.calls = []
        self.client = mock.MagicMock()
        self.client.rpc.side_effect = self._rpc

    def _rpc(self, name, params):
        self.calls.append((name, params))
        answer = self.answers.get(name)
        execute = mock.Mock()
        if isinstance(answer, Exception):
            execute.side_effect = answer
        else:
            execute.return_value = SimpleNamespace(data=answer)
        return SimpleNamespace(execute=execute)


def make_db(answers=None):
    rpc = Rpc(answers)
    db = dbm.Database.__new__(dbm.Database)
    db.client = rpc.client
    return db, rpc


def raw_product(**fields):
    row = {"id": 1, "name": "Мука", "category_id": None, "category": None, "unit": "кг", "purchase_price": None, "min_stock": 0, "stock": 0,
           "active": True, "low": False, "catalog_ingredient_id": None, "note": ""}
    row.update(fields)
    return row


def product(**fields):
    """Строка товара после db.load_stock_products (числа — Decimal)."""
    row = raw_product(**fields)
    for key in ("min_stock", "stock"):
        row[key] = D(str(row[key]))
    row["purchase_price"] = None if row["purchase_price"] is None else D(str(row["purchase_price"]))
    row["note"] = row["note"] or ""
    return row


def func_text(sql, name):
    match = re.search(r"create function public\.%s\(.*?\n\$\$;" % re.escape(name), sql, re.S)
    assert match, name
    return match.group(0)


def sql_params(sql, name):
    """Параметры функции из сигнатуры: (все имена, обязательные — без default)."""
    signature = re.search(r"create function public\.%s\((.*?)\)\s*returns" % re.escape(name), sql, re.S).group(1)
    names, required = [], []
    for part in [p.strip() for p in signature.split(",") if p.strip()]:
        pname = part.split()[0]
        names.append(pname)
        if " default " not in part:
            required.append(pname)
    return set(names), set(required)


# ============================================================ Группа 1. Слой БД
class DatabaseLayerTest(unittest.TestCase):
    def test_load_stock_products_params_and_decimals(self):
        db, rpc = make_db({"stock_products_list": [raw_product(id=7, name="Сыр", unit="г", stock=1250.5, min_stock=100, purchase_price=0.08, note=None,
                                                                 category_id=3, category="Молочка", low=False)]})
        rows = db.load_stock_products()
        self.assertEqual(rpc.calls, [("stock_products_list", {"p_only_low": False})])
        row = rows[0]
        self.assertEqual((row["stock"], row["min_stock"], row["purchase_price"]), (D("1250.5"), D("100"), D("0.08")))
        self.assertTrue(all(isinstance(row[k], D) for k in ("stock", "min_stock", "purchase_price")))
        self.assertEqual(row["note"], "")

    def test_empty_price_stays_none(self):
        db, _ = make_db({"stock_products_list": [raw_product()]})
        self.assertIsNone(db.load_stock_products()[0]["purchase_price"])

    def test_small_float_values_become_exact_decimals(self):
        db, _ = make_db({"stock_products_list": [raw_product(stock=1e-06, min_stock=8e-05, purchase_price=0.00000001)]})
        row = db.load_stock_products()[0]
        self.assertEqual((row["stock"], row["min_stock"], row["purchase_price"]), (D("0.000001"), D("0.00008"), D("0.00000001")))

    def test_units_and_categories_params(self):
        db, rpc = make_db({"admin_list_units": [{"code": "кг", "dimension": "mass", "to_base": 1000}],
                           "admin_list_stock_categories": [{"id": 1, "name": "Молочка", "sort": 0, "active": True, "products": 2}]})
        self.assertEqual(db.load_stock_units()[0]["code"], "кг")
        self.assertEqual(db.load_stock_categories()[0]["products"], 2)
        self.assertEqual(rpc.calls, [("admin_list_units", {}), ("admin_list_stock_categories", {})])

    def test_unexpected_answer_shapes_are_rejected(self):
        bad = {
            "stock_products_list": [{"not": "a list"}, [{"id": "1"}], [raw_product(low="нет")], [raw_product(stock="5")],
                                    [raw_product(stock=True)], [raw_product(active=None)], [raw_product(name=None)], [None]],
            "admin_list_units": [{"a": 1}, [{"code": ""}], [{"code": "кг"}]],
            "admin_list_stock_categories": [{"a": 1}, [{"id": 1}], [{"id": 1, "name": "A", "active": True, "products": "2"}]],
            "stock_price_history_list": [{"a": 1}, [{"id": 1}], [{"id": 1, "source": "manual", "price": "5", "set_at": "x"}]],
        }
        methods = {"stock_products_list": lambda d: d.load_stock_products(), "admin_list_units": lambda d: d.load_stock_units(),
                   "admin_list_stock_categories": lambda d: d.load_stock_categories(), "stock_price_history_list": lambda d: d.load_price_history(1)}
        for name, variants in bad.items():
            for answer in variants:
                with self.subTest(name=name, answer=answer):
                    db, _ = make_db({name: answer})
                    with self.assertRaises(dbm.AppError) as ctx:
                        methods[name](db)
                    self.assertIn("неожиданный ответ", str(ctx.exception))

    def test_every_method_reports_a_missing_warehouse_with_the_common_text(self):
        calls = {
            "admin_list_units": lambda d: d.load_stock_units(),
            "admin_list_stock_categories": lambda d: d.load_stock_categories(),
            "stock_products_list": lambda d: d.load_stock_products(),
            "admin_save_stock_product": lambda d: d.add_stock_product("Мука", "кг", None, "", ""),
            "admin_set_purchase_price": lambda d: d.set_purchase_price(1, "5", "первая цена"),
            "stock_price_history_list": lambda d: d.load_price_history(1),
            "admin_save_stock_category": lambda d: d.save_stock_category(None, "Молочка"),
        }
        for name, call in calls.items():
            with self.subTest(name):
                db, _ = make_db({name: api_error("нет функции", "PGRST202")})
                with self.assertRaises(dbm.AppError) as ctx:
                    call(db)
                self.assertEqual(str(ctx.exception), dbm.WAREHOUSE_MISSING)

    def test_no_connection_is_a_network_error_for_every_method(self):
        calls = [lambda d: d.load_stock_units(), lambda d: d.load_stock_categories(), lambda d: d.load_stock_products(),
                 lambda d: d.add_stock_product("Мука", "кг", None, "", ""), lambda d: d.update_stock_product(1, "Мука", None, "", ""),
                 lambda d: d.set_stock_product_active(1, False), lambda d: d.set_purchase_price(1, "5", "первая цена"),
                 lambda d: d.load_price_history(1), lambda d: d.save_stock_category(None, "Молочка")]
        for i, call in enumerate(calls):
            with self.subTest(i):
                db = dbm.Database.__new__(dbm.Database)
                db.client = mock.MagicMock()
                db.client.rpc.return_value.execute.side_effect = httpx.ConnectError("нет сети")
                with self.assertRaises(dbm.AppError) as ctx:
                    call(db)
                self.assertEqual(ctx.exception.code, "network")

    def test_server_errors_use_plain_texts_without_codes(self):
        cases = {"PRODUCT_NAME_TAKEN": "Товар с таким названием уже есть.", "UNIT_LOCKED": None, "CATEGORY_NAME_TAKEN": "Категория склада с таким названием уже есть.",
                 "REASON_REQUIRED": "Причина — от 3 до 300 символов.", "PRODUCT_NOT_FOUND": "Товар не найден. Обновите список.",
                 "CATEGORY_NOT_FOUND": "Категория не найдена. Обновите список."}
        for message, text in cases.items():
            with self.subTest(message):
                db, _ = make_db({"admin_save_stock_product": api_error(message, "P0001")})
                with self.assertRaises(dbm.AppError) as ctx:
                    db.add_stock_product("Мука", "кг", None, "", "")
                self.assertNotRegex(str(ctx.exception), r"P0001|23505|[A-Z_]{6,}")
                if text:
                    self.assertEqual(str(ctx.exception), text)

    def test_save_stock_product_rejects_unknown_fields_and_bad_answers(self):
        db, _ = make_db({"admin_save_stock_product": {"product_id": 5}})
        with self.assertRaises(ValueError):
            db.save_stock_product(None, {"name": "Мука", "stock": 5})
        with self.assertRaises(ValueError):
            db.save_stock_product(None, {"purchase_price": 1})
        self.assertEqual(db.save_stock_product(None, {"name": "Мука"}), 5)
        for answer in (None, [], {"product_id": "5"}, {"id": 5}, {"product_id": True}):
            db, _ = make_db({"admin_save_stock_product": answer})
            with self.assertRaises(dbm.AppError):
                db.save_stock_product(None, {"name": "Мука"})


# ============================================================ Группа 2. Начальный остаток и состав запросов
class ProductPayloadTest(unittest.TestCase):
    def payload(self, rpc):
        name, params = rpc.calls[-1]
        self.assertEqual(name, "admin_save_stock_product")
        return params

    def test_create_sends_exactly_the_planned_keys_without_stock_or_price(self):
        db, rpc = make_db({"admin_save_stock_product": {"product_id": 9}})
        self.assertEqual(db.add_stock_product("  Мука  ", "кг", 3, "2,5", " для хлеба "), 9)
        params = self.payload(rpc)
        self.assertEqual(set(params), {"p_id", "p_data"})
        self.assertIsNone(params["p_id"])
        self.assertEqual(params["p_data"], {"name": "Мука", "unit": "кг", "category_id": 3, "min_stock": 2.5, "note": "для хлеба"})
        for forbidden in ("stock", "purchase_price", "active", "catalog_ingredient_id"):
            self.assertNotIn(forbidden, params["p_data"])

    def test_create_without_category_sends_null(self):
        db, rpc = make_db({"admin_save_stock_product": {"product_id": 9}})
        db.add_stock_product("Мука", "кг", None, "", "")
        data = self.payload(rpc)["p_data"]
        self.assertIn("category_id", data)
        self.assertIsNone(data["category_id"])

    def test_empty_minimum_is_zero(self):
        db, rpc = make_db({"admin_save_stock_product": {"product_id": 9}})
        db.add_stock_product("Мука", "кг", None, "", "")
        data = self.payload(rpc)["p_data"]
        self.assertEqual(data["min_stock"], 0)
        self.assertIs(type(data["min_stock"]), int)
        db.update_stock_product(9, "Мука", None, "  ", "")
        self.assertEqual(self.payload(rpc)["p_data"]["min_stock"], 0)

    def test_update_sends_four_fields_without_unit_active_or_catalog_link(self):
        db, rpc = make_db({"admin_save_stock_product": {"product_id": 4}})
        db.update_stock_product(4, "Мука в/с", None, "10", "")
        params = self.payload(rpc)
        self.assertEqual(params["p_id"], 4)
        self.assertEqual(params["p_data"], {"name": "Мука в/с", "category_id": None, "min_stock": 10, "note": ""})
        for forbidden in ("unit", "active", "catalog_ingredient_id", "stock", "purchase_price"):
            self.assertNotIn(forbidden, params["p_data"])

    def test_activity_is_a_separate_request_with_only_active(self):
        db, rpc = make_db({"admin_save_stock_product": {"product_id": 4}})
        db.set_stock_product_active(4, False)
        self.assertEqual(self.payload(rpc), {"p_id": 4, "p_data": {"active": False}})
        db.set_stock_product_active(4, True)
        self.assertEqual(self.payload(rpc)["p_data"], {"active": True})

    def test_input_is_checked_before_any_request(self):
        db, rpc = make_db({"admin_save_stock_product": {"product_id": 1}})
        bad = [("", "кг", "0", ""), ("   ", "кг", "0", ""), ("а" * 101, "кг", "0", ""), ("Мука", "", "0", ""), ("Мука", "кг", "-1", ""),
               ("Мука", "кг", "1,1234567", ""), ("Мука", "кг", "abc", ""), ("Мука", "кг", "1000000000", ""), ("Мука", "кг", "0", "я" * 301)]
        for name, unit, minimum, note in bad:
            with self.subTest(name=name[:5], unit=unit, minimum=minimum, note=note[:3]), self.assertRaises(dbm.AppError):
                db.add_stock_product(name, unit, None, minimum, note)
        self.assertEqual(rpc.calls, [])

    def test_no_method_changes_the_stock(self):
        for name in ("set_stock", "adjust_stock", "set_stock_balance", "update_stock", "stock_adjust"):
            self.assertFalse(hasattr(dbm.Database, name), name)
        source = (ROOT / "db.py").read_text(encoding="utf-8")
        for rpc in ("admin_stock_adjust",):    # потери (stock_write_off) — этап E, возврат (stock_return_selected) — этап F
            self.assertNotIn(f'"{rpc}"', source)


class JsonNumberTest(unittest.TestCase):
    def test_round_trip_without_float_tails(self):
        for text in ("0", "2", "2.5", "0.3", "0.000001", "999999999.999999", "123456.789012", "1000"):
            value = D(text)
            number = dbm.json_number(value)
            self.assertEqual(D(repr(number)), value)
        self.assertIs(type(dbm.json_number(D("5.000000"))), int)
        self.assertEqual(repr(dbm.json_number(D("0.3"))), "0.3")

    def test_too_precise_value_is_refused(self):
        with self.assertRaises(dbm.AppError):
            dbm.json_number(D("0.1234567890123456789"))

    def test_decimal_is_not_serialisable_so_numbers_are_plain(self):
        import json
        json.dumps({"min_stock": dbm.json_number(D("2.5"))})


# ============================================================ Группа 3. Категории
class FakeDialog:
    """Записывающая замена FormDialog: ничего не рисует, хранит поля и обработчик."""

    created = []

    def __init__(self, master, title, fields, on_submit, ok_text="ОК", hint="", ok_style="Primary.TButton"):
        self.master, self.title, self.fields, self.on_submit, self.ok_text, self.hint = master, title, fields, on_submit, ok_text, hint
        FakeDialog.created.append(self)

    @property
    def keys(self):
        return [f[0] for f in self.fields]

    @property
    def labels(self):
        return {f[0]: f[1] for f in self.fields}

    @property
    def defaults(self):
        return {f[0]: f[2] for f in self.fields}

    def choices(self, key):
        return next(f[4] for f in self.fields if f[0] == key)


class SyncThread:
    def __init__(self, target=None, args=(), daemon=None, **_kwargs):
        self.target, self.args = target, args

    def start(self):
        self.target(*self.args)


class HeldThread(SyncThread):
    started = []

    def start(self):
        HeldThread.started.append(lambda: self.target(*self.args))


def all_texts(widget):
    found = []
    for child in widget.winfo_children():
        try:
            value = child.cget("text")
        except Exception:  # noqa: BLE001
            value = ""
        if value:
            found.append(str(value))
        found.extend(all_texts(child))
    return found


class UiCase(unittest.TestCase):
    """Общая подготовка: корень Tk, заглушка базы, синхронные запросы, диалоги и окна сообщений заменены."""

    @classmethod
    def setUpClass(cls):
        cls.root = get_root()

    def setUp(self):
        self.auth = mock.Mock()
        self.db = mock.Mock()
        self.db.load_stock_products.return_value = []
        self.db.load_stock_units.return_value = [{"code": c, "dimension": "mass", "to_base": 1} for c in ("кг", "г", "л", "мл", "шт.")]
        self.db.load_stock_categories.return_value = []
        self.errors = []
        self.root.report_callback_exception = lambda *a: self.errors.append(a)
        for target, attr, value in ((ui_base.threading, "Thread", SyncThread), (W, "FormDialog", FakeDialog)):
            patcher = mock.patch.object(target, attr, value)
            patcher.start()
            self.addCleanup(patcher.stop)
        self.showerror = self._patch(ui_base.messagebox, "showerror")
        self.askyesno = self._patch(W.messagebox, "askyesno", return_value=True)
        FakeDialog.created.clear()
        HeldThread.started.clear()

    def _patch(self, target, attr, **kwargs):
        patcher = mock.patch.object(target, attr, **kwargs)
        mocked = patcher.start()
        self.addCleanup(patcher.stop)
        return mocked

    def tearDown(self):
        self.assertEqual(self.errors, [])

    def make_tab(self, products=(), categories=None):
        self.db.load_stock_products.return_value = list(products)
        if categories is not None:
            self.db.load_stock_categories.return_value = categories
        tab = W.ProductsTab(self.root, self.db, self.auth)
        tab.pack(fill="both", expand=True)
        self.addCleanup(lambda: tab.winfo_exists() and tab.destroy())
        self.root.update()
        return tab

    def select(self, tab, product_id):
        tab.tree.selection_set(str(product_id))
        self.root.update()

    def rows(self, tab):
        return [tab.tree.item(i, "values") for i in tab.tree.get_children()]


class CategoriesDbTest(unittest.TestCase):
    def test_create_and_rename_send_only_the_name(self):
        db, rpc = make_db({"admin_save_stock_category": {"category_id": 3}})
        self.assertEqual(db.save_stock_category(None, "  Молочка "), 3)
        self.assertEqual(rpc.calls[-1], ("admin_save_stock_category", {"p_id": None, "p_data": {"name": "Молочка"}}))
        db.save_stock_category(3, "Молочные продукты")
        self.assertEqual(rpc.calls[-1], ("admin_save_stock_category", {"p_id": 3, "p_data": {"name": "Молочные продукты"}}))
        for call in rpc.calls:
            self.assertEqual(set(call[1]["p_data"]), {"name"})
            self.assertNotIn("active", call[1]["p_data"])
            self.assertNotIn("sort", call[1]["p_data"])

    def test_name_is_checked_before_the_request(self):
        db, rpc = make_db({"admin_save_stock_category": {"category_id": 3}})
        for name in ("", "   ", "я" * 51):
            with self.subTest(name=name[:4]), self.assertRaises(dbm.AppError):
                db.save_stock_category(None, name)
        self.assertEqual(rpc.calls, [])
        db.save_stock_category(None, "я" * 50)
        self.assertEqual(len(rpc.calls), 1)

    def test_duplicate_name_shows_the_server_text(self):
        db, _ = make_db({"admin_save_stock_category": api_error("CATEGORY_NAME_TAKEN", "23505")})
        with self.assertRaises(dbm.AppError) as ctx:
            db.save_stock_category(None, "Молочка")
        self.assertEqual(str(ctx.exception), "Категория склада с таким названием уже есть.")

    def test_bad_answer_is_rejected(self):
        for answer in (None, {"id": 3}, {"category_id": "3"}, []):
            db, _ = make_db({"admin_save_stock_category": answer})
            with self.assertRaises(dbm.AppError):
                db.save_stock_category(None, "Молочка")

    def test_there_is_no_way_to_delete_a_category_or_add_a_unit(self):
        for name in ("delete_stock_category", "remove_stock_category", "add_stock_unit", "save_stock_unit"):
            self.assertFalse(hasattr(dbm.Database, name), name)
        for path in ("db.py", "ui_warehouse.py"):
            source = (ROOT / path).read_text(encoding="utf-8")
            for needle in ("admin_add_unit", "delete_stock_category", "admin_delete_stock_category"):
                self.assertNotIn(needle, source, f"{path}: {needle}")


class CategoriesPanelTest(UiCase):
    def make_panel(self, categories, on_changed=None):
        self.db.load_stock_categories.return_value = categories
        panel = W.CategoriesPanel(self.root, self.db, self.auth, categories, on_changed=on_changed)
        panel.pack(fill="both", expand=True)
        self.addCleanup(lambda: panel.winfo_exists() and panel.destroy())
        self.root.update()
        return panel

    def test_count_column_comes_from_the_answer_only(self):
        with_counts = [{"id": 1, "name": "Молочка", "sort": 0, "active": True, "products": 2},
                       {"id": 2, "name": "Крупы", "sort": 0, "active": True, "products": 0}]
        panel = self.make_panel(with_counts)
        self.assertEqual(tuple(panel.tree["displaycolumns"]), ("name", "products"))
        self.assertEqual([panel.tree.item(i, "values") for i in panel.tree.get_children()], [("Молочка", "2"), ("Крупы", "0")])      # Tk возвращает значения ячеек строками
        panel.destroy()
        without = [{"id": 1, "name": "Молочка", "sort": 0, "active": True}]
        panel = self.make_panel(without)
        self.assertEqual(tuple(panel.tree["displaycolumns"]), ("name",))
        partial = [{"id": 1, "name": "A", "sort": 0, "active": True, "products": 1}, {"id": 2, "name": "B", "sort": 0, "active": True}]
        panel.destroy()
        panel = self.make_panel(partial)
        self.assertEqual(tuple(panel.tree["displaycolumns"]), ("name",))

    def test_count_is_not_calculated_from_the_products_list(self):
        # в ответе нет поля products — колонки нет, число по списку товаров не считается
        panel = self.make_panel([{"id": 1, "name": "Молочка", "sort": 0, "active": True}])
        self.assertEqual(tuple(panel.tree["displaycolumns"]), ("name",))
        part = (ROOT / "ui_warehouse.py").read_text(encoding="utf-8").split("class CategoriesPanel")[1].split("def contacts_text")[0]
        self.assertNotIn("load_stock_products", part)
        self.assertNotIn("self.products", part)
        self.assertNotIn("count(", part)

    def test_create_and_rename_flow_refreshes_and_notifies(self):
        changed = mock.Mock()
        cats = [{"id": 1, "name": "Молочка", "sort": 0, "active": True, "products": 1}]
        panel = self.make_panel(cats, on_changed=changed)
        self.db.save_stock_category.return_value = 2
        panel.create()
        dialog = FakeDialog.created[-1]
        self.assertEqual(dialog.keys, ["name"])
        self.assertIn("Введите название", dialog.on_submit({"name": "  "}))
        self.assertIn("не длиннее 50", dialog.on_submit({"name": "я" * 51}))
        self.db.save_stock_category.assert_not_called()
        self.db.load_stock_categories.return_value = cats + [{"id": 2, "name": "Крупы", "sort": 0, "active": True, "products": 0}]
        self.assertIsNone(dialog.on_submit({"name": "Крупы"}))
        self.root.update()
        self.db.save_stock_category.assert_called_once_with(None, "Крупы")
        self.assertEqual(len(panel.tree.get_children()), 2)
        changed.assert_called_once_with()
        self.assertIn("Крупы", panel.status["text"])
        panel.tree.selection_set("1")
        self.root.update()
        panel.rename()
        dialog = FakeDialog.created[-1]
        self.assertEqual(dialog.defaults["name"], "Молочка")
        self.assertIsNone(dialog.on_submit({"name": "Молочные продукты"}))
        self.root.update()
        self.db.save_stock_category.assert_called_with(1, "Молочные продукты")
        self.assertEqual(changed.call_count, 2)

    def test_there_is_nothing_to_delete_in_the_window(self):
        panel = self.make_panel([{"id": 1, "name": "Молочка", "sort": 0, "active": True, "products": 1}])
        texts = " ".join(all_texts(panel)).lower()
        self.assertNotIn("удал", texts)
        self.assertEqual(sorted(t for t in all_texts(panel) if t in ("＋ Новая категория", "Переименовать")), ["Переименовать", "＋ Новая категория"])
        window_source = (ROOT / "ui_warehouse.py").read_text(encoding="utf-8").split("class CategoriesPanel")[1].split("def contacts_text")[0].lower()
        self.assertNotIn("удал", window_source.replace("удаления и отключения", ""))

    def test_server_refusal_is_shown_and_no_refresh_happens(self):
        changed = mock.Mock()
        panel = self.make_panel([], on_changed=changed)
        self.db.save_stock_category.side_effect = dbm.AppError("Категория склада с таким названием уже есть.", "invalid")
        panel.create()
        FakeDialog.created[-1].on_submit({"name": "Крупы"})
        self.root.update()
        self.assertEqual(panel.status["text"], "Категория склада с таким названием уже есть.")
        changed.assert_not_called()
        self.assertEqual(panel.empty_label["text"], "Категорий пока нет. Добавьте первую.")

    def test_products_tab_opens_the_window_and_reloads_after_a_change(self):
        tab = self.make_tab(categories=[{"id": 1, "name": "Молочка", "sort": 0, "active": True, "products": 0}])
        self.assertEqual(tab.category_box["values"], (W.ALL_CATEGORIES, W.NO_CATEGORY_FILTER, "Молочка"))
        tab.open_categories()
        window = tab.categories_window
        self.assertTrue(window.winfo_exists())
        self.db.save_stock_category.return_value = 2
        self.db.load_stock_categories.return_value = [{"id": 1, "name": "Молочка", "sort": 0, "active": True, "products": 0},
                                                      {"id": 2, "name": "Крупы", "sort": 0, "active": True, "products": 0}]
        window.panel.create()
        FakeDialog.created[-1].on_submit({"name": "Крупы"})
        self.root.update()
        self.assertEqual(tab.category_box["values"], (W.ALL_CATEGORIES, W.NO_CATEGORY_FILTER, "Молочка", "Крупы"))
        tab.destroy()
        self.assertFalse(window.winfo_exists())


# ============================================================ Группа 4. История цен
class PriceHistoryTest(UiCase):
    def history_rows(self, n=3):
        rows = [{"id": 100 - i, "price": D("80") if i % 2 == 0 else D("79.5"), "source": "receipt", "receipt_id": 10 + i, "reason": None,
                 "set_at": "2026-12-01T10:00:00+00:00", "set_by_name": "Админ"} for i in range(n)]
        return rows

    def test_db_call_params(self):
        db, rpc = make_db({"stock_price_history_list": []})
        self.assertEqual(db.load_price_history(5), [])
        self.assertEqual(rpc.calls, [("stock_price_history_list", {"p_product_id": 5, "p_limit": 200})])
        self.assertEqual(dbm.PRICE_HISTORY_LIMIT, 200)

    def test_db_converts_prices_and_keeps_the_empty_one(self):
        db, _ = make_db({"stock_price_history_list": [
            {"id": 3, "price": 80, "source": "manual", "receipt_id": None, "reason": "первая цена", "set_at": "2026-12-01T10:00:00+00:00", "set_by_name": None},
            {"id": 2, "price": None, "source": "receipt_cancel", "receipt_id": 7, "reason": None, "set_at": "2026-11-30T10:00:00+00:00", "set_by_name": "А"}]})
        rows = db.load_price_history(1)
        self.assertEqual([r["price"] for r in rows], [D("80"), None])

    def open_window(self, rows):
        tab = self.make_tab([product(id=1, name="Мука")])
        self.select(tab, 1)
        self.db.load_price_history.return_value = rows
        tab.history()
        self.root.update()
        self.assertIsNotNone(tab.history_window)
        self.addCleanup(lambda: tab.history_window.winfo_exists() and tab.history_window.destroy())
        return tab, tab.history_window

    def test_window_shows_rows_in_server_order_with_labels(self):
        rows = [{"id": 5, "price": D("80.00000000"), "source": "receipt", "receipt_id": 12, "reason": None, "set_at": "2026-12-03T10:00:00+00:00", "set_by_name": "Админ"},
                {"id": 4, "price": D("85"), "source": "manual", "receipt_id": None, "reason": "ручная цена", "set_at": "2026-12-02T10:00:00+00:00", "set_by_name": None},
                {"id": 3, "price": None, "source": "receipt_cancel", "receipt_id": 12, "reason": None, "set_at": "2026-12-01T10:00:00+00:00", "set_by_name": "Админ"}]
        tab, window = self.open_window(rows)
        self.db.load_price_history.assert_called_once_with(1)
        shown = [window.tree.item(i, "values") for i in window.tree.get_children()]
        self.assertEqual([v[1] for v in shown], ["80", "85", "—"])
        self.assertEqual([v[2] for v in shown], ["Поступление №12", "Вручную", "Отмена поступления №12"])
        self.assertEqual(list(window.tree.get_children()), ["5", "4", "3"])
        self.assertEqual(shown[1][3], "ручная цена")

    def test_empty_history_has_its_own_text(self):
        _tab, window = self.open_window([])
        self.assertEqual(window.empty_label["text"], "Истории цен пока нет.")
        self.assertEqual(window.limit_label["text"], "")

    def test_limit_note_only_for_exactly_the_limit(self):
        _tab, window = self.open_window(self.history_rows(200))
        self.assertEqual(window.limit_label["text"], "Показаны последние 200 записей")
        _tab, window = self.open_window(self.history_rows(199))
        self.assertEqual(window.limit_label["text"], "")

    def test_window_only_reads(self):
        tab, window = self.open_window(self.history_rows())
        called = [c[0] for c in self.db.mock_calls if c[0].startswith(("save_", "add_", "update_", "set_"))]
        self.assertEqual(called, [])
        buttons = [t for t in all_texts(window) if t == "Закрыть"]
        self.assertEqual(buttons, ["Закрыть"])
        self.assertNotIn("stock_product_history", str(self.db.mock_calls))      # вкладка товаров историю движений не запрашивает (это вкладка «Движения»)
        self.assertNotIn("load_stock_movements", str(self.db.mock_calls))

    def test_history_error_is_shown_without_a_window(self):
        tab = self.make_tab([product(id=1)])
        self.select(tab, 1)
        self.db.load_price_history.side_effect = dbm.AppError("Не удалось загрузить историю цен. Код ошибки: 500.")
        tab.history()
        self.root.update()
        self.assertIsNone(tab.history_window)
        self.assertIn("Не удалось загрузить историю цен", tab.status["text"])


# ============================================================ Группа 5. Ограничение 300 строк
class LimitTest(UiCase):
    def many(self, n, **fields):
        return [product(id=i, name=f"Товар {i:04d}", **fields) for i in range(1, n + 1)]

    def test_450_products_show_300_rows_and_the_note(self):
        tab = self.make_tab(self.many(450))
        self.assertEqual(len(tab.tree.get_children()), 300)
        self.assertEqual(tab.limit_label["text"], "Показаны первые 300 из 450 — уточните поиск")
        self.assertEqual(W.PRODUCT_LIMIT, 300)

    def test_exact_limit_and_below_have_no_note(self):
        for n in (300, 299, 1, 0):
            with self.subTest(n=n):
                tab = self.make_tab(self.many(n))
                self.assertEqual(len(tab.tree.get_children()), n)
                self.assertEqual(tab.limit_label["text"], "")
                tab.destroy()

    def test_301_products(self):
        tab = self.make_tab(self.many(301))
        self.assertEqual(tab.limit_label["text"], "Показаны первые 300 из 301 — уточните поиск")

    def test_search_and_filters_apply_before_the_limit(self):
        rows = self.many(450)
        for i in range(350):
            rows[i]["name"] = f"Сыр {i:04d}"
        for row in rows[:120]:
            row["low"] = True
        tab = self.make_tab(rows)
        tab.search_var.set("сыр")
        self.root.update()
        self.assertEqual(len(tab.tree.get_children()), 300)
        self.assertEqual(tab.limit_label["text"], "Показаны первые 300 из 350 — уточните поиск")
        tab.search_var.set("")
        tab.low_var.set(True)
        tab._render()
        self.assertEqual(len(tab.tree.get_children()), 120)
        self.assertEqual(tab.limit_label["text"], "")

    def test_server_order_is_kept(self):
        rows = [product(id=1, name="Яблоки"), product(id=2, name="Арбуз"), product(id=3, name="Мука")]
        tab = self.make_tab(rows)
        self.assertEqual(list(tab.tree.get_children()), ["1", "2", "3"])


# ============================================================ Группа 6. Цена и формат
class PriceFormatTest(UiCase):
    def test_display_format(self):
        cases = {"80.00000000": "80", "0.08000000": "0.08", "0.00008": "0.00008", "12.345": "12.345", "0": "0", "1000000": "1000000",
                 "123456789.12345678": "123456789.12345678", "0.00000001": "0.00000001"}
        for text, expected in cases.items():
            with self.subTest(text=text):
                self.assertEqual(dbm.fmt_price(D(text)), expected)
                self.assertNotIn("E", dbm.fmt_price(D(text)).upper())
        self.assertEqual(dbm.fmt_price(None), "—")
        self.assertEqual(dbm.fmt_price(D("8E-5")), "0.00008")

    def test_input_rules(self):
        ok = {"0,08": D("0.08"), "80": D("80"), " 1 250,5 ": D("1250.5"), "0": D("0"), "0.00000001": D("0.00000001"), "999999999.99999999": D("999999999.99999999")}
        for text, expected in ok.items():
            with self.subTest(text=text):
                self.assertEqual(dbm.parse_purchase_price(text), expected)
        for text in ("", "   ", "-1", "abc", "1,123456789", "1000000000", "1e3", "1..2", "–5"):
            with self.subTest(bad=text), self.assertRaises(dbm.AppError):
                dbm.parse_purchase_price(text)

    def test_price_is_sent_as_a_trimmed_string_with_reason(self):
        db, rpc = make_db({"admin_set_purchase_price": {"product_id": 5, "price": 0.08, "effective_price": 0.08}})
        result = db.set_purchase_price(5, "0,08000000", "  первая цена ")
        self.assertEqual(rpc.calls, [("admin_set_purchase_price", {"p_product_id": 5, "p_price": "0.08", "p_reason": "первая цена"})])
        self.assertEqual(result, {"product_id": 5, "price": D("0.08"), "effective_price": D("0.08")})
        self.assertIsInstance(rpc.calls[0][1]["p_price"], str)

    def test_reason_rules(self):
        db, rpc = make_db({"admin_set_purchase_price": {"product_id": 5, "price": 1, "effective_price": 1}})
        for reason in ("", "ab", "  a ", "я" * 301):
            with self.subTest(reason=reason[:3]), self.assertRaises(dbm.AppError):
                db.set_purchase_price(5, "1", reason)
        self.assertEqual(rpc.calls, [])
        db.set_purchase_price(5, "1", "abc")
        db.set_purchase_price(5, "1", "я" * 300)
        self.assertEqual(len(rpc.calls), 2)

    def test_bad_answers_are_rejected(self):
        for answer in (None, {"product_id": 5}, {"product_id": "5", "price": 1}, {"product_id": 5, "price": "1"},
                       {"product_id": 5, "price": 1, "effective_price": "1"}):
            db, _ = make_db({"admin_set_purchase_price": answer})
            with self.assertRaises(dbm.AppError):
                db.set_purchase_price(5, "1", "первая цена")

    def test_column_header_and_dialog_label(self):
        tab = self.make_tab([product(id=1, name="Мука", unit="кг", purchase_price=80)])
        self.assertEqual(tab.tree.heading("price", "text"), "Цена, ₸ за единицу хранения")
        self.assertEqual(W.PRICE_COLUMN, "Цена, ₸ за единицу хранения")
        self.select(tab, 1)
        tab.price()
        dialog = FakeDialog.created[-1]
        self.assertIn("₸ за единицу хранения", dialog.labels["price"])
        self.assertEqual(dialog.defaults["price"], "80")
        self.assertIn("кг", dialog.hint)
        self.assertEqual(self.rows(tab)[0][5], "80")

    def test_price_dialog_validation_and_flow(self):
        tab = self.make_tab([product(id=1, name="Мука", unit="кг")])
        self.select(tab, 1)
        tab.price()
        dialog = FakeDialog.created[-1]
        self.assertEqual(dialog.defaults["price"], "")
        self.assertIn("не задана", dialog.hint)
        self.assertIn("Введите цену", dialog.on_submit({"price": "", "reason": "первая цена"}))
        self.assertIn("не более 8 знаков", dialog.on_submit({"price": "1,123456789", "reason": "первая цена"}))
        self.assertIn("Причина", dialog.on_submit({"price": "1", "reason": "ab"}))
        self.db.set_purchase_price.assert_not_called()
        self.db.set_purchase_price.return_value = {"product_id": 1, "price": D("80"), "effective_price": D("80")}
        self.assertIsNone(dialog.on_submit({"price": "80", "reason": "первая цена"}))
        self.root.update()
        self.db.set_purchase_price.assert_called_once_with(1, "80", "первая цена")
        self.assertEqual(tab.status["text"], "Цена товара «Мука»: 80 ₸ за единицу хранения (кг).")

    def test_effective_price_differs_from_the_entered_one(self):
        tab = self.make_tab([product(id=1, name="Мука", unit="кг")])
        self.select(tab, 1)
        tab.price()
        dialog = FakeDialog.created[-1]
        self.db.set_purchase_price.return_value = {"product_id": 1, "price": D("70"), "effective_price": D("85.5")}
        dialog.on_submit({"price": "70", "reason": "ручная цена"})
        self.root.update()
        text = tab.status["text"]
        self.assertIn("записана в историю", text)
        self.assertIn("85.5", text)
        self.assertIn("₸ за единицу хранения", text)
        self.assertNotIn("Цена товара «Мука»: 70", text)
        self.db.set_purchase_price.return_value = {"product_id": 1, "price": D("70"), "effective_price": None}
        dialog.on_submit({"price": "70", "reason": "ручная цена"})
        self.root.update()
        self.assertIn("не задана", tab.status["text"])


# ============================================================ Группа 7. Цвета и фильтры
class ColorsAndFiltersTest(UiCase):
    def test_colour_priority_matrix(self):
        cases = [
            (dict(active=False, min_stock=5, stock=0, low=True), "off"),     # неактивный с нулём и недостатком — серый
            (dict(active=False, min_stock=0, stock=0, low=False), "off"),
            (dict(active=False, min_stock=5, stock=1, low=True), "off"),
            (dict(active=True, min_stock=5, stock=0, low=True), "zero"),     # нуль при заданном минимуме — красный, даже при low
            (dict(active=True, min_stock=5, stock=0, low=False), "zero"),
            (dict(active=True, min_stock=5, stock=2, low=True), "low"),      # недостаток — жёлтый
            (dict(active=True, min_stock=5, stock=2, low=False), ""),        # признак определяет сервер
            (dict(active=True, min_stock=0, stock=0, low=False), ""),        # минимум не задан — без выделения
            (dict(active=True, min_stock=5, stock=9, low=False), ""),
        ]
        for fields, expected in cases:
            with self.subTest(fields=fields):
                self.assertEqual(W.product_tag(product(**fields)), expected)

    def test_tags_and_colours_in_the_table(self):
        rows = [product(id=1, name="А", active=False, min_stock=5, stock=0, low=True), product(id=2, name="Б", min_stock=5, stock=0, low=True),
                product(id=3, name="В", min_stock=5, stock=2, low=True), product(id=4, name="Г", min_stock=5, stock=2, low=False)]
        tab = self.make_tab(rows)
        tab.inactive_var.set(True)
        tab._render()
        tags = {i: tuple(tab.tree.item(i, "tags") or ()) for i in tab.tree.get_children()}
        self.assertEqual(tags, {"1": ("off",), "2": ("zero",), "3": ("low",), "4": ()})
        self.assertEqual(str(tab.tree.tag_configure("off", "foreground")), "#9CA3AF")
        self.assertEqual(str(tab.tree.tag_configure("zero", "foreground")), "#DC2626")
        self.assertEqual(str(tab.tree.tag_configure("low", "foreground")), "#D97706")
        self.assertEqual([self.rows(tab)[i][6] for i in range(4)], ["Отключён", "Нет остатка", "Мало", ""])

    def test_colours_use_server_fields_not_own_arithmetic(self):
        # остаток ниже минимума, но сервер вернул low = false: строка не выделяется
        tab = self.make_tab([product(id=1, min_stock=10, stock=3, low=False)])
        self.assertEqual(tuple(tab.tree.item("1", "tags") or ()), ())
        source = (ROOT / "ui_warehouse.py").read_text(encoding="utf-8")
        self.assertNotIn("stock\"] <", source)
        self.assertNotIn("stock\"] <=", source)

    def test_filters_and_search_work_together(self):
        rows = [product(id=1, name="Мука пшеничная", category_id=1, category="Крупы", low=True),
                product(id=2, name="Мука ржаная", category_id=1, category="Крупы", active=False),
                product(id=3, name="Сыр", category_id=2, category="Молочка", low=True),
                product(id=4, name="Соль", category_id=None, category=None),
                product(id=5, name="Мука кукурузная", category_id=2, category="Молочка")]
        cats = [{"id": 1, "name": "Крупы", "sort": 0, "active": True}, {"id": 2, "name": "Молочка", "sort": 0, "active": True},
                {"id": 3, "name": "Пустая", "sort": 0, "active": True}]
        tab = self.make_tab(rows, cats)
        self.assertEqual(list(tab.tree.get_children()), ["1", "3", "4", "5"])           # неактивные скрыты
        tab.inactive_var.set(True)
        tab._render()
        self.assertEqual(list(tab.tree.get_children()), ["1", "2", "3", "4", "5"])
        tab.search_var.set("мука")
        self.root.update()
        self.assertEqual(list(tab.tree.get_children()), ["1", "2", "5"])
        tab.category_box.set("Крупы")
        tab._render()
        self.assertEqual(list(tab.tree.get_children()), ["1", "2"])
        tab.low_var.set(True)
        tab._render()
        self.assertEqual(list(tab.tree.get_children()), ["1"])
        tab.search_var.set("")
        tab.low_var.set(False)
        tab.category_box.set(W.NO_CATEGORY_FILTER)
        tab._render()
        self.assertEqual(list(tab.tree.get_children()), ["4"])
        tab.category_box.set("Пустая")
        tab._render()
        self.assertEqual(list(tab.tree.get_children()), [])
        self.assertEqual(tab.empty_label["text"], "Ничего не найдено.")
        self.assertIn("Пустая", tab.category_box["values"])

    def test_low_filter_hides_inactive_unless_shown(self):
        rows = [product(id=1, low=True, active=False), product(id=2, name="Б", low=True)]
        tab = self.make_tab(rows)
        tab.low_var.set(True)
        tab._render()
        self.assertEqual(list(tab.tree.get_children()), ["2"])
        tab.inactive_var.set(True)
        tab._render()
        self.assertEqual(list(tab.tree.get_children()), ["1", "2"])
        self.db.load_stock_products.assert_called_with()     # список всегда запрашивается целиком, p_only_low задаёт db.py

    def test_empty_states(self):
        tab = self.make_tab([])
        self.assertEqual(tab.empty_label["text"], "Товаров пока нет. Добавьте первый.")
        self.assertEqual(tab.limit_label["text"], "")
        tab.destroy()
        tab = self.make_tab([product(id=1, name="Мука")])
        self.assertEqual(tab.empty_label["text"], "")
        tab.search_var.set("zzz")
        self.root.update()
        self.assertEqual(tab.empty_label["text"], "Ничего не найдено.")

    def test_stock_and_minimum_are_shown_as_returned(self):
        tab = self.make_tab([product(id=1, name="Мука", unit="кг", stock="49.600000", min_stock="1", purchase_price="80.00000000", category="Крупы", category_id=1)])
        self.assertEqual(self.rows(tab)[0], ("Мука", "Крупы", "кг", "49.6", "1", "80", ""))

    def test_new_product_shows_zero_stock(self):
        tab = self.make_tab([product(id=1, name="Новый", stock=0, min_stock=0)])
        self.assertEqual(self.rows(tab)[0][3], "0")


# ============================================================ Группа 8. Диалоги
class DialogsTest(UiCase):
    def cats(self):
        return [{"id": 1, "name": "Крупы", "sort": 0, "active": True, "products": 0}, {"id": 2, "name": "Молочка", "sort": 0, "active": True, "products": 0}]

    def test_new_dialog_has_five_fields_and_a_hint_about_zero_stock(self):
        tab = self.make_tab(categories=self.cats())
        tab.new()
        dialog = FakeDialog.created[-1]
        self.assertEqual(dialog.keys, ["name", "unit", "category", "min_stock", "note"])
        self.assertEqual(dialog.choices("unit"), ["кг", "г", "л", "мл", "шт."])
        self.assertEqual(dialog.choices("category"), ["— без категории —", "Крупы", "Молочка"])
        self.assertEqual(dialog.defaults["category"], "— без категории —")
        self.assertIn("Остаток нового товара равен 0", dialog.hint)
        for forbidden in ("stock", "price", "purchase_price", "active", "catalog_ingredient_id"):
            self.assertNotIn(forbidden, dialog.keys)
        self.assertNotIn("catalog", " ".join(dialog.labels.values()).lower())

    def test_edit_dialog_has_four_fields_and_shows_the_unit_as_text(self):
        tab = self.make_tab([product(id=1, name="Мука", unit="кг", category_id=1, category="Крупы", min_stock="2.5", note="для хлеба")], self.cats())
        self.select(tab, 1)
        tab.edit()
        dialog = FakeDialog.created[-1]
        self.assertEqual(dialog.keys, ["name", "category", "min_stock", "note"])
        self.assertNotIn("unit", dialog.keys)
        self.assertIn("Единица измерения: кг", dialog.hint)
        self.assertIn("изменить нельзя", dialog.hint)
        self.assertEqual(dialog.defaults, {"name": "Мука", "category": "Крупы", "min_stock": "2.5", "note": "для хлеба"})

    def test_input_validation_in_dialogs(self):
        tab = self.make_tab([product(id=1, name="Мука")], self.cats())
        tab.new()
        dialog = FakeDialog.created[-1]
        base = {"name": "Соль", "unit": "кг", "category": "Крупы", "min_stock": "1", "note": ""}
        checks = {"name": ("", "Введите название товара"), "min_stock": ("-1", "Минимальный остаток"), "note": ("я" * 301, "Примечание не длиннее 300")}
        for key, (value, expected) in checks.items():
            with self.subTest(key=key):
                self.assertIn(expected, dialog.on_submit({**base, key: value}))
        self.assertIn("не длиннее 100", dialog.on_submit({**base, "name": "я" * 101}))
        self.assertIn("не более 6 знаков", dialog.on_submit({**base, "min_stock": "1,1234567"}))
        self.assertIn("Категория не найдена", dialog.on_submit({**base, "category": "Исчезла"}))
        self.db.add_stock_product.assert_not_called()

    def test_create_flow_with_empty_minimum_and_no_category(self):
        tab = self.make_tab(categories=self.cats())
        tab.new()
        dialog = FakeDialog.created[-1]
        self.db.add_stock_product.return_value = 5
        self.db.load_stock_products.return_value = [product(id=5, name="Соль", stock=0)]
        self.assertIsNone(dialog.on_submit({"name": " Соль ", "unit": "кг", "category": "— без категории —", "min_stock": "", "note": ""}))
        self.root.update()
        self.db.add_stock_product.assert_called_once_with(" Соль ", "кг", None, "", "")
        self.assertEqual(tab.status["text"], "Товар «Соль» создан. Остаток — 0.")
        self.assertEqual(self.rows(tab)[0][3], "0")

    def test_edit_flow_keeps_the_selection_after_reload(self):
        rows = [product(id=1, name="Мука"), product(id=2, name="Сыр")]
        tab = self.make_tab(rows, self.cats())
        self.select(tab, 2)
        tab.edit()
        dialog = FakeDialog.created[-1]
        self.assertIsNone(dialog.on_submit({"name": "Сыр твёрдый", "category": "Молочка", "min_stock": "3", "note": ""}))
        self.root.update()
        self.db.update_stock_product.assert_called_once_with(2, "Сыр твёрдый", 2, "3", "")
        self.assertEqual(tab.tree.selection(), ("2",))

    def test_deactivation_needs_a_warning_and_activation_does_not(self):
        tab = self.make_tab([product(id=1, name="Мука", active=True)])
        self.select(tab, 1)
        self.askyesno.return_value = False
        tab.toggle_active()
        self.assertIn("по-прежнему списывается при продаже", self.askyesno.call_args.args[1])
        self.db.set_stock_product_active.assert_not_called()
        self.askyesno.return_value = True
        tab.toggle_active()
        self.db.set_stock_product_active.assert_called_once_with(1, False)
        # включение без подтверждения
        self.askyesno.reset_mock()
        self.db.load_stock_products.return_value = [product(id=1, name="Мука", active=False)]
        tab.reload()
        tab.inactive_var.set(True)
        tab._render()
        self.select(tab, 1)
        self.assertEqual(tab.toggle_btn["text"], "Сделать активным")
        tab.toggle_active()
        self.askyesno.assert_not_called()
        self.db.set_stock_product_active.assert_called_with(1, True)

    def test_buttons_follow_the_selection(self):
        tab = self.make_tab([product(id=1)])
        for btn in (tab.edit_btn, tab.price_btn, tab.history_btn, tab.toggle_btn):
            self.assertEqual(str(btn["state"]), "disabled")
        self.select(tab, 1)
        for btn in (tab.edit_btn, tab.price_btn, tab.history_btn, tab.toggle_btn):
            self.assertEqual(str(btn["state"]), "normal")
        self.assertEqual(tab.toggle_btn["text"], "Сделать неактивным")

    def test_new_without_units_explains_instead_of_opening_the_dialog(self):
        self.db.load_stock_units.return_value = []
        tab = self.make_tab()
        tab.new()
        self.assertEqual(FakeDialog.created, [])
        self.assertIn("Единицы измерения не загружены", tab.status["text"])

    def test_real_form_dialog_opens_and_closes(self):
        patcher = mock.patch.object(W, "FormDialog", __import__("ui_dialogs").FormDialog)
        patcher.start()
        self.addCleanup(patcher.stop)
        tab = self.make_tab(categories=self.cats())
        tab.new()
        dialogs = [w for w in tab.winfo_children() if w.winfo_class() == "Toplevel"]
        self.assertEqual(len(dialogs), 1)
        self.assertEqual(sorted(dialogs[0].entries), ["category", "min_stock", "name", "note", "unit"])
        dialogs[0].destroy()


# ============================================================ Группа 9. Состояние «занято» и ошибки
class BusyAndErrorsTest(UiCase):
    def test_buttons_blocked_and_double_requests_ignored(self):
        tab = self.make_tab([product(id=1, name="Мука")], None)
        self.select(tab, 1)
        with mock.patch.object(ui_base.threading, "Thread", HeldThread):
            tab.reload()
            self.root.update()
            self.assertTrue(tab.busy)
            for btn in (tab.new_btn, tab.reload_btn, tab.categories_btn, tab.edit_btn, tab.price_btn, tab.history_btn, tab.toggle_btn):
                self.assertEqual(str(btn["state"]), "disabled")
            before = self.db.load_stock_products.call_count
            tab.reload()
            tab.new()
            tab.edit()
            tab.price()
            tab.history()
            tab.toggle_active()
            tab.open_categories()
            self.assertEqual(len(HeldThread.started), 1)
            self.assertEqual(FakeDialog.created, [])
            HeldThread.started.pop()()
            self.root.update()
            self.assertEqual(self.db.load_stock_products.call_count, before + 1)
        self.assertFalse(tab.busy)
        self.assertEqual(str(tab.new_btn["state"]), "normal")

    def test_closing_during_a_request_is_safe(self):
        with mock.patch.object(ui_base.threading, "Thread", HeldThread):
            tab = W.ProductsTab(self.root, self.db, self.auth)
            tab.pack()
            self.root.update()
            self.assertTrue(tab.busy)
            tab.destroy()
            HeldThread.started.pop()()
            self.root.update()
        self.assertFalse(self.showerror.called)

    def test_auth_error_shows_the_window_and_logs_out(self):
        self.db.load_stock_products.side_effect = dbm.AppError("Сессия истекла. Войдите снова.", "auth")
        self.make_tab()
        self.auth.assert_called_once_with()
        self.assertEqual(self.showerror.call_args.args[0], "Доступ")

    def test_network_error_shows_the_window(self):
        self.db.load_stock_products.side_effect = dbm.AppError(dbm.NO_NETWORK, "network")
        tab = self.make_tab()
        self.assertEqual(self.showerror.call_args.args[0], "Нет связи")
        self.assertEqual(tab.status["text"], dbm.NO_NETWORK)
        self.auth.assert_not_called()

    def test_server_refusal_on_save_is_shown_in_status(self):
        tab = self.make_tab([product(id=1, name="Мука")])
        self.select(tab, 1)
        tab.edit()
        dialog = FakeDialog.created[-1]
        self.db.update_stock_product.side_effect = dbm.AppError("Товар с таким названием уже есть.", "invalid")
        dialog.on_submit({"name": "Сыр", "category": "— без категории —", "min_stock": "", "note": ""})
        self.root.update()
        self.assertEqual(tab.status["text"], "Товар с таким названием уже есть.")
        self.assertFalse(self.showerror.called)

    def test_unexpected_error_is_plain(self):
        self.db.load_stock_products.side_effect = RuntimeError("секретная подробность")
        with self.assertLogs("db", level="ERROR"):
            tab = self.make_tab()
        self.assertEqual(tab.status["text"], dbm.UNEXPECTED_ERROR)

    def test_missing_warehouse_text_is_the_common_one_in_the_tab_and_the_panel(self):
        db, _ = make_db({"stock_products_list": api_error("нет функции", "PGRST202")})
        tab = W.ProductsTab(self.root, db, self.auth)
        tab.pack()
        self.addCleanup(tab.destroy)
        self.root.update()
        self.assertEqual(tab.status["text"], dbm.WAREHOUSE_MISSING)
        self.assertEqual(W.NOT_DEPLOYED, dbm.WAREHOUSE_MISSING)

    def test_tab_and_panel_do_not_block_each_other(self):
        self.db.probe_warehouse.return_value = {"19": True, "20": True, "21": True}
        with mock.patch.object(ui_base.threading, "Thread", HeldThread):
            panel = W.WarehousePanel(self.root, self.db, self.auth)
            panel.pack(fill="both", expand=True)
            self.addCleanup(lambda: panel.winfo_exists() and panel.destroy())
            self.root.update()
            self.assertTrue(panel.busy)
            HeldThread.started.pop()()          # панель получила ответ проверки: вкладки созданы, вкладка начала загрузку
            self.root.update()
            self.assertFalse(panel.busy)
            tab = panel.products_tab
            self.assertIsNotNone(tab)
            self.assertTrue(tab.busy)
            self.assertFalse(panel.busy)        # запрос вкладки не блокирует панель
            HeldThread.started.pop()()
            self.root.update()
            self.assertFalse(tab.busy)

    def test_panel_hosts_the_products_tab_first(self):
        self.db.probe_warehouse.return_value = {"19": True, "20": True, "21": True}
        panel = W.WarehousePanel(self.root, self.db, self.auth)
        panel.pack(fill="both", expand=True)
        self.addCleanup(lambda: panel.winfo_exists() and panel.destroy())
        self.root.update()
        nb = panel.notebook
        self.assertIsInstance(panel.products_tab, W.ProductsTab)
        self.assertEqual(nb.tab(0, "text"), "Товары и остатки")
        self.assertEqual([nb.tab(i, "state") for i in range(6)], ["normal"] * 5 + ["disabled"])
        self.assertEqual(self.db.load_stock_products.call_count, 1)
        self.assertEqual(panel.products_tab.empty_label["text"], "Товаров пока нет. Добавьте первый.")


# ============================================================ Группа 10. Сверка с SQL (чтение файлов миграций 19 и 20)
class SqlContractTest(unittest.TestCase):
    def used_params(self):
        """Параметры, которые db.py реально отправляет в каждый RPC."""
        db, rpc = make_db({
            "admin_list_units": [], "admin_list_stock_categories": [], "stock_products_list": [], "stock_price_history_list": [],
            "admin_save_stock_product": {"product_id": 1}, "admin_set_purchase_price": {"product_id": 1, "price": 1, "effective_price": 1},
            "admin_save_stock_category": {"category_id": 1}})
        db.load_stock_units()
        db.load_stock_categories()
        db.load_stock_products()
        db.load_price_history(1)
        db.add_stock_product("Мука", "кг", 1, "1", "")
        db.set_purchase_price(1, "1", "первая цена")
        db.save_stock_category(None, "Молочка")
        return {name: params for name, params in rpc.calls}

    def test_rpc_names_and_parameters_match_the_migrations(self):
        sources = {"admin_list_units": SQL19, "admin_list_stock_categories": SQL19, "stock_products_list": SQL19,
                   "admin_save_stock_product": SQL19, "admin_save_stock_category": SQL19,
                   "admin_set_purchase_price": SQL20, "stock_price_history_list": SQL20}
        used = self.used_params()
        self.assertEqual(set(used), set(sources))
        for name, sql in sources.items():
            with self.subTest(name):
                allowed, required = sql_params(sql, name)
                self.assertTrue(set(used[name]) <= allowed, f"{name}: лишние параметры {set(used[name]) - allowed}")
                self.assertTrue(required <= set(used[name]), f"{name}: не переданы обязательные {required - set(used[name])}")

    def test_payload_keys_are_read_by_the_functions(self):
        product_body = func_text(SQL19, "admin_save_stock_product")
        product_keys = set(re.findall(r"_json_\w+\(p_data, '(\w+)'", product_body)) | set(re.findall(r"p_data \? '(\w+)'", product_body))
        self.assertEqual(product_keys, {"name", "unit", "category_id", "min_stock", "active", "catalog_ingredient_id", "note"})
        self.assertEqual(set(dbm.Database.SAVE_PRODUCT_KEYS), {"name", "unit", "category_id", "min_stock", "note", "active"})
        self.assertTrue(set(dbm.Database.SAVE_PRODUCT_KEYS) <= product_keys)
        category_body = func_text(SQL19, "admin_save_stock_category")
        category_keys = set(re.findall(r"_json_\w+\(p_data, '(\w+)'", category_body))
        self.assertEqual(category_keys, {"name", "sort", "active"})
        self.assertTrue({"name"} <= category_keys)

    def test_json_types_expected_by_the_server(self):
        body = func_text(SQL19, "admin_save_stock_product")
        self.assertIn("_json_num(p_data, 'min_stock', 0, 1000000000)", body)      # число, не строка
        self.assertIn("_json_text(p_data, 'name', 100)", body)
        self.assertIn("_json_text(p_data, 'note', 300)", body)
        self.assertIn("_json_bool(p_data, 'active')", body)
        self.assertIn("_json_int(p_data, 'category_id', 1, 2000000000)", body)
        self.assertIn("p_data ? 'category_id'", body)                              # явный null сбрасывает категорию
        self.assertIn("p_data ? 'catalog_ingredient_id'", body)                    # без ключа привязка не меняется
        self.assertEqual(dbm.STOCK_LIMIT, D("1000000000"))

    def test_limits_match_the_sql(self):
        product_body = func_text(SQL19, "admin_save_stock_product")
        self.assertEqual(int(re.search(r"_json_text\(p_data, 'name', (\d+)\)", product_body).group(1)), dbm.MAX_PRODUCT_NAME)
        self.assertEqual(int(re.search(r"_json_text\(p_data, 'note', (\d+)\)", product_body).group(1)), dbm.MAX_PRODUCT_NOTE)
        self.assertEqual(int(re.search(r"_scale_ok\(v_min, (\d+)\)", product_body).group(1)), dbm.STOCK_QTY_PLACES)
        category_body = func_text(SQL19, "admin_save_stock_category")
        self.assertEqual(int(re.search(r"_json_text\(p_data, 'name', (\d+)\)", category_body).group(1)), dbm.MAX_CATEGORY_NAME)
        price_body = func_text(SQL20, "admin_set_purchase_price")
        self.assertEqual(int(re.search(r"_scale_ok\(p_price, (\d+)\)", price_body).group(1)), dbm.STOCK_PRICE_PLACES)
        self.assertIn("p_price >= 1000000000", price_body)
        reason = re.search(r"length\(v_reason\) < (\d+) or length\(v_reason\) > (\d+)", price_body)
        self.assertEqual((int(reason.group(1)), int(reason.group(2))), (3, dbm.MAX_PRICE_REASON))
        self.assertIn("name = btrim(name) and length(name) between 1 and 100", SQL19.split("create table public.stock_products")[1].split(");")[0])
        self.assertIn("length(name) between 1 and 50", SQL19.split("create table public.stock_categories")[1].split(");")[0])

    def test_history_order_and_limit_behaviour(self):
        body = func_text(SQL20, "stock_price_history_list")
        self.assertIn("order by h.id desc limit", body)                  # лимит отсекает самые старые
        self.assertIn("order by (x ->> 'id')::bigint desc", body)        # итог — новые первыми
        self.assertIn("least(greatest(coalesce(p_limit, 200), 1), 1000)", body)
        self.assertLessEqual(dbm.PRICE_HISTORY_LIMIT, 1000)

    def test_history_sources_match_the_labels(self):
        sources = set(re.findall(r"'(\w+)'", re.search(r"source\s+text not null check \(source in \(([^)]*)\)\)", SQL20).group(1)))
        self.assertEqual(sources, set(W.SOURCE_LABELS))

    def test_answers_contain_the_fields_the_screen_uses(self):
        self.assertIn("'products', (select count(*)", func_text(SQL19, "admin_list_stock_categories"))
        listing = func_text(SQL19, "stock_products_list")
        for field in ("id", "name", "category_id", "category", "unit", "purchase_price", "min_stock", "stock", "active", "low", "note"):
            self.assertIn(f"'{field}'", listing)
        self.assertIn("'low', (p.min_stock > 0 and p.stock <= p.min_stock)", listing)
        self.assertIn("'effective_price'", func_text(SQL20, "admin_set_purchase_price"))
        self.assertIn("'product_id'", func_text(SQL19, "admin_save_stock_product"))
        self.assertIn("'category_id'", func_text(SQL19, "admin_save_stock_category"))
        history = func_text(SQL20, "stock_price_history_list")
        for field in ("id", "price", "source", "receipt_id", "reason", "set_at", "set_by_name"):
            self.assertIn(f"'{field}'", history)

    def test_standard_units_are_the_five_from_the_migration(self):
        values = re.search(r"insert into public\.stock_units \(code, dimension, to_base, sort\) values\s*(.*?);", SQL19, re.S).group(1)
        self.assertEqual(re.findall(r"\('([^']+)', '(?:mass|volume|count)'", values), ["кг", "г", "л", "мл", "шт."])

    def test_the_functions_are_closed_to_non_admins(self):
        for sql, name in ((SQL19, "admin_save_stock_product"), (SQL19, "admin_save_stock_category"), (SQL19, "stock_products_list"),
                          (SQL19, "admin_list_stock_categories"), (SQL19, "admin_list_units"), (SQL20, "admin_set_purchase_price"),
                          (SQL20, "stock_price_history_list")):
            with self.subTest(name):
                self.assertIn("perform public._require_admin();", func_text(sql, name))

    def test_no_category_delete_function_exists_in_the_migrations(self):
        self.assertNotRegex(SQL19, r"create function public\.\w*delete\w*categor")
        self.assertNotRegex(SQL19, r"create function public\.\w*categor\w*delete")


# ============================================================ Группа 11. Границы этапа
class BoundariesTest(unittest.TestCase):
    def test_other_screens_do_not_touch_the_warehouse(self):
        for name in ("ui_order.py", "ui_orders.py", "ui_admin_panels.py", "ui_kitchen.py", "ui_kitchen_menu.py", "main.py"):
            source = (ROOT / name).read_text(encoding="utf-8")
            with self.subTest(name):
                # этап F: окно «Заказы» (ui_orders.py) читает сведения склада по заказу и возвращает продукты; список товаров нужен только диалогу возврата
                needles = ("stock_check_items", "WarehousePanel", "ProductsTab") + (() if name == "ui_orders.py" else ("load_stock_products", "order_stock_info", "stock_return_selected"))
                for needle in needles:
                    self.assertNotIn(needle, source)

    def test_no_later_stage_calls_in_db_or_ui(self):
        for path in ("db.py", "ui_warehouse.py"):
            source = (ROOT / path).read_text(encoding="utf-8")
            for needle in ("stock_check_items",
                           "admin_stock_adjust", "admin_create_count",
                           "admin_add_unit", "admin_delete_stock_category"):
                self.assertNotIn(needle, source, f"{path}: {needle}")

    def test_no_extra_module_and_no_new_rpc_in_the_repository_sql(self):
        self.assertFalse((ROOT / "db_warehouse.py").exists())

    def test_settings_probe_is_unchanged(self):
        db, rpc = make_db()
        result = db.probe_features()
        self.assertEqual(list(result), ["10 Удаление заказов", "11 Надбавка 10% и аннулирование", "12 Кассовые смены",
                                        "13 Управление сотрудниками", "14 Отчёты и категории", "16 Категории меню"])

    def test_unit_is_not_changeable_in_the_interface(self):
        source = (ROOT / "ui_warehouse.py").read_text(encoding="utf-8")
        edit_part = source.split("    def edit(self):")[1].split("    def toggle_active(self):")[0]
        self.assertNotIn('("unit"', edit_part)


if __name__ == "__main__":
    unittest.main()
