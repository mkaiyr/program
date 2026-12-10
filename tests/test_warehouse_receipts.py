"""Этап C раздела «Склад» (docs/WAREHOUSE_UI_IMPLEMENTATION_PLAN.md, раздел 17): вкладка «Поступления» и редактор накладной.

Запуск из папки проекта:  python3.12 -m unittest discover -s tests -p "test_warehouse_receipts.py" -v
Без подключения к Supabase и к любой базе: у Database подменён клиент, вкладка и редактор получают заглушку базы, диалоги заменены записывающими
заглушками. Группа «сверка с SQL» только читает файлы миграций 19 и 20. Поведение складских функций на PostgreSQL проверяют SQL-тесты в sql/tests/.
"""

import re
import sys
import unittest
import uuid
from datetime import date
from decimal import Decimal
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

import httpx  # noqa: E402

import db as dbm  # noqa: E402
import ui_base  # noqa: E402
import ui_warehouse as W  # noqa: E402
import ui_warehouse_receipts as R  # noqa: E402
from test_warehouse_products import (SQL19, SQL20, FakeDialog, HeldThread, UiCase, all_texts, api_error, func_text, make_db, product,  # noqa: E402
                                     sql_params)
from test_warehouse_suppliers import supplier  # noqa: E402

D = Decimal
REAL_LINE_DIALOG = R.LineDialog      # настоящий диалог строки (в тестах редактора он подменён записывающей заглушкой)
UNITS = [{"code": c, "dimension": d, "to_base": 1} for c, d in (("кг", "mass"), ("г", "mass"), ("л", "volume"), ("мл", "volume"), ("шт.", "count"))]


def raw_row(**fields):
    row = {"id": 5, "supplier_id": 1, "supplier": "Рынок", "doc_number": None, "doc_date": "2026-12-01", "status": "draft", "total": 0,
           "created_at": "2026-12-01T10:00:00+00:00", "confirmed_at": None}
    row.update(fields)
    return row


def row(**fields):
    return dbm._check_receipts([raw_row(**fields)])[0]


def raw_line(**fields):
    line = {"product_id": 1, "product": "Мука", "qty": 2, "unit": "кг", "unit_price": 80, "line_total": 160, "qty_storage": 2, "storage_unit": "кг", "price_storage": 80}
    line.update(fields)
    return line


def raw_receipt(**fields):
    data = {"id": 5, "supplier_id": 1, "supplier": "Рынок", "doc_number": "А-1", "doc_date": "2026-12-01", "comment": "", "status": "draft", "total": 160,
            "created_at": "2026-12-01T10:00:00+00:00", "confirmed_at": None, "cancelled_at": None, "cancel_reason": None, "lines": [raw_line()]}
    data.update(fields)
    return data


def receipt(**fields):
    return dbm._check_receipt(raw_receipt(**fields))


def replace(case, target, attr, value):
    """Подменить атрибут модуля на время теста."""
    patcher = mock.patch.object(target, attr, value)
    patcher.start()
    case.addCleanup(patcher.stop)


def line(**fields):
    base = {"product_id": 1, "qty": D("2"), "unit": "кг", "unit_price": D("80")}
    base.update(fields)
    return base


