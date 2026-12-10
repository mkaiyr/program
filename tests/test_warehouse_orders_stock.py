"""Этап F раздела «Склад» (docs/WAREHOUSE_UI_IMPLEMENTATION_PLAN.md, раздел 20): касса и заказы.

Что делает сервер сам (миграция 21, триггеры): списание при оформлении, автовозврат при аннулировании до начала приготовления. Клиент этого не дублирует:
здесь проверяется только показ ответа сервера — нехватка продуктов при оформлении, пояснение после аннулирования, возврат продуктов администратором.

Запуск из папки проекта:  python3.12 -m unittest discover -s tests -p "test_warehouse_orders_stock.py" -v
Без подключения к Supabase и к любой базе. Группа «сверка с SQL» только читает файл миграции 21.
"""

import re
import sys
import unittest
import uuid
from decimal import Decimal
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

import httpx  # noqa: E402

import db as dbm  # noqa: E402
import ui_order  # noqa: E402
import ui_orders  # noqa: E402
from _tk import get_root  # noqa: E402
from test_cashier_cart import FakeDB  # noqa: E402
from test_warehouse_products import FakeDialog, HeldThread, SyncThread, api_error, func_text, make_db, product, sql_params  # noqa: E402

D = Decimal
SQL21 = (ROOT / "sql" / "21_recipes_and_sales.sql").read_text(encoding="utf-8")
KEY = uuid.UUID("12345678-1234-5678-1234-567812345678")


def info(**fields):
    data = {"order_id": 5, "deducted": True, "warning": None, "auto_cancelled": False, "voided": True, "cooking_started": False, "manual_required": False}
    data.update(fields)
    return data


