"""Этап E раздела «Склад» (docs/WAREHOUSE_UI_IMPLEMENTATION_PLAN.md, раздел 19): вкладка «Движения» — история, списание потерь, сверка журнала.

Запуск из папки проекта:  python3.12 -m unittest discover -s tests -p "test_warehouse_movements.py" -v
Без подключения к Supabase и к любой базе: у Database подменён клиент, вкладка получает заглушку базы, диалог заменён записывающей заглушкой.
Группа «сверка с SQL» только читает файлы миграций 19 и 21. Поведение на PostgreSQL проверяют SQL-тесты в sql/tests/.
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
import ui_base  # noqa: E402
import ui_warehouse as W  # noqa: E402
from test_warehouse_products import FakeDialog, HeldThread, UiCase, api_error, func_text, make_db, product, sql_params  # noqa: E402

D = Decimal
SQL19 = (ROOT / "sql" / "19_stock_core.sql").read_text(encoding="utf-8")
SQL21 = (ROOT / "sql" / "21_recipes_and_sales.sql").read_text(encoding="utf-8")
KEY = uuid.UUID("12345678-1234-5678-1234-567812345678")


def raw_move(**fields):
    row = {"id": 10, "created_at": "2026-12-09T10:00:00+00:00", "delta": 5, "balance_after": 12.5, "kind": "receipt", "order_id": None, "ref_id": 3,
           "reason": "приход по накладной №3", "unit_cost": 80, "actor_name": "Админ", "actor_kind": "user"}
    row.update(fields)
    return row


def move(**fields):
    return dbm._check_movements([raw_move(**fields)])[0]


# ============================================================ Слой БД
class MovementsDbTest(unittest.TestCase):
    def test_history_params_and_decimals(self):
        db, rpc = make_db({"stock_product_history": [raw_move(), raw_move(id=9, delta=-0.25, kind="sale", order_id=77, ref_id=None, unit_cost=None, actor_name=None, actor_kind="system")]})
        rows = db.load_stock_movements(4)
        self.assertEqual(rpc.calls, [("stock_product_history", {"p_product": 4, "p_limit": 200})])
        self.assertEqual((rows[0]["delta"], rows[0]["balance_after"], rows[0]["unit_cost"]), (D("5"), D("12.5"), D("80")))
        self.assertEqual((rows[1]["delta"], rows[1]["unit_cost"]), (D("-0.25"), None))
        self.assertEqual(dbm.MOVEMENT_LIMIT, 200)

    def test_all_eight_kinds_are_accepted_and_labelled(self):
        self.assertEqual(set(dbm.MOVEMENT_KINDS), {"receipt", "receipt_cancel", "sale", "cancel", "return", "loss", "count", "adjust"})
        self.assertEqual(set(W.KIND_LABELS), set(dbm.MOVEMENT_KINDS))
        self.assertEqual(len(set(W.KIND_LABELS.values())), 8)
        for kind in dbm.MOVEMENT_KINDS:
            self.assertEqual(move(kind=kind)["kind"], kind)

    def test_bad_answers_are_rejected(self):
        bad = [None, {}, [None], [raw_move(kind="other")], [raw_move(delta="5")], [raw_move(balance_after=None)], [raw_move(id="1")], [raw_move(order_id="7")],
               [raw_move(actor_kind="robot")], [raw_move(created_at=None)], [raw_move(reason=5)], [raw_move(unit_cost="1")], [{"id": 1}]]
        for answer in bad:
            db, _ = make_db({"stock_product_history": answer})
            with self.subTest(answer=str(answer)[:50]), self.assertRaises(dbm.AppError) as ctx:
                db.load_stock_movements(1)
            self.assertIn("неожиданный ответ", str(ctx.exception))

    def test_ledger(self):
        db, rpc = make_db({"stock_ledger_check": [{"product_id": 1, "name": "Мука", "stock": 3, "ledger": 2.5, "last_balance": None}]})
        rows = db.check_stock_ledger()
        self.assertEqual(rpc.calls, [("stock_ledger_check", {})])
        self.assertEqual((rows[0]["stock"], rows[0]["ledger"], rows[0]["last_balance"]), (D("3"), D("2.5"), None))
        db, _ = make_db({"stock_ledger_check": []})
        self.assertEqual(db.check_stock_ledger(), [])
        for answer in (None, {}, [{"product_id": 1}], [{"product_id": 1, "name": "М", "stock": "1", "ledger": 1, "last_balance": 1}]):
            db, _ = make_db({"stock_ledger_check": answer})
            with self.assertRaises(dbm.AppError):
                db.check_stock_ledger()

    def test_write_off_payload_is_exact(self):
        db, rpc = make_db({"stock_write_off": {"duplicate": False, "written_off": 2.5}})
        result = db.write_off_stock(KEY, 4, " 2,5 ", "  Порча  ")
        self.assertEqual(rpc.calls, [("stock_write_off", {"p_op_key": str(KEY), "p_product_id": 4, "p_qty": 2.5, "p_reason": "Порча"})])
        self.assertEqual(result, {"duplicate": False, "written_off": D("2.5")})
        self.assertNotIn("p_order_id", rpc.calls[0][1])
        db, _ = make_db({"stock_write_off": {"duplicate": True}})
        self.assertEqual(db.write_off_stock(KEY, 4, "1", "Порча"), {"duplicate": True, "written_off": None})

    def test_write_off_boundaries_are_checked_before_any_request(self):
        db, rpc = make_db({"stock_write_off": {"duplicate": False, "written_off": 1}})
        bad = [("", "Порча"), ("0", "Порча"), ("-1", "Порча"), ("abc", "Порча"), ("0,0000001", "Порча"), ("1000000000", "Порча"), ("1", ""), ("1", "ab"), ("1", "  a "), ("1", "я" * 301)]
        for qty, reason in bad:
            with self.subTest(qty=qty, reason=reason[:5]), self.assertRaises(dbm.AppError):
                db.write_off_stock(KEY, 4, qty, reason)
        self.assertEqual(rpc.calls, [])
        for qty, reason in (("0,000001", "abc"), ("999999999,999999", "я" * 300)):
            db.write_off_stock(KEY, 4, qty, reason)
        self.assertEqual(len(rpc.calls), 2)

    def test_bad_write_off_answers_are_rejected(self):
        for answer in (None, [], {}, {"duplicate": "no"}, {"duplicate": False}, {"duplicate": False, "written_off": "1"}):
            db, _ = make_db({"stock_write_off": answer})
            with self.subTest(answer=answer), self.assertRaises(dbm.AppError):
                db.write_off_stock(KEY, 4, "1", "Порча")

    def test_missing_warehouse_and_network_for_every_method(self):
        calls = {"stock_product_history": lambda d: d.load_stock_movements(1), "stock_ledger_check": lambda d: d.check_stock_ledger(),
                 "stock_write_off": lambda d: d.write_off_stock(KEY, 1, "1", "Порча")}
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
        for code in ("INSUFFICIENT_STOCK", "REASON_REQUIRED", "INVALID_LINE", "PRODUCT_NOT_FOUND", "IDEMPOTENCY_KEY_REUSED"):
            with self.subTest(code):
                db, _ = make_db({"stock_write_off": api_error(code, "P0001", "Мука: нужно 5 кг, есть 2 кг")})
                with self.assertRaises(dbm.AppError) as ctx:
                    db.write_off_stock(KEY, 1, "5", "Порча")
                self.assertIn(code, dbm.RPC_ERRORS)
                self.assertNotRegex(str(ctx.exception), r"P0001|[A-Z_]{6,}")
        db, _ = make_db({"stock_write_off": api_error("INSUFFICIENT_STOCK", "P0001", "Мука")})
        with self.assertRaises(dbm.AppError) as ctx:
            db.write_off_stock(KEY, 1, "5", "Порча")
        self.assertEqual(str(ctx.exception), dbm.RPC_ERRORS["INSUFFICIENT_STOCK"][1] + " Не хватает: Мука.")


# ============================================================ Вкладка «Движения»
class MovementsTabTest(UiCase):
    def setUp(self):
        super().setUp()
        self.changed = mock.Mock()
        self.db.load_stock_products.return_value = [product(id=2, name="Яблоки", unit="кг", stock=3), product(id=1, name="Мука", unit="кг", stock=D("12.5")),
                                                    product(id=3, name="Старый", unit="л", stock=0, active=False)]
        self.db.load_stock_movements.return_value = [move(), move(id=9, delta=-1, kind="loss", ref_id=None, reason="Порча", unit_cost=None)]
        self.db.write_off_stock.return_value = {"duplicate": False, "written_off": D("2")}
        self.db.check_stock_ledger.return_value = []

    def make_movements(self, show=True):
        tab = W.MovementsTab(self.root, self.db, self.auth, on_stock_changed=self.changed)
        tab.pack(fill="both", expand=True)
        self.addCleanup(lambda: tab.winfo_exists() and tab.destroy())
        if show:
            tab.on_show()
        self.root.update()
        return tab

    def choose(self, tab, label="Мука (кг)"):
        tab.product_box.set(label)
        tab._selection_changed()
        self.root.update()

    def rows(self, tab):
        return [tab.tree.item(i, "values") for i in tab.tree.get_children()]

    def test_data_is_read_on_every_show(self):
        tab = self.make_movements(show=False)
        self.db.load_stock_products.assert_not_called()
        tab.on_show()
        self.root.update()
        self.assertEqual(self.db.load_stock_products.call_count, 1)
        tab.on_show()                                                    # этап G: каждый показ перечитывает товары (новый товар, поступление, продажа)
        self.root.update()
        self.assertEqual(self.db.load_stock_products.call_count, 2)
        self.db.load_stock_movements.assert_not_called()                 # без выбора товара история не читается
        self.assertEqual(tab.empty_label["text"], W.PICK_PRODUCT)
        self.assertEqual(list(tab.product_box["values"]), ["Мука (кг)", "Старый (л) (отключён)", "Яблоки (кг)"])
        self.assertEqual((str(tab.write_off_btn["state"]), str(tab.ledger_btn["state"])), ("disabled", "normal"))

    def test_history_comes_from_the_server_with_labels_and_signs(self):
        tab = self.make_movements()
        self.choose(tab)
        self.db.load_stock_movements.assert_called_once_with(1)
        rows = self.rows(tab)
        self.assertEqual([r[1] for r in rows], ["Поступление", "Потери"])
        self.assertEqual([r[2] for r in rows], ["+5", "-1"])
        self.assertEqual(rows[0][3:6], ("12.5", "80", "накладная №3"))
        self.assertEqual(rows[1][5:], ("", "Порча", "Админ"))
        self.assertEqual(tab.stock_label["text"], "Остаток: 12.5 кг.")
        self.assertEqual(tab.empty_label["text"], "")
        self.assertEqual(tab.tree.item(tab.tree.get_children()[1], "tags"), ("minus",))
        self.assertEqual(str(tab.write_off_btn["state"]), "normal")

    def test_every_kind_has_a_label_in_the_table(self):
        tab = self.make_movements()
        self.db.load_stock_movements.return_value = [move(id=i, kind=k, order_id=5 if k in ("sale", "cancel", "return", "loss") else None, ref_id=7 if k in ("receipt", "receipt_cancel", "count") else None)
                                                    for i, k in enumerate(dbm.MOVEMENT_KINDS, 1)]
        self.choose(tab)
        self.assertEqual([r[1] for r in self.rows(tab)], [W.KIND_LABELS[k] for k in dbm.MOVEMENT_KINDS])
        docs = [r[5] for r in self.rows(tab)]
        self.assertEqual(docs[0], "накладная №7")
        self.assertEqual(docs[2], "заказ №5")
        self.assertEqual(docs[6], "инвентаризация №7")

    def test_empty_history_limit_and_system_actor(self):
        tab = self.make_movements()
        self.db.load_stock_movements.return_value = []
        self.choose(tab)
        self.assertEqual(tab.empty_label["text"], W.NO_MOVEMENTS)
        self.db.load_stock_movements.return_value = [move(id=i) for i in range(1, 201)]
        self.choose(tab, "Яблоки (кг)")
        self.assertEqual(tab.limit_label["text"], "Показаны последние 200 записей")
        self.db.load_stock_movements.return_value = [move(actor_name=None, actor_kind="system")]
        self.choose(tab)
        self.assertEqual(self.rows(tab)[0][7], "Система")
        self.assertEqual(tab.limit_label["text"], "")

    def test_nothing_is_calculated_on_the_client(self):
        source = (ROOT / "ui_warehouse.py").read_text(encoding="utf-8").split("class MovementsTab")[1]
        for needle in ("sum(", "balance_after\"] +", "+ row[", "reduce("):
            self.assertNotIn(needle, source)

    def test_selection_change_during_a_request_loads_the_new_product(self):
        tab = self.make_movements()
        with mock.patch.object(ui_base.threading, "Thread", HeldThread):
            self.choose(tab)
            self.assertEqual(len(HeldThread.started), 1)
            tab.product_box.set("Яблоки (кг)")
            HeldThread.started.pop()()
            self.root.update()
            self.assertEqual(len(HeldThread.started), 1)
            HeldThread.started.pop()()
            self.root.update()
        self.assertEqual(self.db.load_stock_movements.call_args.args, (2,))
        self.assertEqual(tab.stock_label["text"], "Остаток: 3 кг.")

    def test_next_show_rereads_products_and_history(self):
        tab = self.make_movements()
        self.choose(tab)
        self.assertEqual(self.db.load_stock_products.call_count, 1)
        tab.on_show()
        self.root.update()
        self.assertEqual(self.db.load_stock_products.call_count, 2)
        self.assertEqual(self.db.load_stock_movements.call_count, 2)
        self.assertEqual(tab.product_box.get(), "Мука (кг)")             # выбор сохранён

    def test_errors(self):
        self.db.load_stock_products.side_effect = dbm.AppError("Сессия истекла. Войдите снова.", "auth")
        self.make_movements()
        self.auth.assert_called_once_with()
        self.db.load_stock_products.side_effect = None
        tab = self.make_movements()
        self.db.load_stock_movements.side_effect = dbm.AppError("Товар не найден. Обновите список.", "invalid")
        self.choose(tab)
        self.assertEqual(tab.status["text"], "Товар не найден. Обновите список.")

    # ---------- потери ----------

    def open_dialog(self, tab):
        tab.write_off()
        return FakeDialog.created[-1]

    def submit(self, tab, values):
        result = self.open_dialog(tab).on_submit(values)
        self.root.update()
        return result

    def test_dialog_fields_and_client_checks(self):
        tab = self.make_movements()
        tab.write_off()
        self.assertEqual(FakeDialog.created, [])                         # товар не выбран
        self.choose(tab)
        dialog = self.open_dialog(tab)
        self.assertEqual(dialog.keys, ["qty", "reason"])
        self.assertIn("12.5 кг", dialog.hint)
        for values, expected in (({"qty": "", "reason": "Порча"}, "количество"), ({"qty": "0", "reason": "Порча"}, "больше нуля"), ({"qty": "1,1234567", "reason": "Порча"}, "6 знаков"),
                                 ({"qty": "1", "reason": "ab"}, "Причина"), ({"qty": "13", "reason": "Порча"}, "Нельзя списать больше остатка")):
            with self.subTest(values=values):
                self.assertIn(expected.lower(), dialog.on_submit(values).lower())
        self.db.write_off_stock.assert_not_called()
        self.askyesno.assert_not_called()

    def test_confirmation_is_required_and_declining_sends_nothing(self):
        tab = self.make_movements()
        self.choose(tab)
        dialog = self.open_dialog(tab)
        self.askyesno.return_value = False
        self.assertIsNone(dialog.on_submit({"qty": "2", "reason": "Порча"}))
        self.assertIn("Списать 2 кг товара «Мука»", self.askyesno.call_args.args[1])
        self.assertIn("Порча", self.askyesno.call_args.args[1])
        self.db.write_off_stock.assert_not_called()

    def test_write_off_sends_once_then_refreshes_stock_and_history(self):
        tab = self.make_movements()
        self.choose(tab)
        dialog = self.open_dialog(tab)
        self.db.load_stock_products.return_value = [product(id=1, name="Мука", unit="кг", stock=D("10.5"))]
        self.db.load_stock_movements.return_value = [move(id=11, delta=-2, kind="loss", reason="Порча", balance_after=10.5, ref_id=None)]
        self.assertIsNone(dialog.on_submit({"qty": " 2 ", "reason": " Порча "}))
        self.root.update()
        args = self.db.write_off_stock.call_args.args
        self.assertEqual((args[1], args[2], args[3]), (1, " 2 ", " Порча "))
        self.assertIsInstance(args[0], uuid.UUID)
        self.changed.assert_called_once_with()
        self.assertEqual(tab.status["text"], "Списано 2 кг: «Мука».")
        self.assertEqual(tab.stock_label["text"], "Остаток: 10.5 кг.")
        self.assertEqual(self.rows(tab)[0][1], "Потери")
        self.assertEqual((tab.op_key, tab.attempt_sig, tab.unconfirmed), (None, None, None))

    def test_duplicate_answer_is_reported(self):
        tab = self.make_movements()
        self.choose(tab)
        self.db.write_off_stock.return_value = {"duplicate": True, "written_off": None}
        self.submit(tab, {"qty": "2", "reason": "Порча"})
        self.root.update()
        self.assertEqual(tab.status["text"], W.LOSS_DUPLICATE)

    def test_same_attempt_keeps_the_key_and_changed_content_gets_a_new_one(self):
        tab = self.make_movements()
        self.choose(tab)
        self.db.write_off_stock.side_effect = dbm.AppError("Нет связи с сервером.", "network")
        values = {"qty": "2", "reason": "Порча"}
        self.submit(tab, values)
        self.submit(tab, values)
        first, second = (c.args[0] for c in self.db.write_off_stock.call_args_list)
        self.assertEqual(first, second)                                  # повтор без изменений — тот же ключ
        self.assertEqual(tab.unconfirmed, first)
        self.assertEqual(self.askyesno.call_count, 2)                     # только подтверждения самого списания
        self.submit(tab, {"qty": "3", "reason": "Порча"})
        self.assertEqual(self.askyesno.call_count, 4)                     # вопрос списания и вопрос о неподтверждённой попытке
        self.assertIn("могло выполниться", self.askyesno.call_args.args[1])
        third = self.db.write_off_stock.call_args.args[0]
        self.assertNotEqual(first, third)

    def test_declining_the_unconfirmed_question_sends_nothing(self):
        tab = self.make_movements()
        self.choose(tab)
        self.db.write_off_stock.side_effect = dbm.AppError("Нет связи с сервером.", "network")
        self.submit(tab, {"qty": "2", "reason": "Порча"})
        self.askyesno.side_effect = [True, False]
        self.submit(tab, {"qty": "3", "reason": "Порча"})
        self.assertEqual(self.db.write_off_stock.call_count, 1)

    def test_server_refusal_clears_the_unconfirmed_mark_but_keeps_the_key(self):
        tab = self.make_movements()
        self.choose(tab)
        self.db.write_off_stock.side_effect = dbm.AppError("Нет связи с сервером.", "network")
        values = {"qty": "2", "reason": "Порча"}
        self.submit(tab, values)
        self.db.write_off_stock.side_effect = dbm.AppError("Операция не выполнена: недостаточно продуктов на складе.", "stock")
        self.submit(tab, values)
        self.assertIsNone(tab.unconfirmed)
        self.assertEqual(tab.status["text"], "Операция не выполнена: недостаточно продуктов на складе.")
        self.changed.assert_not_called()
        self.assertEqual(self.db.write_off_stock.call_args_list[0].args[0], self.db.write_off_stock.call_args_list[1].args[0])

    def test_double_click_sends_one_request(self):
        tab = self.make_movements()
        self.choose(tab)
        dialog = self.open_dialog(tab)
        with mock.patch.object(ui_base.threading, "Thread", HeldThread):
            dialog.on_submit({"qty": "2", "reason": "Порча"})
            self.root.update()
            self.assertTrue(tab.busy)
            for btn in (tab.write_off_btn, tab.ledger_btn, tab.reload_btn):
                self.assertEqual(str(btn["state"]), "disabled")
            self.assertEqual(str(tab.product_box["state"]), "disabled")
            tab.write_off()
            tab.ledger()
            tab.reload()
            self.assertEqual(len(HeldThread.started), 1)
            HeldThread.started.pop()()
            self.root.update()
            HeldThread.started.pop()()
            self.root.update()
        self.assertEqual(self.db.write_off_stock.call_count, 1)
        self.assertFalse(tab.busy)
        self.assertEqual(str(tab.product_box["state"]), "readonly")

    def test_closing_during_a_request_is_silent(self):
        tab = self.make_movements()
        self.choose(tab)
        dialog = self.open_dialog(tab)
        with mock.patch.object(ui_base.threading, "Thread", HeldThread):
            dialog.on_submit({"qty": "2", "reason": "Порча"})
            tab.destroy()
            HeldThread.started.pop()()
            self.root.update()
        self.assertFalse(self.showerror.called)
        self.changed.assert_not_called()

    # ---------- сверка ----------

    def test_ledger_without_differences(self):
        tab = self.make_movements()
        tab.ledger()
        self.root.update()
        self.assertEqual(tab.status["text"], "Сверка: расхождений между журналом и остатками нет.")

    def test_ledger_with_differences_opens_a_read_only_window(self):
        tab = self.make_movements()
        self.db.check_stock_ledger.return_value = [{"product_id": 1, "name": "Мука", "stock": D("3"), "ledger": D("2.5"), "last_balance": None}]
        tab.ledger()
        self.root.update()
        self.assertIn("расхождения (1)", tab.status["text"])
        windows = [w for w in tab.winfo_children() if isinstance(w, W.LedgerWindow)]
        self.assertEqual(len(windows), 1)
        window = windows[0]
        self.addCleanup(window.destroy)
        self.assertEqual(window.tree.item("0", "values"), ("Мука", "3", "2.5", "—"))
        self.assertEqual([t for t in self.db.mock_calls if t[0].startswith(("write_", "save_"))], [])


class PanelIntegrationTest(UiCase):
    def test_tab_is_wired_and_stock_changes_mark_other_tabs(self):
        self.db.probe_warehouse.return_value = {"19": True, "20": True, "21": True}
        panel = W.WarehousePanel(self.root, self.db, self.auth)
        panel.pack(fill="both", expand=True)
        self.addCleanup(lambda: panel.winfo_exists() and panel.destroy())
        self.root.update()
        self.assertIsInstance(panel.movements_tab, W.MovementsTab)
        self.assertEqual(panel.notebook.tab(panel.movements_tab, "text"), "Движения")
        self.assertEqual(self.db.load_stock_movements.call_count, 0)
        panel.notebook.select(panel.movements_tab)
        self.root.update()
        calls = self.db.load_stock_products.call_count
        panel.notebook.select(panel.products_tab)
        panel.notebook.select(panel.movements_tab)
        self.root.update()
        self.assertGreater(self.db.load_stock_products.call_count, calls)         # каждый показ вкладки перечитывает данные
        panel._stock_changed()
        self.assertTrue(panel.products_tab.stale and panel.movements_tab.stale)
        panel.movements_tab.on_stock_changed()
        self.assertTrue(panel.products_tab.stale)


# ============================================================ Сверка с SQL (чтение файлов миграций 19 и 21)
class MovementsSqlContractTest(unittest.TestCase):
    def test_rpc_names_and_parameters(self):
        db, rpc = make_db({"stock_product_history": [], "stock_ledger_check": [], "stock_write_off": {"duplicate": False, "written_off": 1}})
        db.load_stock_movements(1)
        db.check_stock_ledger()
        db.write_off_stock(KEY, 1, "1", "Порча")
        used = dict(rpc.calls)
        self.assertEqual(set(used), {"stock_product_history", "stock_ledger_check", "stock_write_off"})
        for name, sql in (("stock_product_history", SQL19), ("stock_ledger_check", SQL19), ("stock_write_off", SQL21)):
            with self.subTest(name):
                allowed, required = sql_params(sql, name)
                self.assertLessEqual(set(used[name]), allowed)
                self.assertGreaterEqual(set(used[name]), required)
        self.assertEqual(sql_params(SQL21, "stock_write_off")[0] - set(used["stock_write_off"]), {"p_order_id"})     # заказ необязателен и не отправляется

    def test_kinds_match_the_check_constraint(self):
        match = re.search(r"kind\s+text not null check \(kind in \(([^)]*'receipt'[^)]*)\)\)", SQL19)
        self.assertEqual(tuple(re.findall(r"'(\w+)'", match.group(1))), dbm.MOVEMENT_KINDS)

    def test_history_answer_fields_and_limit(self):
        body = func_text(SQL19, "stock_product_history")
        keys = set(re.findall(r"'(\w+)', (?:m|pr)\.", body))
        self.assertEqual(keys, {"id", "created_at", "delta", "balance_after", "kind", "order_id", "ref_id", "reason", "unit_cost", "actor_name", "actor_kind"})
        self.assertIn("least(greatest(coalesce(p_limit, 200), 1), 1000)", body)
        self.assertGreaterEqual(1000, dbm.MOVEMENT_LIMIT)
        self.assertIn("order by m.id desc", body)                          # новые первыми: порядок и отсечение лимита задаёт сервер
        self.assertIn("perform public._require_admin();", body)
        self.assertNotRegex(body.split("returns jsonb")[0], r"p_kind|p_from|p_to")      # фильтров по виду и периоду у сервера нет

    def test_ledger_answer_fields(self):
        body = func_text(SQL19, "stock_ledger_check")
        self.assertEqual(set(re.findall(r"'(\w+)', ", body)), {"product_id", "name", "stock", "ledger", "last_balance"})
        self.assertIn("perform public._require_admin();", body)

    def test_write_off_rules(self):
        body = func_text(SQL21, "stock_write_off")
        self.assertIn("perform public._require_admin();", body)
        self.assertIn("length(v_reason) < 3 or length(v_reason) > 300", body)
        self.assertIn("_scale_ok(p_qty, 6)", body)
        self.assertIn("p_qty >= 1000000000", body)
        self.assertIn("p_qty > v_have", body)
        self.assertIn("'INSUFFICIENT_STOCK'", body)
        self.assertIn("_op_replay('loss', p_op_key, v_hash)", body)
        self.assertIn("'duplicate', true", body)
        self.assertIn("'duplicate', false, 'written_off', p_qty", body)
        self.assertEqual(dbm.RECEIPT_QTY_PLACES, 6)


# ============================================================ Границы этапа
class StageEBoundariesTest(unittest.TestCase):
    def test_no_later_stage_calls(self):
        for path in ("db.py", "ui_warehouse.py", "ui_warehouse_recipes.py", "ui_warehouse_receipts.py"):
            source = (ROOT / path).read_text(encoding="utf-8")
            for needle in ("stock_check_items", "admin_stock_adjust", "admin_create_count", "admin_confirm_count"):
                self.assertNotIn(needle, source, f"{path}: {needle}")

    def test_cash_screens_do_not_touch_movements(self):
        for name in ("ui_order.py", "ui_orders.py", "ui_admin_panels.py", "ui_kitchen.py", "ui_kitchen_menu.py", "ui_shell.py", "main.py"):
            source = (ROOT / name).read_text(encoding="utf-8")
            for needle in ("write_off_stock", "load_stock_movements", "check_stock_ledger", "MovementsTab", "stock_write_off"):
                self.assertNotIn(needle, source, f"{name}: {needle}")

    def test_probe_features_is_unchanged_and_no_extra_methods(self):
        db, _ = make_db()
        self.assertEqual(list(db.probe_features()), ["10 Удаление заказов", "11 Надбавка 10% и аннулирование", "12 Кассовые смены", "13 Управление сотрудниками",
                                                      "14 Отчёты и категории", "16 Категории меню"])
        for name in ("check_stock_items", "adjust_stock", "load_counts", "save_count", "load_stock_history"):
            self.assertFalse(hasattr(dbm.Database, name), name)

    def test_clean_imports(self):
        import subprocess
        import tempfile
        for module in ("ui_warehouse", "db", "ui_shell"):
            with tempfile.TemporaryDirectory() as tmp:
                result = subprocess.run([sys.executable, "-E", "-c", f"import sys; sys.path.insert(0, {str(ROOT)!r}); import {module}"], cwd=tmp,
                                        capture_output=True, text=True, timeout=60)
                self.assertEqual(result.returncode, 0, f"{module}: {result.stderr}")


if __name__ == "__main__":
    unittest.main()