# ============================================================ Слой БД
class ReceiptsDbTest(unittest.TestCase):
    ARGS = (1, "А-1", "05.12.2026", "комментарий", [line()])

    def test_list_params_default_and_with_filters(self):
        db, rpc = make_db({"admin_receipts_list": [raw_row(doc_number="А-1")]})
        rows = db.load_receipts()
        self.assertEqual(rpc.calls[-1], ("admin_receipts_list", {"p_supplier_id": None, "p_status": None, "p_from": None, "p_to": None, "p_limit": 100}))
        self.assertEqual(dbm.RECEIPT_LIST_LIMIT, 100)
        self.assertEqual(rows[0]["total"], D("0"))
        db.load_receipts(2, "confirmed", date(2026, 12, 1), date(2026, 12, 31))
        self.assertEqual(rpc.calls[-1][1], {"p_supplier_id": 2, "p_status": "confirmed", "p_from": "2026-12-01", "p_to": "2026-12-31", "p_limit": 100})

    def test_list_filters_are_checked_before_the_request(self):
        db, rpc = make_db({"admin_receipts_list": []})
        with self.assertRaises(dbm.AppError):
            db.load_receipts(status="done")
        with self.assertRaises(dbm.AppError):
            db.load_receipts(date_from=date(2026, 12, 31), date_to=date(2026, 12, 1))
        self.assertEqual(rpc.calls, [])
        for status in dbm.RECEIPT_STATUSES:
            db.load_receipts(status=status)
        self.assertEqual(len(rpc.calls), 3)

    def test_bad_list_and_receipt_shapes_are_rejected(self):
        for answer in ({"a": 1}, [{"id": 1}], [raw_row(status="done")], [raw_row(total="5")], [raw_row(supplier=None)], [raw_row(id="5")], [None]):
            with self.subTest(list=answer):
                db, _ = make_db({"admin_receipts_list": answer})
                with self.assertRaises(dbm.AppError):
                    db.load_receipts()
        bad = [None, [], raw_receipt(status="x"), raw_receipt(lines=None), raw_receipt(total="1"), raw_receipt(lines=[{"product_id": 1}]),
               raw_receipt(lines=[raw_line(qty="2")]), raw_receipt(lines=[raw_line(storage_unit=None)]), raw_receipt(supplier_id="1")]
        for answer in bad:
            with self.subTest(get=str(answer)[:40]):
                db, _ = make_db({"admin_receipt_get": answer})
                with self.assertRaises(dbm.AppError):
                    db.load_receipt(5)

    def test_load_receipt_params_and_decimals(self):
        db, rpc = make_db({"admin_receipt_get": raw_receipt(total=160.5, lines=[raw_line(qty=0.5, unit="кг", unit_price=0.0001, line_total=0.01, qty_storage=0.5,
                                                                                             price_storage=0.0001)])})
        data = db.load_receipt(5)
        self.assertEqual(rpc.calls, [("admin_receipt_get", {"p_receipt_id": 5})])
        self.assertEqual(data["total"], D("160.5"))
        self.assertEqual(data["lines"][0]["qty"], D("0.5"))
        self.assertEqual(data["lines"][0]["unit_price"], D("0.0001"))
        self.assertEqual((data["comment"], data["cancel_reason"]), ("", ""))

    def test_create_payload_is_exact(self):
        db, rpc = make_db({"admin_create_receipt": {"receipt_id": 5, "status": "draft", "total": 160, "duplicate": False}})
        key = uuid.uuid4()
        result = db.create_receipt(key, 1, " А-1 ", "05.12.2026", " накладная ", [line(qty=D("2.5"), unit_price=D("80.1234")), line(product_id=3, unit="л", qty=D("1"), unit_price=D("0"))])
        self.assertEqual(rpc.calls, [("admin_create_receipt", {
            "p_request_id": str(key), "p_supplier_id": 1, "p_doc_number": "А-1", "p_doc_date": "2026-12-05", "p_comment": "накладная",
            "p_lines": [{"product_id": 1, "qty": 2.5, "unit": "кг", "unit_price": 80.1234}, {"product_id": 3, "qty": 1, "unit": "л", "unit_price": 0}]})])
        self.assertEqual(result["total"], D("160"))
        self.assertIs(result["duplicate"], False)
        self.assertEqual(set(rpc.calls[0][1]), {"p_request_id", "p_supplier_id", "p_doc_number", "p_doc_date", "p_comment", "p_lines"})

    def test_optional_fields_are_null(self):
        db, rpc = make_db({"admin_create_receipt": {"receipt_id": 5, "status": "draft", "total": 0, "duplicate": False}})
        db.create_receipt(uuid.uuid4(), 1, "  ", "", "", [line()])
        params = rpc.calls[0][1]
        self.assertIsNone(params["p_doc_number"])
        self.assertIsNone(params["p_doc_date"])
        self.assertEqual(params["p_comment"], "")
        db.create_receipt(uuid.uuid4(), 1, "", "2026-12-05", "", [line()])
        self.assertEqual(rpc.calls[1][1]["p_doc_date"], "2026-12-05")

    def test_update_payload_has_no_request_id(self):
        db, rpc = make_db({"admin_update_receipt_draft": {"receipt_id": 5, "status": "draft", "total": 160}})
        result = db.update_receipt_draft(5, *self.ARGS)
        name, params = rpc.calls[0]
        self.assertEqual(name, "admin_update_receipt_draft")
        self.assertEqual(set(params), {"p_receipt_id", "p_supplier_id", "p_doc_number", "p_doc_date", "p_comment", "p_lines"})
        self.assertEqual(params["p_receipt_id"], 5)
        self.assertEqual(result, {"receipt_id": 5, "status": "draft", "total": D("160")})

    def test_boundaries_are_checked_before_any_request(self):
        db, rpc = make_db({"admin_create_receipt": {"receipt_id": 5, "status": "draft", "total": 0, "duplicate": False}})
        key = uuid.uuid4()

        def create(supplier_id=1, number="А", date_text="05.12.2026", comment="", lines=None):
            return db.create_receipt(key, supplier_id, number, date_text, comment, [line()] if lines is None else lines)

        bad = {
            "без поставщика": dict(supplier_id=None), "поставщик строкой": dict(supplier_id="1"), "номер 41": dict(number="я" * 41), "комментарий 501": dict(comment="я" * 501),
            "дата": dict(date_text="5 декабря"), "дата 31.02": dict(date_text="31.02.2026"), "ноль строк": dict(lines=[]), "101 строка": dict(lines=[line(product_id=i) for i in range(1, 102)]),
            "дубль товара": dict(lines=[line(), line(qty=D("1"))]), "количество 0": dict(lines=[line(qty=D("0"))]), "количество < 0": dict(lines=[line(qty=D("-1"))]),
            "количество 7 знаков": dict(lines=[line(qty=D("0.0000001"))]), "количество 1e9": dict(lines=[line(qty=D("1000000000"))]),
            "цена < 0": dict(lines=[line(unit_price=D("-0.01"))]), "цена 5 знаков": dict(lines=[line(unit_price=D("0.00001"))]), "цена 1e9": dict(lines=[line(unit_price=D("1000000000"))]),
            "единица пустая": dict(lines=[line(unit="")]), "единица 11 символов": dict(lines=[line(unit="я" * 11)]), "товар строкой": dict(lines=[line(product_id="1")]),
            "товар bool": dict(lines=[line(product_id=True)]), "количество bool": dict(lines=[line(qty=True)]), "количество None": dict(lines=[line(qty=None)]),
            "цена None": dict(lines=[line(unit_price=None)]), "lines не список": dict(lines="x"),
        }
        for name, kwargs in bad.items():
            with self.subTest(name), self.assertRaises(dbm.AppError):
                create(**kwargs)
        self.assertEqual(rpc.calls, [])

    def test_allowed_boundaries_reach_the_server(self):
        db, rpc = make_db({"admin_create_receipt": {"receipt_id": 5, "status": "draft", "total": 0, "duplicate": False}})
        key = uuid.uuid4()
        good = [dict(number="я" * 40), dict(comment="я" * 500), dict(lines=[line(product_id=i) for i in range(1, 101)]),
                dict(lines=[line(qty=D("0.000001"))]), dict(lines=[line(qty=D("999999999.999999"))]), dict(lines=[line(unit_price=D("0"))]),
                dict(lines=[line(unit_price=D("0.0001"))]), dict(lines=[line(unit_price=D("999999999.9999"))]), dict(lines=[line(unit="я" * 10)]),
                dict(date_text="2026-12-05"), dict(date_text="")]
        for kwargs in good:
            base = dict(supplier_id=1, number="А", date_text="05.12.2026", comment="", lines=[line()])
            base.update(kwargs)
            db.create_receipt(key, base["supplier_id"], base["number"], base["date_text"], base["comment"], base["lines"])
        self.assertEqual(len(rpc.calls), len(good))

    def test_date_is_not_range_checked_on_the_client(self):
        db, rpc = make_db({"admin_create_receipt": {"receipt_id": 5, "status": "draft", "total": 0, "duplicate": False}})
        db.create_receipt(uuid.uuid4(), 1, "", "01.01.1999", "", [line()])
        db.create_receipt(uuid.uuid4(), 1, "", "01.01.2099", "", [line()])
        self.assertEqual([c[1]["p_doc_date"] for c in rpc.calls], ["1999-01-01", "2099-01-01"])    # диапазон — на сервере (INVALID_DOC_DATE)

    def test_date_formats(self):
        self.assertEqual(dbm.parse_doc_date("05.11.2026"), date(2026, 11, 5))
        self.assertEqual(dbm.parse_doc_date("2026-11-05"), date(2026, 11, 5))
        self.assertEqual(dbm.parse_doc_date("  05.11.2026 "), date(2026, 11, 5))
        self.assertIsNone(dbm.parse_doc_date(""))
        self.assertIsNone(dbm.parse_doc_date(None))
        for text in ("5/11/2026", "11.05", "32.01.2026", "abc", "2026.11.05"):
            with self.subTest(text), self.assertRaises(dbm.AppError) as ctx:
                dbm.parse_doc_date(text)
            self.assertIn("ДД.ММ.ГГГГ", str(ctx.exception))
        self.assertEqual(dbm.fmt_doc_date("2026-11-05"), "05.11.2026")
        self.assertEqual(dbm.fmt_doc_date("не дата"), "не дата")

    def test_create_and_update_answers_must_be_drafts(self):
        for answer in (None, {}, {"receipt_id": "5", "status": "draft", "total": 1, "duplicate": False}, {"receipt_id": 5, "status": "confirmed", "total": 1, "duplicate": False},
                       {"receipt_id": 5, "status": "draft", "total": "1", "duplicate": False}, {"receipt_id": 5, "status": "draft", "total": 1, "duplicate": "нет"}):
            db, _ = make_db({"admin_create_receipt": answer})
            with self.subTest(answer=answer), self.assertRaises(dbm.AppError):
                db.create_receipt(uuid.uuid4(), *self.ARGS)
        db, _ = make_db({"admin_update_receipt_draft": {"receipt_id": 5, "status": "confirmed", "total": 1}})
        with self.assertRaises(dbm.AppError):
            db.update_receipt_draft(5, *self.ARGS)

    def test_confirm_and_cancel_params_and_answers(self):
        db, rpc = make_db({"admin_confirm_receipt": {"receipt_id": 5, "status": "confirmed", "total": 160, "duplicate": True},
                           "admin_cancel_receipt": {"receipt_id": 5, "status": "cancelled", "duplicate": False, "discarded_draft": True}})
        self.assertEqual(db.confirm_receipt(5), {"receipt_id": 5, "status": "confirmed", "total": D("160"), "duplicate": True})
        result = db.cancel_receipt(5, "  ошибка ввода ")
        self.assertEqual(rpc.calls, [("admin_confirm_receipt", {"p_receipt_id": 5}), ("admin_cancel_receipt", {"p_receipt_id": 5, "p_reason": "ошибка ввода"})])
        self.assertEqual((result["duplicate"], result["discarded_draft"]), (False, True))
        for reason in ("", "ab", "   ", "я" * 301):
            with self.subTest(reason=reason[:3]), self.assertRaises(dbm.AppError):
                db.cancel_receipt(5, reason)
        self.assertEqual(len(rpc.calls), 2)
        db.cancel_receipt(5, "abc")
        db.cancel_receipt(5, "я" * 300)
        self.assertEqual(len(rpc.calls), 4)
        for answer in (None, {"receipt_id": 5, "status": "draft", "total": 1, "duplicate": False}, {"receipt_id": 5, "status": "confirmed", "total": 1}):
            db, _ = make_db({"admin_confirm_receipt": answer})
            with self.subTest(confirm=answer), self.assertRaises(dbm.AppError):
                db.confirm_receipt(5)
        db, _ = make_db({"admin_cancel_receipt": {"receipt_id": 5, "status": "confirmed", "duplicate": False}})
        with self.assertRaises(dbm.AppError):
            db.cancel_receipt(5, "причина")

    def test_missing_warehouse_and_network_for_every_method(self):
        calls = {
            "admin_receipts_list": lambda d: d.load_receipts(), "admin_receipt_get": lambda d: d.load_receipt(5),
            "admin_create_receipt": lambda d: d.create_receipt(uuid.uuid4(), *self.ARGS), "admin_update_receipt_draft": lambda d: d.update_receipt_draft(5, *self.ARGS),
            "admin_confirm_receipt": lambda d: d.confirm_receipt(5), "admin_cancel_receipt": lambda d: d.cancel_receipt(5, "причина")}
        for name, call in calls.items():
            with self.subTest(name):
                db, _ = make_db({name: api_error("нет функции", "PGRST202")})
                with self.assertRaises(dbm.AppError) as ctx:
                    call(db)
                self.assertEqual(str(ctx.exception), dbm.WAREHOUSE_MISSING)
                db.client.rpc.side_effect = None
                db.client.rpc.return_value.execute.side_effect = httpx.ConnectError("нет сети")
                with self.assertRaises(dbm.AppError) as ctx:
                    call(db)
                self.assertEqual(ctx.exception.code, "network")

    def test_server_error_texts(self):
        codes = ["RECEIPT_STALE", "RECEIPT_EMPTY", "SUPPLIER_INACTIVE", "PRODUCT_INACTIVE", "RECEIPT_CANCELLED", "INVALID_DOC_DATE", "RECEIPT_NOT_FOUND",
                 "RECEIPT_IS_FROZEN", "RECEIPT_NOT_DRAFT", "REASON_REQUIRED", "IDEMPOTENCY_KEY_REUSED", "INVALID_LINE", "UNIT_MISMATCH", "UNKNOWN_UNIT",
                 "SUPPLIER_NOT_FOUND", "INVALID_DATA"]
        for code in codes:
            with self.subTest(code):
                db, _ = make_db({"admin_confirm_receipt": api_error(code, "P0001", "Мука")})
                with self.assertRaises(dbm.AppError) as ctx:
                    db.confirm_receipt(5)
                self.assertEqual(str(ctx.exception), dbm.RPC_ERRORS[code][1])
                self.assertNotRegex(str(ctx.exception), r"P0001|[A-Z_]{6,}")
        db, _ = make_db({"admin_cancel_receipt": api_error("RECEIPT_CANNOT_CANCEL", "P0001", "Мука, Сыр")})
        with self.assertRaises(dbm.AppError) as ctx:
            db.cancel_receipt(5, "причина")
        self.assertIn("(Мука, Сыр)", str(ctx.exception))
        self.assertIn("отрицательным", str(ctx.exception))