# ============================================================ Слой БД
class OrderStockDbTest(unittest.TestCase):
    def test_order_stock_info_params_and_shape(self):
        db, rpc = make_db({"order_stock_info": info(warning={"no_recipe": ["Чай"]})})
        data = db.load_order_stock_info(5)
        self.assertEqual(rpc.calls, [("order_stock_info", {"p_order_id": 5})])
        self.assertEqual(data["warning"], {"no_recipe": ["Чай"]})
        bad = [None, [], {}, info(order_id=6), info(voided="да"), info(manual_required=None), info(warning="x"), {k: v for k, v in info().items() if k != "deducted"}]
        for answer in bad:
            db, _ = make_db({"order_stock_info": answer})
            with self.subTest(answer=str(answer)[:40]), self.assertRaises(dbm.AppError) as ctx:
                db.load_order_stock_info(5)
            self.assertIn("неожиданный ответ", str(ctx.exception))

    def test_return_payload_is_exact(self):
        db, rpc = make_db({"stock_return_selected": {"order_id": 5, "duplicate": False}})
        result = db.return_stock(KEY, 5, 3, " 0,5 ", "  Не использовано  ")
        self.assertEqual(rpc.calls, [("stock_return_selected", {"p_order_id": 5, "p_op_key": str(KEY), "p_lines": [{"product_id": 3, "qty": 0.5}], "p_reason": "Не использовано"})])
        self.assertEqual(result, {"order_id": 5, "duplicate": False})
        db, _ = make_db({"stock_return_selected": {"order_id": 5, "duplicate": True}})
        self.assertTrue(db.return_stock(KEY, 5, 3, "1", "Причина")["duplicate"])

    def test_return_boundaries_are_checked_before_any_request(self):
        db, rpc = make_db({"stock_return_selected": {"order_id": 5, "duplicate": False}})
        for qty, reason in (("", "Причина"), ("0", "Причина"), ("-1", "Причина"), ("x", "Причина"), ("0,0000001", "Причина"), ("1000000000", "Причина"), ("1", ""), ("1", "ab"), ("1", "я" * 301)):
            with self.subTest(qty=qty, reason=reason[:4]), self.assertRaises(dbm.AppError):
                db.return_stock(KEY, 5, 3, qty, reason)
        self.assertEqual(rpc.calls, [])

    def test_bad_return_answers_are_rejected(self):
        for answer in (None, [], {}, {"order_id": 6, "duplicate": False}, {"order_id": 5, "duplicate": "no"}, {"order_id": 5}):
            db, _ = make_db({"stock_return_selected": answer})
            with self.subTest(answer=answer), self.assertRaises(dbm.AppError):
                db.return_stock(KEY, 5, 3, "1", "Причина")

    def test_server_errors_are_plain_texts(self):
        db, _ = make_db({"stock_return_selected": api_error("RETURN_EXCEEDS", "P0001", "Мука: можно вернуть не больше 2")})
        with self.assertRaises(dbm.AppError) as ctx:
            db.return_stock(KEY, 5, 3, "5", "Причина")
        self.assertEqual(str(ctx.exception), "Нельзя вернуть больше, чем списано: Мука: можно вернуть не больше 2.")
        for code in ("ORDER_NOT_FOUND", "PRODUCT_NOT_FOUND", "REASON_REQUIRED", "INVALID_LINE", "IDEMPOTENCY_KEY_REUSED", "ADMIN_REQUIRED"):
            with self.subTest(code):
                db, _ = make_db({"stock_return_selected": api_error(code, "P0002", "")})
                with self.assertRaises(dbm.AppError) as ctx:
                    db.return_stock(KEY, 5, 3, "1", "Причина")
                self.assertIn(code, dbm.RPC_ERRORS)
                self.assertNotRegex(str(ctx.exception), r"P000\d|[A-Z_]{6,}")

    def test_missing_and_network_for_both_methods(self):
        calls = {"order_stock_info": lambda d: d.load_order_stock_info(5), "stock_return_selected": lambda d: d.return_stock(KEY, 5, 3, "1", "Причина")}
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

    def test_create_order_request_is_unchanged_and_shortage_names_the_products(self):
        db = dbm.Database.__new__(dbm.Database)
        db.client = mock.MagicMock()
        db.client.rpc.return_value.execute.return_value.data = {"order_id": 9, "subtotal": 100, "service_amount": 10, "total": 110}
        db.create_order(KEY, [(1, 2, D("50"))], D("110"))
        db.client.rpc.assert_called_with("place_order", {"p_client_request_id": str(KEY), "p_items": [{"menu_item_id": 1, "quantity": 2, "expected_price": "50"}], "p_expected_total": "110"})
        db.client.rpc.return_value.execute.side_effect = api_error("INSUFFICIENT_STOCK", "P0001", "Мука, Сахар")
        with self.assertRaises(dbm.AppError) as ctx:
            db.create_order(KEY, [(1, 2, D("50"))], D("110"))
        self.assertEqual(str(ctx.exception), "Операция не выполнена: недостаточно продуктов на складе. Не хватает: Мука, Сахар. Заказ не сохранён.")
        self.assertEqual(ctx.exception.code, "stock")
        self.assertNotRegex(str(ctx.exception), r"P0001|INSUFFICIENT")