# ============================================================ Вкладка «Поступления»
class FakeEditor:
    created = []

    def __init__(self, master, db, on_auth_error, receipt_id=None, on_saved=None):
        self.master, self.db, self.receipt_id, self.on_saved = master, db, receipt_id, on_saved
        FakeEditor.created.append(self)

    def winfo_exists(self):
        return True

    def lift(self):
        self.lifted = True

    def destroy(self):
        pass


class ReceiptsTabTest(UiCase):
    def setUp(self):
        super().setUp()
        self.changed = mock.Mock()
        FakeEditor.created.clear()
        replace(self, W, "ReceiptEditor", FakeEditor)
        self.db.load_suppliers.return_value = [supplier(id=1, name="Рынок"), supplier(id=2, name="Оптовик", active=False)]

    def make_receipts(self, rows=(), loaded=True):
        self.db.load_receipts.return_value = list(rows)
        tab = W.ReceiptsTab(self.root, self.db, self.auth, on_stock_changed=self.changed)
        tab.pack(fill="both", expand=True)
        self.addCleanup(lambda: tab.winfo_exists() and tab.destroy())
        if loaded:
            tab.on_show()
        self.root.update()
        return tab

    def rows(self, tab):
        return [tab.tree.item(i, "values") for i in tab.tree.get_children()]

    def select(self, tab, receipt_id):
        tab.tree.selection_set(str(receipt_id))
        self.root.update()

    def test_data_is_read_on_first_show_only(self):
        tab = self.make_receipts([row()], loaded=False)
        self.db.load_receipts.assert_not_called()
        self.db.load_suppliers.assert_not_called()
        tab.on_show()
        self.root.update()
        self.db.load_receipts.assert_called_once()
        tab.on_show()
        self.assertEqual(self.db.load_receipts.call_count, 1)

    def test_rows_colours_and_money(self):
        rows = [row(id=7, status="confirmed", total=1250.5, doc_number="А-7", doc_date="2026-12-03"), row(id=6, status="cancelled", total=10, doc_date="2026-12-02"),
                row(id=5, status="draft", total=0)]
        tab = self.make_receipts(rows)
        self.assertEqual(self.rows(tab), [("7", "03.12.2026", "Рынок", "А-7", "Проведена", "1 250.50 ₸"), ("6", "02.12.2026", "Рынок", "", "Отменена", "10 ₸"),
                                          ("5", "01.12.2026", "Рынок", "", "Черновик", "0 ₸")])
        self.assertEqual([tab.tree.item(i, "tags")[0] for i in tab.tree.get_children()], ["confirmed", "cancelled", "draft"])
        for tag, colour in (("draft", "#D97706"), ("confirmed", "#16A34A"), ("cancelled", "#9CA3AF")):
            self.assertEqual(str(tab.tree.tag_configure(tag, "foreground")), colour)
        self.assertEqual(tab.empty_label["text"], "")

    def test_list_limit_note(self):
        for n, note in ((100, "Показаны последние 100"), (99, ""), (0, "")):
            with self.subTest(n=n):
                tab = self.make_receipts([row(id=i) for i in range(n, 0, -1)])
                self.assertEqual(tab.limit_label["text"], note)
                self.assertEqual(len(tab.tree.get_children()), n)
                tab.destroy()
        tab = self.make_receipts([])
        self.assertEqual(tab.empty_label["text"], "Накладных пока нет. Создайте первую.")

    def test_filters_are_sent_to_the_server(self):
        tab = self.make_receipts([row()])
        self.assertEqual(self.db.load_receipts.call_args.args, (None, None, None, None))
        self.assertEqual(tab.supplier_box["values"], ("Все поставщики", "Рынок", "Оптовик"))
        self.assertEqual(tab.status_box["values"], ("Все статусы", "Черновик", "Проведена", "Отменена"))
        tab.supplier_box.set("Оптовик")
        tab.status_box.set("Проведена")
        tab.from_var.set("01.12.2026")
        tab.to_var.set("2026-12-31")
        tab.reload()
        self.root.update()
        self.assertEqual(self.db.load_receipts.call_args.args, (2, "confirmed", date(2026, 12, 1), date(2026, 12, 31)))
        tab.reset_filters()
        self.root.update()
        self.assertEqual(self.db.load_receipts.call_args.args, (None, None, None, None))
        self.assertEqual((tab.supplier_box.get(), tab.status_box.get(), tab.from_var.get(), tab.to_var.get()), ("Все поставщики", "Все статусы", "", ""))

    def test_bad_period_is_reported_without_a_request(self):
        tab = self.make_receipts([row()])
        calls = self.db.load_receipts.call_count
        tab.from_var.set("вчера")
        tab.reload()
        self.root.update()
        self.assertEqual(self.db.load_receipts.call_count, calls)
        self.assertIn("ДД.ММ.ГГГГ", tab.status["text"])
        tab.from_var.set("31.12.2026")
        tab.to_var.set("01.12.2026")
        self.db.load_receipts.side_effect = dbm.AppError("Начало периода позже его конца.", "invalid")
        tab.reload()
        self.root.update()
        self.assertEqual(tab.status["text"], "Начало периода позже его конца.")

    def test_buttons_follow_the_status(self):
        tab = self.make_receipts([row(id=3, status="draft"), row(id=2, status="confirmed"), row(id=1, status="cancelled")])
        for btn in (tab.open_btn, tab.confirm_btn, tab.cancel_btn):
            self.assertEqual(str(btn["state"]), "disabled")
        expected = {3: ("normal", "normal", "normal"), 2: ("normal", "disabled", "normal"), 1: ("normal", "disabled", "disabled")}
        for receipt_id, states in expected.items():
            self.select(tab, receipt_id)
            self.assertEqual((str(tab.open_btn["state"]), str(tab.confirm_btn["state"]), str(tab.cancel_btn["state"])), states, receipt_id)

    def test_new_and_open_use_the_editor(self):
        tab = self.make_receipts([row(id=3), row(id=2, status="confirmed")])
        tab.new()
        self.assertIsNone(FakeEditor.created[-1].receipt_id)
        tab.editor = None
        self.select(tab, 2)
        tab.open()
        self.assertEqual(FakeEditor.created[-1].receipt_id, 2)
        self.assertEqual(FakeEditor.created[-1].on_saved, tab.reload)
        count = len(FakeEditor.created)
        tab.new()                                                   # окно уже открыто: второе не создаётся
        self.assertEqual(len(FakeEditor.created), count)

    def test_confirm_needs_a_question_and_reports_the_server_answer(self):
        tab = self.make_receipts([row(id=3, status="draft")])
        self.select(tab, 3)
        self.askyesno.return_value = False
        tab.confirm()
        self.assertIn("Остатки товаров увеличатся", self.askyesno.call_args.args[1])
        self.db.confirm_receipt.assert_not_called()
        self.changed.assert_not_called()
        self.askyesno.return_value = True
        self.db.confirm_receipt.return_value = {"receipt_id": 3, "status": "confirmed", "total": D("160"), "duplicate": False}
        tab.confirm()
        self.root.update()
        self.db.confirm_receipt.assert_called_once_with(3)
        self.assertIn("проведена", tab.status["text"])
        self.changed.assert_called_once_with()
        self.db.confirm_receipt.return_value = {"receipt_id": 3, "status": "confirmed", "total": D("160"), "duplicate": True}
        tab.confirm()
        self.root.update()
        self.assertIn("уже была проведена", tab.status["text"])

    def test_confirm_is_not_offered_for_non_drafts(self):
        tab = self.make_receipts([row(id=2, status="confirmed")])
        self.select(tab, 2)
        tab.confirm()
        self.askyesno.assert_not_called()
        self.db.confirm_receipt.assert_not_called()

    def test_confirm_server_refusals_are_shown_and_do_not_mark_products(self):
        tab = self.make_receipts([row(id=3, status="draft")])
        self.select(tab, 3)
        for code in ("RECEIPT_STALE", "RECEIPT_EMPTY", "SUPPLIER_INACTIVE", "PRODUCT_INACTIVE", "RECEIPT_CANCELLED", "INVALID_DOC_DATE"):
            with self.subTest(code):
                self.db.confirm_receipt.side_effect = dbm._api_error(api_error(code, "P0001", "Мука"), "Накладная не проведена")
                tab.confirm()
                self.root.update()
                self.assertEqual(tab.status["text"], dbm.RPC_ERRORS[code][1])
        self.changed.assert_not_called()

    def test_cancel_dialog_reason_and_messages(self):
        tab = self.make_receipts([row(id=3, status="draft"), row(id=2, status="confirmed")])
        self.select(tab, 3)
        tab.cancel()
        dialog = FakeDialog.created[-1]
        self.assertEqual(dialog.keys, ["reason"])
        self.assertEqual(dialog.ok_text, "Отменить накладную")
        self.assertIn("Черновик будет закрыт", dialog.hint)
        for reason in ("", "ab", "я" * 301):
            self.assertIn("Причина", dialog.on_submit({"reason": reason}))
        self.db.cancel_receipt.assert_not_called()
        self.db.cancel_receipt.return_value = {"receipt_id": 3, "status": "cancelled", "duplicate": False, "discarded_draft": True}
        self.assertIsNone(dialog.on_submit({"reason": "ошибка ввода"}))
        self.root.update()
        self.db.cancel_receipt.assert_called_once_with(3, "ошибка ввода")
        self.assertEqual(tab.status["text"], "Черновик накладной №3 отменён.")
        self.changed.assert_called_once_with()
        self.select(tab, 2)
        tab.cancel()
        dialog = FakeDialog.created[-1]
        self.assertIn("приход будет откатан", dialog.hint)
        self.db.cancel_receipt.return_value = {"receipt_id": 2, "status": "cancelled", "duplicate": False, "discarded_draft": False}
        dialog.on_submit({"reason": "возврат поставщику"})
        self.root.update()
        self.assertIn("приход откатан", tab.status["text"])
        self.assertEqual(self.changed.call_count, 2)
        self.db.cancel_receipt.return_value = {"receipt_id": 2, "status": "cancelled", "duplicate": True}
        dialog.on_submit({"reason": "возврат поставщику"})
        self.root.update()
        self.assertIn("уже была отменена", tab.status["text"])

    def test_cancel_is_not_offered_for_cancelled_receipts(self):
        tab = self.make_receipts([row(id=1, status="cancelled")])
        self.select(tab, 1)
        tab.cancel()
        self.assertEqual(FakeDialog.created, [])

    def test_cancel_server_refusals(self):
        tab = self.make_receipts([row(id=2, status="confirmed")])
        self.select(tab, 2)
        for code in ("RECEIPT_CANNOT_CANCEL", "REASON_REQUIRED", "RECEIPT_NOT_FOUND"):
            with self.subTest(code):
                tab.cancel()
                self.db.cancel_receipt.side_effect = dbm._api_error(api_error(code, "P0001", "Мука"), "Накладная не отменена")
                FakeDialog.created[-1].on_submit({"reason": "возврат поставщику"})
                self.root.update()
                self.assertEqual(tab.status["text"], dbm.RPC_ERRORS[code][1].format(details="Мука"))
        self.changed.assert_not_called()

    def test_busy_double_clicks_and_closing(self):
        tab = self.make_receipts([row(id=3)])
        self.select(tab, 3)
        with mock.patch.object(ui_base.threading, "Thread", HeldThread):
            tab.reload()
            self.root.update()
            for btn in (tab.new_btn, tab.reload_btn, tab.apply_btn, tab.reset_btn, tab.open_btn, tab.confirm_btn, tab.cancel_btn):
                self.assertEqual(str(btn["state"]), "disabled")
            tab.reload()
            tab.new()
            tab.open()
            tab.confirm()
            tab.cancel()
            self.assertEqual(len(HeldThread.started), 1)
            self.assertEqual((FakeEditor.created, FakeDialog.created), ([], []))
            HeldThread.started.pop()()
            self.root.update()
            tab.reload()
            tab.destroy()
            HeldThread.started.pop()()
            self.root.update()
        self.assertFalse(self.showerror.called)

    def test_errors(self):
        self.db.load_receipts.side_effect = dbm.AppError("Сессия истекла. Войдите снова.", "auth")
        self.make_receipts([])
        self.auth.assert_called_once_with()
        self.db.load_receipts.side_effect = dbm.AppError(dbm.NO_NETWORK, "network")
        tab = self.make_receipts([])
        self.assertEqual(self.showerror.call_args.args[0], "Нет связи")
        self.assertEqual(tab.status["text"], dbm.NO_NETWORK)