# ============================================================ Касса: оформление заказа
class CashOrderTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.root = get_root()

    def setUp(self):
        HeldThread.started.clear()
        self.shown, self.errors = [], []
        patches = [mock.patch.object(ui_order.threading, "Thread", HeldThread), mock.patch.object(ui_order.messagebox, "askyesno", return_value=True)]
        for name in ("showinfo", "showwarning", "showerror"):
            patches.append(mock.patch.object(ui_order.messagebox, name, lambda *a, _n=name, **k: self.shown.append((_n, a[0], a[1] if len(a) > 1 else ""))))
        patches.append(mock.patch.object(self.root, "report_callback_exception", lambda *exc: self.errors.append(exc[1])))
        for p in patches:
            p.start()
            self.addCleanup(p.stop)
        self.db = FakeDB()
        self.frame = ui_order.OrderFrame(self.root, self.db, {"full_name": "Кассир", "role": "cashier"}, on_logout=mock.Mock())
        self.addCleanup(lambda: self.frame.winfo_exists() and self.frame.destroy())
        self.answer()

    def tearDown(self):
        self.assertEqual(self.errors, [])

    def answer(self):
        HeldThread.started.pop(0)()
        for _ in range(5):
            self.root.update()

    def stock_error(self):
        return dbm.AppError("Операция не выполнена: недостаточно продуктов на складе. Не хватает: Мука, Сахар. Заказ не сохранён.", "stock")

    def test_order_without_stock_problems_works_as_before(self):
        self.frame.add_item(1)
        self.frame.submit()
        self.answer()
        self.assertEqual(self.shown[-1][0], "showinfo")
        self.assertEqual(self.frame.cart, {})
        self.assertEqual(len(self.db.orders), 1)

    def test_shortage_shows_a_warning_with_the_products_and_keeps_the_cart(self):
        self.db.order_fail = self.stock_error()
        self.frame.add_item(1)
        self.frame.add_item(1)
        before = {k: dict(v) for k, v in self.frame.cart.items()}
        self.frame.submit()
        self.answer()
        kind, title, text = self.shown[-1]
        self.assertEqual((kind, title), ("showwarning", "Не хватает продуктов"))
        self.assertIn("Не хватает: Мука, Сахар", text)
        self.assertIn("Заказ не сохранён", text)
        self.assertIn("Оформить", text)
        self.assertEqual(self.frame.cart, before)                                 # частичного заказа нет, корзина цела
        self.assertIn("Не хватает: Мука, Сахар", self.frame.status["text"])
        self.assertFalse(self.frame.busy)
        self.assertIsNone(self.frame.unconfirmed_id)                              # сервер ответил отказом: заказа с этим ключом нет

    def test_retry_after_shortage_uses_the_same_request_id_and_can_succeed(self):
        self.db.order_fail = self.stock_error()
        self.frame.add_item(1)
        self.frame.submit()
        self.answer()
        self.db.order_fail = None
        self.frame.submit()
        self.answer()
        self.assertEqual(self.db.orders[0][0], self.db.orders[1][0])              # корзина не менялась — тот же ключ
        self.assertEqual(self.frame.cart, {})
        self.assertEqual(self.shown[-1][0], "showinfo")

    def test_changed_cart_after_shortage_gets_a_new_request_id(self):
        self.db.order_fail = self.stock_error()
        self.frame.add_item(1)
        self.frame.submit()
        self.answer()
        self.db.order_fail = None
        self.frame.add_item(2)
        self.frame.submit()
        self.answer()
        self.assertNotEqual(self.db.orders[0][0], self.db.orders[1][0])

    def test_double_click_sends_one_order(self):
        self.frame.add_item(1)
        self.frame.submit()
        self.frame.submit()
        self.assertEqual(len(HeldThread.started), 1)
        self.answer()
        self.assertEqual(len(self.db.orders), 1)

    def test_other_errors_do_not_open_the_shortage_window(self):
        self.db.order_fail = dbm.AppError("Итоговая сумма на сервере отличается от показанной", "invalid")
        self.frame.add_item(1)
        self.frame.submit()
        self.answer()
        self.assertEqual([s for s in self.shown if s[0] == "showwarning"], [])

    def test_the_cash_screen_never_calls_stock_functions(self):
        source = (ROOT / "ui_order.py").read_text(encoding="utf-8")
        for needle in ("order_stock_info", "stock_return_selected", "stock_check_items", "stock_write_off", "load_stock", "return_stock"):
            self.assertNotIn(needle, source)
        for name in dir(self.db):                                                 # заглушка кассы не знает складских методов: вызов упал бы
            self.assertNotIn("stock", name)


# ============================================================ Окно «Заказы»: аннулирование и возврат продуктов
def order(**fields):
    row = {"id": 5, "created_at": "11.11.2026 10:00", "created_raw": "2026-11-11T05:00:00+00:00", "cashier_name": "Мария", "subtotal": D("4000.00"),
           "service_percent": D("10.00"), "service_amount": D("400.00"), "total": D("4400.00"), "status": "accepted", "voided": False, "voided_at": "",
           "void_reason": "", "voided_by_name": "—", "items": [{"id": 1, "item_name": "Бургер", "unit_price": D("3000.00"), "quantity": 1, "line_total": D("3000.00")}]}
    row.update(fields)
    return row


class OrdersStockTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.root = get_root()

    def setUp(self):
        self.errors, self.shown = [], []
        self.root.report_callback_exception = lambda *a: self.errors.append(a)
        patches = [mock.patch.object(ui_orders.threading, "Thread", SyncThread), mock.patch.object(ui_orders, "FormDialog", FakeDialog),
                   mock.patch.object(ui_orders.messagebox, "askyesno", return_value=True)]
        for name in ("showinfo", "showwarning", "showerror"):
            patches.append(mock.patch.object(ui_orders.messagebox, name, lambda *a, _n=name, **k: self.shown.append((_n, a[0], a[1] if len(a) > 1 else ""))))
        started = [p.start() for p in patches]
        self.askyesno = started[2]
        for p in patches:
            self.addCleanup(p.stop)
        FakeDialog.created.clear()
        HeldThread.started.clear()
        self.db = mock.Mock()
        self.orders = [order()]
        self.db.load_orders.side_effect = lambda **f: [dict(o) for o in self.orders]
        self.db.void_order.side_effect = self._void
        self.db.load_order_stock_info.return_value = info()
        self.db.load_stock_products.return_value = [product(id=2, name="Сахар", unit="кг"), product(id=1, name="Мука", unit="кг")]
        self.db.return_stock.return_value = {"order_id": 5, "duplicate": False}

    def tearDown(self):
        self.assertEqual(self.errors, [])

    def _void(self, order_id, reason):
        for o in self.orders:
            if o["id"] == order_id:
                o.update(voided=True, void_reason=reason, voided_at="11.11.2026 11:00", voided_by_name="Админ")
        return {"order_id": order_id, "voided": True, "changed": True}

    def make(self, admin):
        if admin:
            win = ui_orders.OrdersPanel(self.root, self.db, on_auth_error=mock.Mock())
            win.pack()
        else:
            win = ui_orders.OrdersWindow(self.root, self.db, "cashier", mock.Mock())
        self.addCleanup(lambda: win.winfo_exists() and win.destroy())
        self.root.update()
        win.tree.selection_set("5")
        self.root.update()
        return win

    def void(self, win):
        with mock.patch.object(ui_orders, "FormDialog") as dialog:
            win.void_order()
        self.assertIsNone(dialog.call_args.args[3]({"reason": "Ошибка кассира"}))
        self.root.update()

    # ---------- аннулирование ----------

    def test_cancel_before_cooking_reports_the_automatic_return(self):
        self.db.load_order_stock_info.return_value = info(auto_cancelled=True)
        win = self.make(admin=False)
        self.void(win)
        self.db.void_order.assert_called_once_with(5, "Ошибка кассира")
        self.db.load_order_stock_info.assert_called_once_with(5)
        self.assertIn("Заказ № 5 аннулирован. Продукты возвращены на склад.", win.status["text"])
        self.assertEqual([c for c in self.db.method_calls if c[0] in ("return_stock", "write_off_stock", "load_stock_products")], [])      # клиент возврат не дублирует

    def test_after_cooking_started_the_cashier_is_sent_to_the_admin(self):
        self.db.load_order_stock_info.return_value = info(cooking_started=True, manual_required=True)
        win = self.make(admin=False)
        self.void(win)
        self.assertIn("обратитесь к администратору", win.status["text"])
        self.assertNotIn("возвращены на склад", win.status["text"])
        self.assertIsNone(win.return_btn)                                         # кассиру возврат недоступен
        self.db.return_stock.assert_not_called()

    def test_after_cooking_started_the_admin_is_told_to_return_manually(self):
        self.db.load_order_stock_info.return_value = info(cooking_started=True, manual_required=True)
        win = self.make(admin=True)
        self.void(win)
        self.assertIn("нужно вернуть вручную", win.status["text"])
        self.assertIn("Вернуть продукты", win.status["text"])

    def test_no_note_when_the_server_reports_nothing_to_return(self):
        self.db.load_order_stock_info.return_value = info(deducted=False)
        win = self.make(admin=True)
        self.void(win)
        self.assertEqual(win.status["text"], "Заказ № 5 аннулирован.")

    def test_stock_info_failure_does_not_break_the_cancellation(self):
        for failure in (dbm.AppError("Нет связи с сервером.", "network"), RuntimeError("сбой")):
            with self.subTest(failure=type(failure).__name__):
                self.orders[:] = [order()]
                self.db.load_order_stock_info.side_effect = failure
                win = self.make(admin=False)
                self.void(win)
                self.assertEqual(win.status["text"], "Заказ № 5 аннулирован.")
                self.assertEqual(self.shown, [])
                win.destroy()
        self.db.load_order_stock_info.side_effect = None

    def test_info_is_not_requested_when_the_cancellation_fails(self):
        self.db.void_order.side_effect = dbm.AppError("Заказ не найден.", "invalid")
        win = self.make(admin=False)
        self.void(win)
        self.db.load_order_stock_info.assert_not_called()
        self.assertEqual(self.shown[-1][0], "showerror")

    def test_ordinary_cancellation_after_cooking_is_not_blocked_by_the_client_and_returns_nothing(self):
        # запрет автовозврата после начала приготовления — правило сервера (триггер); клиент не ставит и не снимает его
        body = func_text(SQL21, "_trg_order_void_stock")
        self.assertIn("if new.cooking_started_at is null then", body)
        self.assertIn("_stock_cancel_before_cooking", body)
        source = (ROOT / "ui_orders.py").read_text(encoding="utf-8")
        self.assertNotIn("cooking_started", source)

    # ---------- возврат продуктов ----------

    def open_return(self, win):
        win.return_stock()
        self.root.update()
        return FakeDialog.created[-1]

    def test_return_button_state(self):
        win = self.make(admin=True)
        self.assertEqual(str(win.return_btn["state"]), "normal")
        win.tree.selection_remove("5")
        win._update_next_btn()
        self.assertEqual(str(win.return_btn["state"]), "disabled")

    def test_return_dialog_lists_products_and_validates(self):
        win = self.make(admin=True)
        dialog = self.open_return(win)
        self.assertEqual(dialog.keys, ["product", "qty", "reason"])
        self.assertEqual(dialog.choices("product"), ["Мука (кг)", "Сахар (кг)"])
        self.assertIn("единице хранения", dialog.hint)
        for values, expected in (({"product": "", "qty": "1", "reason": "Причина"}, "Выберите товар"), ({"product": "Мука (кг)", "qty": "", "reason": "Причина"}, "количество"),
                                 ({"product": "Мука (кг)", "qty": "0", "reason": "Причина"}, "больше нуля"), ({"product": "Мука (кг)", "qty": "1,1234567", "reason": "Причина"}, "6 знаков"),
                                 ({"product": "Мука (кг)", "qty": "1", "reason": "ab"}, "Причина")):
            with self.subTest(values=values):
                self.assertIn(expected.lower(), dialog.on_submit(values).lower())
        self.db.return_stock.assert_not_called()
        self.askyesno.assert_not_called()

    def test_return_needs_confirmation(self):
        win = self.make(admin=True)
        dialog = self.open_return(win)
        self.askyesno.return_value = False
        self.assertIsNone(dialog.on_submit({"product": "Мука (кг)", "qty": "2", "reason": "Не использовано"}))
        self.assertIn("заказу № 5", self.askyesno.call_args.args[1])
        self.assertIn("Мука", self.askyesno.call_args.args[1])
        self.db.return_stock.assert_not_called()

    def submit(self, win, qty="2", reason="Не использовано", product_label="Мука (кг)"):
        dialog = self.open_return(win)
        result = dialog.on_submit({"product": product_label, "qty": qty, "reason": reason})
        self.root.update()
        return result

    def test_successful_return_goes_through_the_rpc_and_refreshes_the_list(self):
        win = self.make(admin=True)
        loads = self.db.load_orders.call_count
        self.assertIsNone(self.submit(win))
        args = self.db.return_stock.call_args.args
        self.assertIsInstance(args[0], uuid.UUID)
        self.assertEqual(args[1:], (5, 1, "2", "Не использовано"))
        self.assertIn("на склад возвращено 2 кг", win.status["text"])
        self.assertEqual(self.db.load_orders.call_count, loads + 1)
        self.assertEqual((win.return_key, win.return_sig, win.return_unconfirmed), (None, None, None))

    def test_partial_then_repeated_return_use_different_keys(self):
        win = self.make(admin=True)
        self.submit(win, qty="1")
        self.submit(win, qty="1")                                                 # то же содержимое, но прошлый возврат успешен: это новая операция
        keys = [c.args[0] for c in self.db.return_stock.call_args_list]
        self.assertEqual(len(keys), 2)
        self.assertNotEqual(keys[0], keys[1])

    def test_retry_after_lost_answer_keeps_the_key_and_changed_content_gets_a_new_one(self):
        win = self.make(admin=True)
        self.db.return_stock.side_effect = dbm.AppError("Нет связи с сервером.", "network")
        self.submit(win)
        self.assertEqual(win.return_unconfirmed, win.return_key)
        self.submit(win)                                                          # повтор без изменений — тот же ключ
        first, second = (c.args[0] for c in self.db.return_stock.call_args_list)
        self.assertEqual(first, second)
        asked = self.askyesno.call_count
        self.submit(win, qty="3")
        self.assertEqual(self.askyesno.call_count, asked + 2)                     # подтверждение возврата и предупреждение о неподтверждённой попытке
        self.assertIn("возврат мог выполниться", self.askyesno.call_args.args[1])
        self.assertNotEqual(self.db.return_stock.call_args.args[0], first)

    def test_declining_the_unconfirmed_warning_sends_nothing(self):
        win = self.make(admin=True)
        self.db.return_stock.side_effect = dbm.AppError("Нет связи с сервером.", "network")
        self.submit(win)
        self.askyesno.side_effect = [True, False]
        self.submit(win, qty="3")
        self.assertEqual(self.db.return_stock.call_count, 1)

    def test_duplicate_answer_is_reported_and_double_return_is_refused_by_the_server(self):
        win = self.make(admin=True)
        self.db.return_stock.return_value = {"order_id": 5, "duplicate": True}
        self.submit(win)
        self.assertEqual(win.status["text"], ui_orders.RETURN_DUPLICATE)
        self.db.return_stock.side_effect = dbm.AppError("Нельзя вернуть больше, чем списано: Мука: можно вернуть не больше 0.", "invalid")
        self.submit(win)
        self.assertEqual(self.shown[-1][0], "showerror")
        self.assertIn("Нельзя вернуть больше, чем списано", self.shown[-1][2])
        self.assertIsNone(win.return_unconfirmed)

    def test_server_refusal_clears_the_unconfirmed_mark(self):
        win = self.make(admin=True)
        self.db.return_stock.side_effect = dbm.AppError("Нет связи с сервером.", "network")
        self.submit(win)
        self.db.return_stock.side_effect = dbm.AppError("Нельзя вернуть больше, чем списано: Мука: можно вернуть не больше 1.", "invalid")
        self.submit(win)
        self.assertIsNone(win.return_unconfirmed)
        self.assertEqual(self.db.return_stock.call_args_list[0].args[0], self.db.return_stock.call_args_list[1].args[0])

    def test_double_click_sends_one_return(self):
        win = self.make(admin=True)
        dialog = self.open_return(win)
        with mock.patch.object(ui_orders.threading, "Thread", HeldThread):
            dialog.on_submit({"product": "Мука (кг)", "qty": "2", "reason": "Не использовано"})
            self.assertTrue(win.busy)
            self.assertEqual(str(win.return_btn["state"]), "disabled")
            win.return_stock()
            self.assertEqual(len(HeldThread.started), 1)
            HeldThread.started.pop()()
            self.root.update()
        self.assertEqual(self.db.return_stock.call_count, 1)

    def test_no_products_and_auth_error(self):
        win = self.make(admin=True)
        self.db.load_stock_products.return_value = []
        win.return_stock()
        self.root.update()
        self.assertIn("нет товаров", win.status["text"])
        self.assertEqual(FakeDialog.created, [])
        auth = win.on_auth_error
        self.db.load_stock_products.side_effect = dbm.AppError("Сессия истекла. Войдите снова.", "auth")
        win.return_stock()
        self.root.update()
        auth.assert_called_once_with()

    def test_the_client_never_calculates_stock(self):
        source = (ROOT / "ui_orders.py").read_text(encoding="utf-8")
        for needle in ("balance", "sum(", "stock_movements", "recipe", "_need"):
            self.assertNotIn(needle, source)