# ============================================================ Редактор накладной
class FakeLineDialog:
    created = []

    def __init__(self, master, title, products, units, on_submit, product_id=None, qty="", unit=None, price="", ok_text="ОК"):
        self.products, self.units, self.on_submit, self.product_id, self.qty, self.unit, self.price, self.ok_text = products, units, on_submit, product_id, qty, unit, price, ok_text
        FakeLineDialog.created.append(self)


class EditorCase(UiCase):
    def setUp(self):
        super().setUp()
        FakeLineDialog.created.clear()
        replace(self, R, "LineDialog", FakeLineDialog)
        self.r_askyesno = self._patch(R.messagebox, "askyesno", return_value=True)
        self.saved, self.closed = mock.Mock(), mock.Mock()
        self.db.load_suppliers.return_value = [supplier(id=1, name="Рынок"), supplier(id=2, name="Оптовик"), supplier(id=3, name="Закрыт", active=False)]
        self.db.load_stock_products.return_value = [product(id=2, name="Яблоки", unit="кг"), product(id=1, name="Мука", unit="кг"), product(id=3, name="Сок", unit="л"),
                                                    product(id=4, name="Старый", unit="кг", active=False)]
        self.db.load_stock_units.return_value = UNITS
        self.db.create_receipt.return_value = {"receipt_id": 5, "status": "draft", "total": D("160"), "duplicate": False}
        self.db.update_receipt_draft.return_value = {"receipt_id": 5, "status": "draft", "total": D("160")}
        self.db.load_receipt.return_value = receipt()

    def make_editor(self, receipt_id=None):
        panel = R.ReceiptEditorPanel(self.root, self.db, self.auth, receipt_id, on_saved=self.saved, on_close=self.closed)
        panel.pack(fill="both", expand=True)
        self.addCleanup(lambda: panel.winfo_exists() and panel.destroy())
        self.root.update()
        return panel

    def add(self, panel, label="Мука (кг)", qty="2", unit="кг", price="80"):
        panel.add_line()
        return FakeLineDialog.created[-1].on_submit({"product": label, "qty": qty, "unit": unit, "unit_price": price})

    def filled(self, with_line=True):
        panel = self.make_editor()
        panel.supplier_var.set("Рынок")
        panel.number_var.set("А-1")
        panel.date_var.set("01.12.2026")
        if with_line:
            self.assertIsNone(self.add(panel))
        return panel

    def create_args(self):
        return self.db.create_receipt.call_args.args