# ============================================================ Сверка с SQL миграции 21
class OrdersStockSqlContractTest(unittest.TestCase):
    def test_rpc_names_and_parameters(self):
        db, rpc = make_db({"order_stock_info": info(), "stock_return_selected": {"order_id": 5, "duplicate": False}})
        db.load_order_stock_info(5)
        db.return_stock(KEY, 5, 3, "1", "Причина")
        used = dict(rpc.calls)
        for name in ("order_stock_info", "stock_return_selected"):
            with self.subTest(name):
                allowed, required = sql_params(SQL21, name)
                self.assertEqual(set(used[name]), allowed)
                self.assertEqual(allowed, required)

    def test_info_answer_fields_and_roles(self):
        body = func_text(SQL21, "order_stock_info")
        for key in ("order_id", "deducted", "warning", "auto_cancelled", "voided", "cooking_started", "manual_required"):
            self.assertIn(f"'{key}'", body)
        self.assertIn("public._require_staff()", body)
        self.assertIn("'ORDER_NOT_FOUND'", body)

    def test_return_rules(self):
        body = func_text(SQL21, "stock_return_selected")
        self.assertIn("perform public._require_admin();", body)
        self.assertIn("length(v_reason) < 3 or length(v_reason) > 300", body)
        self.assertIn("jsonb_array_length(p_lines) not between 1 and 40", body)
        self.assertEqual(set(re.findall(r"_json_\w+\(e, '(\w+)'", body)), {"product_id", "qty"})        # в строке нет единицы
        self.assertIn("'RETURN_EXCEEDS'", body)
        self.assertIn("_op_replay('return', p_op_key, v_hash)", body)
        self.assertIn("'order_id', p_order_id, 'duplicate', true", body)
        self.assertIn("'order_id', p_order_id, 'duplicate', false", body)
        self.assertIn("можно вернуть не больше", body)

    def test_the_server_does_the_deduction_and_the_automatic_return(self):
        self.assertIn("create trigger order_items_b_stock after insert on public.order_items", SQL21)
        self.assertIn("create trigger orders_b_void_stock after update of voided_at on public.orders", SQL21)
        sale = func_text(SQL21, "_stock_apply_sale")
        self.assertIn("'INSUFFICIENT_STOCK', detail = v_short", sale)
        self.assertIn("insert into public.order_stock_ops (order_id, kind) values (p_order_id, 'sale') on conflict do nothing", sale)         # повтор не списывает дважды
        cancel = func_text(SQL21, "_stock_cancel_before_cooking")
        self.assertIn("values (p_order_id, 'cancel') on conflict do nothing", cancel)

    def test_error_codes_used_by_the_cash_screens_are_known(self):
        for code in ("INSUFFICIENT_STOCK", "RETURN_EXCEEDS", "ORDER_NOT_FOUND", "ORDER_NOT_SELLABLE", "ORDER_ITEMS_LOCKED", "COOKING_MARK_IMMUTABLE", "ADMIN_REQUIRED", "NOT_ALLOWED"):
            self.assertIn(code, dbm.RPC_ERRORS)
        self.assertEqual(dbm.RPC_ERRORS["INSUFFICIENT_STOCK"][0], "stock")