class ReceiptEditorTest(EditorCase):
    # ---------- Открытие и состав ----------
    def test_new_editor_fields_and_lists(self):
        panel = self.make_editor()
        self.assertEqual(panel.supplier_box["values"], ("Рынок", "Оптовик"))              # только активные поставщики
        self.assertEqual(panel.date_var.get(), __import__("datetime").datetime.now().strftime("%d.%m.%Y"))
        self.assertIn("Накладная (новая)", panel.title_label["text"])
        self.assertEqual(panel.total_label["text"], R.TOTAL_PENDING)
        for btn in (panel.add_btn, panel.save_btn, panel.close_btn):
            self.assertEqual(str(btn["state"]), "normal")
        for btn in (panel.edit_btn, panel.remove_btn):
            self.assertEqual(str(btn["state"]), "disabled")
        self.db.load_receipt.assert_not_called()
        panel.add_line()
        names = [p["name"] for p in FakeLineDialog.created[-1].products]
        self.assertEqual(names, ["Мука", "Сок", "Яблоки"])                                  # активные, по алфавиту

    def test_compatible_units_follow_the_product(self):
        by_name = {p["name"]: p for p in (product(id=1, name="Мука", unit="кг"), product(id=3, name="Сок", unit="л"), product(id=5, name="Яйца", unit="шт."),
                                          product(id=6, name="Соль", unit="г"))}
        self.assertEqual(R.compatible_units(by_name["Мука"], UNITS), ["кг", "г"])
        self.assertEqual(R.compatible_units(by_name["Соль"], UNITS), ["г", "кг"])
        self.assertEqual(R.compatible_units(by_name["Сок"], UNITS), ["л", "мл"])
        self.assertEqual(R.compatible_units(by_name["Яйца"], UNITS), ["шт."])

    def test_real_line_dialog_updates_the_units_for_the_chosen_product(self):
        products = [product(id=1, name="Мука", unit="кг"), product(id=3, name="Сок", unit="л")]
        dialog = REAL_LINE_DIALOG(self.root, "Строка", products, UNITS, lambda v: None)
        try:
            self.assertEqual(tuple(dialog.entries["unit"]["values"]), ("кг", "г"))
            dialog.entries["product"].set("Сок (л)")
            dialog.entries["product"].event_generate("<<ComboboxSelected>>")
            self.root.update()
            self.assertEqual(tuple(dialog.entries["unit"]["values"]), ("л", "мл"))
            self.assertEqual(dialog.entries["unit"].get(), "л")
            self.assertEqual(sorted(dialog.entries), ["product", "qty", "unit", "unit_price"])
        finally:
            dialog.destroy()

    # ---------- Строки ----------
    def test_line_validation(self):
        panel = self.make_editor()
        panel.add_line()
        submit = FakeLineDialog.created[-1].on_submit
        base = {"product": "Мука (кг)", "qty": "2", "unit": "кг", "unit_price": "80"}
        cases = {"qty": [("", "Введите количество"), ("0", "больше нуля"), ("-1", "Количество"), ("1,1234567", "не более 6 знаков"), ("abc", "Количество")],
                 "unit_price": [("", "Введите цену"), ("-1", "Цена"), ("1,12345", "не более 4 знаков"), ("1000000000", "слишком большое")],
                 "unit": [("л", "несовместима"), ("шт.", "несовместима")], "product": [("Нет такого (кг)", "Товар не найден")]}
        for key, variants in cases.items():
            for value, expected in variants:
                with self.subTest(key=key, value=value):
                    self.assertIn(expected, submit({**base, key: value}))
        self.assertEqual(panel.lines, [])
        self.assertIsNone(submit({**base, "qty": "0,000001", "unit_price": "0"}))
        self.assertEqual(panel.lines[0]["qty"], D("0.000001"))

    def test_add_edit_remove_and_duplicates(self):
        panel = self.make_editor()
        self.assertIsNone(self.add(panel, "Мука (кг)", "2", "кг", "80"))
        self.assertIsNone(self.add(panel, "Сок (л)", "10", "мл", "0,5"))
        self.assertEqual([(l["product"], l["qty"], l["unit"], l["unit_price"]) for l in panel.lines], [("Мука", D("2"), "кг", D("80")), ("Сок", D("10"), "мл", D("0.5"))])
        self.assertIn("уже есть в накладной", self.add(panel, "Мука (кг)", "1", "кг", "1"))
        self.assertEqual(len(panel.lines), 2)
        panel.tree.selection_set("1")
        self.root.update()
        panel.edit_line()
        dialog = FakeLineDialog.created[-1]
        self.assertEqual((dialog.product_id, dialog.qty, dialog.unit, dialog.price, dialog.ok_text), (3, "10", "мл", "0.5", "Сохранить"))
        self.assertIn("уже есть в накладной", dialog.on_submit({"product": "Мука (кг)", "qty": "1", "unit": "кг", "unit_price": "1"}))
        self.assertIsNone(dialog.on_submit({"product": "Сок (л)", "qty": "12", "unit": "мл", "unit_price": "0,5"}))
        self.assertEqual(panel.lines[1]["qty"], D("12"))
        panel.tree.selection_set("0")
        self.root.update()
        panel.remove_line()
        self.assertEqual([l["product"] for l in panel.lines], ["Сок"])

    def test_limit_of_100_lines(self):
        products = [product(id=i, name=f"Товар {i:03d}", unit="кг") for i in range(1, 102)]
        self.db.load_stock_products.return_value = products
        panel = self.make_editor()
        for i in range(1, 101):
            self.assertIsNone(self.add(panel, f"Товар {i:03d} (кг)", "1", "кг", "1"))
        self.assertEqual(len(panel.lines), 100)
        self.assertIn("Не больше 100 строк", self.add(panel, "Товар 101 (кг)", "1", "кг", "1"))
        self.assertEqual(len(panel.lines), 100)

    def test_without_active_products_the_dialog_is_not_opened(self):
        self.db.load_stock_products.return_value = [product(id=4, name="Старый", unit="кг", active=False)]
        panel = self.make_editor()
        panel.add_line()
        self.assertEqual(FakeLineDialog.created, [])
        self.assertIn("Нет активных товаров", panel.status["text"])

    # ---------- Проверка формы до запроса ----------
    def test_form_is_checked_before_any_request(self):
        panel = self.make_editor()
        panel.save()
        self.assertEqual(panel.status["text"], "Выберите поставщика.")
        panel.supplier_var.set("Рынок")
        panel.save()
        self.assertEqual(panel.status["text"], "Добавьте хотя бы одну строку.")
        self.add(panel)
        for var, value, expected in ((panel.date_var, "вчера", "ДД.ММ.ГГГГ"), (panel.number_var, "я" * 41, "Номер документа"), (panel.comment_var, "я" * 501, "Комментарий")):
            old = var.get()
            var.set(value)
            panel.save()
            self.assertIn(expected, panel.status["text"])
            var.set(old)
        self.db.create_receipt.assert_not_called()

    # ---------- Создание и итог сервера ----------
    def test_create_sends_the_planned_arguments_and_shows_the_server_total(self):
        panel = self.filled()
        self.assertEqual(panel.total_label["text"], R.TOTAL_PENDING)
        panel.save()
        self.root.update()
        key, supplier_id, number, date_text, comment, lines = self.create_args()
        self.assertIsInstance(key, uuid.UUID)
        self.assertEqual((supplier_id, number, date_text, comment), (1, "А-1", "01.12.2026", ""))
        self.assertEqual(lines, [{"product_id": 1, "qty": D("2"), "unit": "кг", "unit_price": D("80")}])
        self.db.update_receipt_draft.assert_not_called()
        self.db.load_receipt.assert_called_once_with(5)
        self.saved.assert_called_once_with()
        self.assertEqual(panel.receipt_id, 5)
        self.assertEqual(panel.status["text"], "Черновик накладной №5 сохранён.")
        self.assertEqual(panel.total, D("160"))
        self.assertIn("160 ₸", panel.total_label["text"])
        self.assertIn("рассчитан сервером", panel.total_label["text"])
        values = panel.tree.item("0", "values")
        self.assertEqual(values[4], "160")                                     # сумма строки — серверная
        self.assertEqual(values[5], "2 кг, 80 ₸ за кг")
        self.assertIn("№5", panel.title_label["text"])
        self.assertFalse(panel.is_dirty())

    def test_total_is_never_calculated_on_the_client(self):
        panel = self.filled()
        self.assertIsNone(panel.total)
        self.assertEqual(panel.tree.item("0", "values")[4], "—")
        self.assertEqual(panel.tree.item("0", "values")[5], "—")
        source = (ROOT / "ui_warehouse_receipts.py").read_text(encoding="utf-8")
        for needle in ("sum(", "* line", "qty *", "qty\"] *", "unit_price\"] *", "reduce("):
            self.assertNotIn(needle, source)
        panel.save()
        self.root.update()
        self.add(panel, "Сок (л)", "1", "л", "1")                              # новая строка: итог снова неизвестен до сохранения
        self.assertIsNone(panel.total)
        self.assertEqual(panel.total_label["text"], R.TOTAL_PENDING)
        self.assertEqual(panel.tree.item("1", "values")[4], "—")
        self.assertEqual(panel.tree.item("0", "values")[4], "160")             # прежняя строка сохраняет серверную сумму

    def test_after_creation_the_editor_updates_by_receipt_id(self):
        panel = self.filled()
        panel.save()
        self.root.update()
        self.add(panel, "Сок (л)", "1", "л", "1")
        self.db.load_receipt.return_value = receipt(lines=[raw_line(), raw_line(product_id=3, product="Сок", unit="л", qty=1, unit_price=1, line_total=1, qty_storage=1,
                                                                                storage_unit="л", price_storage=1)], total=161)
        panel.save()
        self.root.update()
        self.assertEqual(self.db.create_receipt.call_count, 1)
        args = self.db.update_receipt_draft.call_args.args
        self.assertEqual(args[0], 5)
        self.assertEqual(len(args), 6)                                          # нет ключа повторной отправки
        self.assertEqual(len(args[5]), 2)
        self.assertEqual(panel.total, D("161"))
        self.assertEqual(self.saved.call_count, 2)

    def test_duplicate_answer_is_explained(self):
        panel = self.filled()
        self.db.create_receipt.return_value = {"receipt_id": 5, "status": "draft", "total": D("160"), "duplicate": True}
        panel.save()
        self.root.update()
        self.assertIn("уже была сохранена ранее", panel.status["text"])

    # ---------- Ключ повторной отправки ----------
    def test_same_key_for_an_unchanged_retry_and_new_key_after_a_change(self):
        panel = self.filled()
        self.db.create_receipt.side_effect = dbm.AppError("Некорректные данные. Проверьте заполнение полей.", "invalid")
        panel.save()
        self.root.update()
        first = self.create_args()[0]
        panel.save()
        self.root.update()
        self.assertEqual(self.create_args()[0], first)                          # форма не менялась: тот же ключ
        panel.comment_var.set("изменили комментарий")
        panel.save()
        self.root.update()
        second = self.create_args()[0]
        self.assertNotEqual(second, first)                                      # форма изменилась: новый ключ
        panel.save()
        self.root.update()
        self.assertEqual(self.create_args()[0], second)
        self.add(panel, "Сок (л)", "1", "л", "1")
        panel.save()
        self.root.update()
        self.assertNotEqual(self.create_args()[0], second)                      # изменились строки: снова новый ключ
        self.r_askyesno.assert_not_called()

    def test_network_failure_keeps_the_key_and_does_not_ask_for_an_identical_retry(self):
        panel = self.filled()
        self.db.create_receipt.side_effect = dbm.AppError(dbm.NO_NETWORK, "network")
        panel.save()
        self.root.update()
        first = self.create_args()[0]
        self.assertEqual(panel.unconfirmed, first)
        self.assertEqual(self.showerror.call_args.args[0], "Нет связи")
        self.db.create_receipt.side_effect = None
        panel.save()
        self.root.update()
        self.assertEqual(self.create_args()[0], first)                          # повтор той же попытки — тот же ключ, без вопросов
        self.r_askyesno.assert_not_called()
        self.assertEqual(panel.receipt_id, 5)
        self.assertIsNone(panel.unconfirmed)

    def test_changed_form_after_an_unknown_result_shows_the_warning(self):
        panel = self.filled()
        self.db.create_receipt.side_effect = dbm.AppError(dbm.NO_NETWORK, "network")
        panel.save()
        self.root.update()
        first = self.create_args()[0]
        calls = self.db.create_receipt.call_count
        panel.comment_var.set("правка после обрыва")
        self.db.create_receipt.side_effect = None
        self.r_askyesno.return_value = False
        panel.save()
        self.root.update()
        self.r_askyesno.assert_called_once()
        title, text = self.r_askyesno.call_args.args[:2]
        self.assertEqual(title, R.UNCONFIRMED_TITLE)
        self.assertIn("могла сохраниться", text)
        self.assertEqual(self.db.create_receipt.call_count, calls)              # отказались — ничего не отправлено
        self.assertEqual(panel.unconfirmed, first)
        self.r_askyesno.return_value = True
        panel.save()
        self.root.update()
        self.assertEqual(self.db.create_receipt.call_count, calls + 1)
        self.assertNotEqual(self.create_args()[0], first)
        self.assertIsNone(panel.unconfirmed)

    def test_server_refusal_clears_the_unknown_result(self):
        panel = self.filled()
        self.db.create_receipt.side_effect = dbm.AppError(dbm.NO_NETWORK, "network")
        panel.save()
        self.root.update()
        self.assertIsNotNone(panel.unconfirmed)
        self.db.create_receipt.side_effect = dbm.AppError("Поставщик не найден. Обновите список.", "invalid")
        panel.save()
        self.root.update()
        self.assertIsNone(panel.unconfirmed)                                    # сервер ответил отказом: накладной с этим ключом нет
        panel.comment_var.set("правка")
        panel.save()
        self.r_askyesno.assert_not_called()

    # ---------- Повторные нажатия и закрытие ----------
    def test_double_click_sends_one_request(self):
        panel = self.filled()
        with mock.patch.object(ui_base.threading, "Thread", HeldThread):
            panel.save()
            self.root.update()
            self.assertTrue(panel.busy)
            self.assertEqual(str(panel.save_btn["state"]), "disabled")
            self.assertEqual(str(panel.add_btn["state"]), "disabled")
            self.assertEqual(str(panel.close_btn["state"]), "disabled")
            panel.save()
            panel.save()
            panel.add_line()
            self.assertEqual(len(HeldThread.started), 1)
            HeldThread.started.pop()()
            self.root.update()
            HeldThread.started.pop()()                                          # загрузка итога после создания
            self.root.update()
        self.assertEqual(self.db.create_receipt.call_count, 1)
        self.assertFalse(panel.busy)

    def test_closing_during_a_request(self):
        panel = self.filled()
        with mock.patch.object(ui_base.threading, "Thread", HeldThread):
            panel.save()
            self.root.update()
            self.assertFalse(panel.request_close())                             # окно ждёт ответа
            self.closed.assert_not_called()
            self.assertIn("Дождитесь", panel.status["text"])
            panel.destroy()                                                     # окно уничтожено принудительно
            HeldThread.started.pop()()
            self.root.update()
        self.assertFalse(self.showerror.called)
        self.saved.assert_not_called()                                          # ответ после закрытия игнорируется

    def test_close_with_unsaved_changes_asks_and_after_save_does_not(self):
        panel = self.make_editor()
        self.assertTrue(panel.request_close())                                  # ничего не менялось
        self.closed.assert_called_once_with()
        self.closed.reset_mock()
        self.add(panel)
        self.r_askyesno.return_value = False
        self.assertFalse(panel.request_close())
        self.closed.assert_not_called()
        self.r_askyesno.return_value = True
        self.assertTrue(panel.request_close())
        self.closed.assert_called_once_with()
        panel.supplier_var.set("Рынок")
        self.closed.reset_mock()
        self.r_askyesno.reset_mock()
        panel.save()
        self.root.update()
        self.assertTrue(panel.request_close())
        self.r_askyesno.assert_not_called()

    def test_real_window_closes_through_its_protocol(self):
        window = R.ReceiptEditor(self.root, self.db, self.auth, None)
        self.root.update()
        self.assertTrue(window.winfo_exists())
        window.panel.request_close()
        self.assertFalse(window.winfo_exists())

    # ---------- Только чтение ----------
    def test_confirmed_and_cancelled_receipts_are_read_only(self):
        for status, reason in (("confirmed", None), ("cancelled", "возврат поставщику")):
            with self.subTest(status):
                self.db.load_receipt.return_value = receipt(status=status, cancel_reason=reason)
                panel = self.make_editor(5)
                self.assertEqual(panel.status_code, status)
                for btn in (panel.add_btn, panel.edit_btn, panel.remove_btn, panel.save_btn):
                    self.assertEqual(str(btn["state"]), "disabled")
                for widget in (panel.number_entry, panel.date_entry, panel.comment_entry, panel.supplier_box):
                    self.assertEqual(str(widget["state"]), "disabled")
                self.assertIn("только чтение", panel.title_label["text"])
                self.assertEqual(panel.reason_label["text"], f"Причина отмены: {reason}" if reason else "")
                self.assertEqual(len(panel.tree.get_children()), 1)
                self.assertIn("160", panel.total_label["text"])
                panel.add_line()
                panel.edit_line()
                panel.remove_line()
                panel.save()
                self.assertEqual(FakeLineDialog.created, [])
                self.db.update_receipt_draft.assert_not_called()
                self.db.create_receipt.assert_not_called()
                self.assertFalse(panel.is_dirty())
                self.assertTrue(panel.request_close())
                panel.destroy()

    def test_draft_opens_for_editing(self):
        panel = self.make_editor(5)
        self.db.load_receipt.assert_called_with(5)
        self.assertEqual((panel.supplier_var.get(), panel.number_var.get(), panel.date_var.get()), ("Рынок", "А-1", "01.12.2026"))
        self.assertEqual(str(panel.save_btn["state"]), "normal")
        self.assertEqual(str(panel.supplier_box["state"]), "readonly")
        self.assertEqual(panel.tree.item("0", "values"), ("Мука", "2", "кг", "80", "160", "2 кг, 80 ₸ за кг"))
        self.assertFalse(panel.is_dirty())
        panel.comment_var.set("правка")
        self.assertTrue(panel.is_dirty())

    def test_inactive_supplier_of_a_loaded_receipt_is_still_shown(self):
        self.db.load_receipt.return_value = receipt(supplier="Закрыт", supplier_id=3)
        panel = self.make_editor(5)
        self.assertIn("Закрыт", panel.supplier_box["values"])
        self.assertEqual(panel.supplier_var.get(), "Закрыт")

    def test_update_of_a_receipt_that_became_read_only_is_reported_and_reloaded(self):
        panel = self.make_editor(5)
        panel.comment_var.set("правка")
        self.db.update_receipt_draft.side_effect = dbm._api_error(api_error("RECEIPT_NOT_DRAFT", "P0001", "confirmed"), "Накладная не сохранена")
        self.db.load_receipt.return_value = receipt(status="confirmed")
        panel.save()
        self.root.update()
        self.assertEqual(panel.status_code, "confirmed")
        self.assertEqual(str(panel.save_btn["state"]), "disabled")
        self.assertIn("только чтение", panel.title_label["text"])

    # ---------- Ошибки сервера ----------
    def test_server_errors_on_save_are_shown_as_plain_texts(self):
        panel = self.filled()
        for code in ("INVALID_LINE", "UNIT_MISMATCH", "INVALID_DOC_DATE", "SUPPLIER_NOT_FOUND", "IDEMPOTENCY_KEY_REUSED", "UNKNOWN_UNIT", "INVALID_DATA"):
            with self.subTest(code):
                self.db.create_receipt.side_effect = dbm._api_error(api_error(code, "22023", "x"), "Накладная не сохранена")
                panel.save()
                self.root.update()
                self.assertEqual(panel.status["text"], dbm.RPC_ERRORS[code][1])
                self.assertNotRegex(panel.status["text"], r"22023|[A-Z_]{6,}")

    def test_auth_and_load_errors(self):
        self.db.load_suppliers.side_effect = dbm.AppError("Сессия истекла. Войдите снова.", "auth")
        panel = self.make_editor()
        self.auth.assert_called_once_with()
        self.assertEqual(str(panel.save_btn["state"]), "disabled")             # без данных сохранять нельзя


# ============================================================ Обновление вкладки товаров и загрузка вкладок при показе
class TabsIntegrationTest(UiCase):
    def setUp(self):
        super().setUp()
        self.db.probe_warehouse.return_value = {"19": True, "20": True, "21": True}
        self.db.load_suppliers.return_value = [supplier(id=1)]
        self.db.load_receipts.return_value = [row(id=3, status="draft")]

    def make_panel(self):
        panel = W.WarehousePanel(self.root, self.db, self.auth)
        panel.pack(fill="both", expand=True)
        self.addCleanup(lambda: panel.winfo_exists() and panel.destroy())
        self.root.update()
        return panel

    def show(self, panel, tab):
        panel.notebook.select(tab)
        self.root.update()

    def test_suppliers_and_receipts_are_read_on_first_show_not_on_opening_the_section(self):
        panel = self.make_panel()
        self.assertEqual(self.db.load_stock_products.call_count, 1)             # первая вкладка читает сразу
        self.db.load_suppliers.assert_not_called()
        self.db.load_receipts.assert_not_called()
        self.show(panel, panel.suppliers_tab)
        self.assertEqual(self.db.load_suppliers.call_count, 1)
        self.db.load_receipts.assert_not_called()
        self.show(panel, panel.receipts_tab)
        self.assertEqual(self.db.load_receipts.call_count, 1)
        calls = self.db.load_suppliers.call_count
        self.show(panel, panel.products_tab)
        self.show(panel, panel.suppliers_tab)
        self.show(panel, panel.receipts_tab)
        self.assertEqual(self.db.load_receipts.call_count, 1)                   # повторный показ не читает данные снова
        self.assertEqual(self.db.load_suppliers.call_count, calls)

    def test_products_are_reread_on_the_next_show_after_confirm_and_cancel(self):
        panel = self.make_panel()
        self.show(panel, panel.receipts_tab)
        receipts = panel.receipts_tab
        receipts.tree.selection_set("3")
        self.root.update()
        products_calls = self.db.load_stock_products.call_count
        self.assertFalse(panel.products_tab.stale)
        self.db.confirm_receipt.return_value = {"receipt_id": 3, "status": "confirmed", "total": D("160"), "duplicate": False}
        receipts.confirm()
        self.root.update()
        self.assertTrue(panel.products_tab.stale)
        self.assertEqual(self.db.load_stock_products.call_count, products_calls)  # пока вкладка не показана, повторного чтения нет
        self.show(panel, panel.products_tab)
        self.assertEqual(self.db.load_stock_products.call_count, products_calls + 1)
        self.assertFalse(panel.products_tab.stale)
        self.show(panel, panel.receipts_tab)
        self.show(panel, panel.products_tab)
        self.assertEqual(self.db.load_stock_products.call_count, products_calls + 1)   # без новой отметки — без чтения
        # отмена проведённой накладной тоже помечает товары
        self.db.load_receipts.return_value = [row(id=3, status="confirmed")]
        self.show(panel, panel.receipts_tab)
        receipts.reload()
        self.root.update()
        receipts.tree.selection_set("3")
        self.root.update()
        receipts.cancel()
        self.db.cancel_receipt.return_value = {"receipt_id": 3, "status": "cancelled", "duplicate": False, "discarded_draft": False}
        FakeDialog.created[-1].on_submit({"reason": "возврат поставщику"})
        self.root.update()
        self.assertTrue(panel.products_tab.stale)
        self.show(panel, panel.products_tab)
        self.assertEqual(self.db.load_stock_products.call_count, products_calls + 2)

    def test_a_refused_confirmation_does_not_mark_products(self):
        panel = self.make_panel()
        self.show(panel, panel.receipts_tab)
        panel.receipts_tab.tree.selection_set("3")
        self.root.update()
        self.db.confirm_receipt.side_effect = dbm._api_error(api_error("RECEIPT_STALE", "P0001", "Мука"), "Накладная не проведена")
        panel.receipts_tab.confirm()
        self.root.update()
        self.assertFalse(panel.products_tab.stale)

    def test_a_busy_products_tab_stays_marked(self):
        panel = self.make_panel()
        self.show(panel, panel.receipts_tab)
        panel.products_tab.mark_stale()
        with mock.patch.object(ui_base.threading, "Thread", HeldThread):
            panel.products_tab.reload()
            self.root.update()
            self.assertTrue(panel.products_tab.busy)
            self.show(panel, panel.products_tab)
            self.assertTrue(panel.products_tab.stale)                           # запрос уже идёт: отметка остаётся до следующего показа
            HeldThread.started.pop()()
            self.root.update()

    def test_the_remaining_tabs_are_still_placeholders(self):
        panel = self.make_panel()
        nb = panel.notebook
        self.assertEqual([nb.tab(i, "text") for i in range(6)], ["Товары и остатки", "Поставщики", "Поступления", "Технологические карты", "Движения", "Инвентаризация"])
        self.assertEqual([nb.tab(i, "state") for i in range(6)], ["normal"] * 5 + ["disabled"])
        self.assertIsInstance(panel.suppliers_tab, W.SuppliersTab)
        self.assertIsInstance(panel.receipts_tab, W.ReceiptsTab)
        self.assertIsInstance(panel.recipes_tab, W.RecipesTab)               # этап D
        self.assertIsInstance(panel.movements_tab, W.MovementsTab)           # этап E
        self.assertIn("появится позже", " ".join(all_texts(nb.nametowidget(nb.tabs()[5]))).lower())     # «Инвентаризация» — после миграции 22