class StageFBoundariesTest(unittest.TestCase):
    def test_untouched_modules_do_not_reference_stage_f_calls(self):
        for name in ("ui_kitchen.py", "ui_kitchen_menu.py", "ui_shell.py", "main.py", "ui_admin_panels.py", "ui_deleted_orders.py"):
            source = (ROOT / name).read_text(encoding="utf-8")
            for needle in ("order_stock_info", "stock_return_selected", "return_stock"):
                self.assertNotIn(needle, source, f"{name}: {needle}")

    def test_no_later_stage_calls_and_probe_features(self):
        for path in ("db.py", "ui_order.py", "ui_orders.py"):
            source = (ROOT / path).read_text(encoding="utf-8")
            for needle in ("stock_check_items", "admin_stock_adjust", "admin_create_count"):
                self.assertNotIn(needle, source, f"{path}: {needle}")
        self.assertFalse(hasattr(dbm.Database, "check_stock_items"))
        db, _ = make_db()
        self.assertEqual(list(db.probe_features()), ["10 Удаление заказов", "11 Надбавка 10% и аннулирование", "12 Кассовые смены", "13 Управление сотрудниками",
                                                      "14 Отчёты и категории", "16 Категории меню"])

    def test_clean_imports(self):
        import subprocess
        import tempfile
        for module in ("ui_order", "ui_orders", "db", "ui_shell"):
            with tempfile.TemporaryDirectory() as tmp:
                result = subprocess.run([sys.executable, "-E", "-c", f"import sys; sys.path.insert(0, {str(ROOT)!r}); import {module}"], cwd=tmp,
                                        capture_output=True, text=True, timeout=60)
                self.assertEqual(result.returncode, 0, f"{module}: {result.stderr}")


if __name__ == "__main__":
    unittest.main()