# ============================================================ Сверка с SQL (чтение файлов миграций 19 и 20)
class ReceiptsSqlContractTest(unittest.TestCase):
    def used_params(self):
        db, rpc = make_db({"admin_receipts_list": [], "admin_receipt_get": raw_receipt(), "admin_create_receipt": {"receipt_id": 1, "status": "draft", "total": 0, "duplicate": False},
                           "admin_update_receipt_draft": {"receipt_id": 1, "status": "draft", "total": 0},
                           "admin_confirm_receipt": {"receipt_id": 1, "status": "confirmed", "total": 0, "duplicate": False},
                           "admin_cancel_receipt": {"receipt_id": 1, "status": "cancelled", "duplicate": False}})
        db.load_receipts(1, "draft", date(2026, 1, 1), date(2026, 2, 1))
        db.load_receipt(1)
        db.create_receipt(uuid.uuid4(), 1, "А", "01.01.2026", "", [line()])
        db.update_receipt_draft(1, 1, "А", "01.01.2026", "", [line()])
        db.confirm_receipt(1)
        db.cancel_receipt(1, "причина")
        return {name: params for name, params in rpc.calls}

    def test_rpc_names_and_parameters_match_the_migration(self):
        used = self.used_params()
        self.assertEqual(set(used), {"admin_receipts_list", "admin_receipt_get", "admin_create_receipt", "admin_update_receipt_draft", "admin_confirm_receipt", "admin_cancel_receipt"})
        for name, params in used.items():
            with self.subTest(name):
                allowed, required = sql_params(SQL20, name)
                self.assertTrue(set(params) <= allowed, f"{name}: лишние {set(params) - allowed}")
                self.assertTrue(required <= set(params), f"{name}: нет обязательных {required - set(params)}")
        self.assertEqual(sql_params(SQL20, "admin_receipts_list")[1], set())            # все параметры списка необязательны (default)

    def test_line_keys_and_limits(self):
        norm = func_text(SQL20, "_receipt_norm_lines")
        self.assertEqual(set(re.findall(r"_json_\w+\(e, '(\w+)'", norm)), {"product_id", "qty", "unit", "unit_price"})
        self.assertIn("jsonb_array_length(p_lines) not between 1 and 100", norm)
        self.assertEqual(dbm.MAX_RECEIPT_LINES, 100)
        self.assertIn("_json_text(e, 'unit', 10)", norm)
        self.assertEqual(dbm.MAX_UNIT_CODE, 10)
        self.assertIn("v_qty <= 0 or v_price < 0", norm)
        scales = re.search(r"_scale_ok\(v_qty, (\d+)\) or not public\._scale_ok\(v_price, (\d+)\)", norm)
        self.assertEqual((int(scales.group(1)), int(scales.group(2))), (dbm.RECEIPT_QTY_PLACES, dbm.RECEIPT_PRICE_PLACES))
        self.assertIn("_json_num(e, 'qty', -1000000000, 1000000000)", norm)
        self.assertIn("_json_num(e, 'unit_price', -1000000000, 1000000000)", norm)
        self.assertIn("duplicate product", func_text(SQL20, "_receipt_set_lines"))
        self.assertIn("unique (receipt_id, product_id)", SQL20)

    def test_header_limits_and_date_window(self):
        table = SQL20.split("create table public.stock_receipts (")[1].split(");")[0]
        self.assertIn(f"length(doc_number) <= {dbm.MAX_DOC_NUMBER}", table)
        self.assertIn(f"length(comment) <= {dbm.MAX_RECEIPT_COMMENT}", table)
        self.assertIn("length(cancel_reason) <= 300", table)
        create = func_text(SQL20, "admin_create_receipt")
        self.assertIn(f"length(coalesce(p_doc_number, '')) > {dbm.MAX_DOC_NUMBER}", create)
        self.assertIn(f"length(coalesce(p_comment, '')) > {dbm.MAX_RECEIPT_COMMENT}", create)
        self.assertIn("v_date > current_date + 1 or v_date < current_date - 366", create)     # диапазон проверяет сервер, клиент — только формат
        self.assertIn("coalesce(p_doc_date, r.doc_date)", func_text(SQL20, "admin_update_receipt_draft"))
        self.assertIn("v_date date := coalesce(p_doc_date, current_date)", create)
        self.assertIn("'IDEMPOTENCY_KEY_REUSED'", create)

    def test_statuses_list_limit_and_order(self):
        listing = func_text(SQL20, "admin_receipts_list")
        self.assertEqual(tuple(re.findall(r"'(\w+)'", re.search(r"p_status not in \(([^)]*)\)", listing).group(1))), dbm.RECEIPT_STATUSES)
        self.assertIn("order by r.id desc limit least(greatest(coalesce(p_limit, 100), 1), 500)", listing)       # новые первыми, не больше 500
        self.assertIn("order by (x ->> 'id')::bigint desc", listing)
        self.assertLessEqual(dbm.RECEIPT_LIST_LIMIT, 500)
        self.assertIn("p_limit integer default 100", SQL20)
        self.assertIn("status in ('draft', 'confirmed', 'cancelled')", SQL20)
        self.assertEqual(set(STATUS_LABELS_KEYS()), set(dbm.RECEIPT_STATUSES))

    def test_answers_contain_the_fields_the_screen_uses(self):
        listing = func_text(SQL20, "admin_receipts_list")
        for field in ("id", "supplier_id", "supplier", "doc_number", "doc_date", "status", "total", "created_at", "confirmed_at"):
            self.assertIn(f"'{field}'", listing)
        get = func_text(SQL20, "admin_receipt_get")
        for field in ("id", "supplier_id", "supplier", "doc_number", "doc_date", "comment", "status", "total", "cancel_reason", "lines", "product_id", "product", "qty", "unit",
                      "unit_price", "line_total", "qty_storage", "storage_unit", "price_storage"):
            self.assertIn(f"'{field}'", get)
        self.assertIn("'duplicate'", func_text(SQL20, "admin_create_receipt"))
        self.assertIn("'duplicate'", func_text(SQL20, "admin_confirm_receipt"))
        self.assertIn("'discarded_draft'", func_text(SQL20, "admin_cancel_receipt"))
        update = func_text(SQL20, "admin_update_receipt_draft")
        self.assertNotIn("'duplicate'", update)

    def test_lifecycle_rules_the_screen_relies_on(self):
        confirm = func_text(SQL20, "admin_confirm_receipt")
        for code in ("RECEIPT_EMPTY", "SUPPLIER_INACTIVE", "PRODUCT_INACTIVE", "RECEIPT_STALE", "RECEIPT_CANCELLED", "INVALID_DOC_DATE"):
            self.assertIn(f"'{code}'", confirm)
        cancel = func_text(SQL20, "admin_cancel_receipt")
        for code in ("REASON_REQUIRED", "RECEIPT_CANNOT_CANCEL"):
            self.assertIn(f"'{code}'", cancel)
        self.assertIn("length(v_reason) < 3 or length(v_reason) > 300", cancel)
        self.assertIn("r.status <> 'draft'", func_text(SQL20, "admin_update_receipt_draft"))
        for name in ("admin_create_receipt", "admin_update_receipt_draft", "admin_confirm_receipt", "admin_cancel_receipt", "admin_receipt_get", "admin_receipts_list"):
            self.assertIn("perform public._require_admin();", func_text(SQL20, name))
        for code in ("RECEIPT_STALE", "RECEIPT_EMPTY", "SUPPLIER_INACTIVE", "PRODUCT_INACTIVE", "RECEIPT_CANCELLED", "RECEIPT_CANNOT_CANCEL", "RECEIPT_NOT_DRAFT",
                     "RECEIPT_NOT_FOUND", "INVALID_DOC_DATE", "IDEMPOTENCY_KEY_REUSED"):
            self.assertIn(code, dbm.RPC_ERRORS)


def STATUS_LABELS_KEYS():
    return list(R.STATUS_LABELS)


# ============================================================ Границы этапа
class StageCBoundariesTest(unittest.TestCase):
    def test_no_later_stage_calls(self):
        for path in ("db.py", "ui_warehouse.py", "ui_warehouse_receipts.py"):
            source = (ROOT / path).read_text(encoding="utf-8")
            for needle in ("stock_check_items", "admin_stock_adjust", "admin_create_count",
                           "admin_add_unit", "admin_delete_stock_category"):
                self.assertNotIn(needle, source, f"{path}: {needle}")

    def test_other_screens_do_not_touch_receipts(self):
        for name in ("ui_order.py", "ui_orders.py", "ui_admin_panels.py", "ui_kitchen.py", "ui_kitchen_menu.py", "ui_shell.py", "main.py"):
            source = (ROOT / name).read_text(encoding="utf-8")
            for needle in ("load_receipts", "create_receipt", "confirm_receipt", "ReceiptsTab", "ReceiptEditor", "SuppliersTab"):
                self.assertNotIn(needle, source, f"{name}: {needle}")

    def test_probe_features_is_unchanged(self):
        db, rpc = make_db()
        self.assertEqual(list(db.probe_features()), ["10 Удаление заказов", "11 Надбавка 10% и аннулирование", "12 Кассовые смены", "13 Управление сотрудниками",
                                                      "14 Отчёты и категории", "16 Категории меню"])

    def test_no_confirm_in_the_editor_and_no_new_module_cycles(self):
        source = (ROOT / "ui_warehouse_receipts.py").read_text(encoding="utf-8")
        self.assertNotIn("confirm_receipt", source)                              # «Провести» — только в списке
        self.assertNotIn("Сохранить и провести", source)
        self.assertNotIn("import ui_warehouse\n", source)
        self.assertNotIn("from ui_warehouse import", source)
        import subprocess
        import tempfile
        for module in ("ui_warehouse_receipts", "ui_warehouse", "db", "ui_shell"):
            with tempfile.TemporaryDirectory() as tmp:
                result = subprocess.run([sys.executable, "-E", "-c", f"import sys; sys.path.insert(0, {str(ROOT)!r}); import {module}"], cwd=tmp,
                                        capture_output=True, text=True, timeout=60)
                self.assertEqual(result.returncode, 0, f"{module}: {result.stderr}")

    def test_the_confirm_button_exists_only_in_the_list(self):
        source = (ROOT / "ui_warehouse.py").read_text(encoding="utf-8")
        self.assertEqual(source.count("self.db.confirm_receipt("), 1)
        self.assertEqual(source.count('text="Провести"'), 1)


if __name__ == "__main__":
    unittest.main()
