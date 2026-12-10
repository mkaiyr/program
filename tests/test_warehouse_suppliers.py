"""Этап C раздела «Склад» (docs/WAREHOUSE_UI_IMPLEMENTATION_PLAN.md, раздел 17): вкладка «Поставщики».

Запуск из папки проекта:  python3.12 -m unittest discover -s tests -p "test_warehouse_suppliers.py" -v
Без подключения к Supabase и к любой базе: у Database подменён клиент, вкладка получает заглушку базы, диалоги заменены записывающими заглушками.
Группа «сверка с SQL» только читает файлы миграций 19 и 20. Поведение складских функций на PostgreSQL проверяют SQL-тесты в sql/tests/.
"""

import re
import sys
import unittest
from decimal import Decimal
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

import httpx  # noqa: E402

import db as dbm  # noqa: E402
import ui_base  # noqa: E402
import ui_warehouse as W  # noqa: E402
from test_warehouse_products import (SQL19, FakeDialog, HeldThread, UiCase, all_texts, api_error, func_text, make_db, sql_params)  # noqa: E402

D = Decimal


def raw_supplier(**fields):
    row = {"id": 1, "name": "Рынок", "comment": "", "active": True, "contacts": []}
    row.update(fields)
    return row


def supplier(**fields):
    """Поставщик после db.load_suppliers."""
    row = raw_supplier(**fields)
    return {**row, "comment": row["comment"] or "", "contacts": [{**c, "note": c.get("note") or ""} for c in row["contacts"]]}


def contact(id=10, kind="phone", value="+7 701 000 00 00", note=""):
    return {"id": id, "kind": kind, "value": value, "note": note}


# ============================================================ Слой БД
class SuppliersDbTest(unittest.TestCase):
    def test_load_params_and_shape(self):
        db, rpc = make_db({"admin_list_suppliers": [raw_supplier(comment=None, contacts=[contact(note=None)])]})
        rows = db.load_suppliers()
        self.assertEqual(rpc.calls, [("admin_list_suppliers", {})])
        self.assertEqual(rows[0]["comment"], "")
        self.assertEqual(rows[0]["contacts"][0]["note"], "")

    def test_bad_shapes_are_rejected(self):
        for answer in ({"a": 1}, [{"id": 1}], [raw_supplier(active="да")], [raw_supplier(contacts=None)], [raw_supplier(contacts=[{"id": 1}])],
                       [raw_supplier(name=None)], [None]):
            with self.subTest(answer=answer):
                db, _ = make_db({"admin_list_suppliers": answer})
                with self.assertRaises(dbm.AppError) as ctx:
                    db.load_suppliers()
                self.assertIn("неожиданный ответ", str(ctx.exception))

    def test_create_and_edit_send_only_name_and_comment(self):
        db, rpc = make_db({"admin_save_supplier": {"supplier_id": 4}})
        self.assertEqual(db.save_supplier(None, "  Рынок ", " у входа "), 4)
        self.assertEqual(rpc.calls[-1], ("admin_save_supplier", {"p_id": None, "p_data": {"name": "Рынок", "comment": "у входа"}}))
        db.save_supplier(4, "Рынок", "")
        self.assertEqual(rpc.calls[-1], ("admin_save_supplier", {"p_id": 4, "p_data": {"name": "Рынок", "comment": ""}}))

    def test_activity_is_a_separate_request_with_only_active(self):
        db, rpc = make_db({"admin_save_supplier": {"supplier_id": 4}})
        db.set_supplier_active(4, False)
        self.assertEqual(rpc.calls[-1], ("admin_save_supplier", {"p_id": 4, "p_data": {"active": False}}))
        db.set_supplier_active(4, True)
        self.assertEqual(rpc.calls[-1][1]["p_data"], {"active": True})

    def test_supplier_input_limits_before_any_request(self):
        db, rpc = make_db({"admin_save_supplier": {"supplier_id": 1}})
        for name, comment in (("", ""), ("   ", ""), ("я" * 101, ""), ("Рынок", "я" * 501)):
            with self.subTest(name=name[:3], comment=comment[:3]), self.assertRaises(dbm.AppError):
                db.save_supplier(None, name, comment)
        self.assertEqual(rpc.calls, [])
        db.save_supplier(None, "я" * 100, "я" * 500)
        self.assertEqual(len(rpc.calls), 1)

    def test_contact_payload_and_limits(self):
        db, rpc = make_db({"admin_save_supplier_contact": {"contact_id": 7}})
        self.assertEqual(db.save_supplier_contact(4, None, "phone", " +7 701 ", " основной "), 7)
        self.assertEqual(rpc.calls[-1], ("admin_save_supplier_contact", {"p_supplier_id": 4, "p_id": None,
                                                                          "p_data": {"kind": "phone", "value": "+7 701", "note": "основной"}}))
        db.save_supplier_contact(4, 7, "email", "a@b.kz", "")
        self.assertEqual(rpc.calls[-1][1]["p_id"], 7)
        self.assertEqual(set(rpc.calls[-1][1]["p_data"]), {"kind", "value", "note"})
        before = len(rpc.calls)
        for kind, value, note in (("fax", "1", ""), (None, "1", ""), ("phone", "", ""), ("phone", "   ", ""), ("phone", "я" * 201, ""), ("phone", "1", "я" * 201)):
            with self.subTest(kind=kind, value=value[:3], note=note[:3]), self.assertRaises(dbm.AppError):
                db.save_supplier_contact(4, None, kind, value, note)
        self.assertEqual(len(rpc.calls), before)
        db.save_supplier_contact(4, None, "other", "я" * 200, "я" * 200)
        self.assertEqual(len(rpc.calls), before + 1)

    def test_contact_kinds_are_the_five_of_the_server(self):
        self.assertEqual(dbm.CONTACT_KINDS, ("person", "phone", "email", "address", "other"))
        self.assertEqual(set(W.CONTACT_LABELS), set(dbm.CONTACT_KINDS))

    def test_delete_contact_params_and_answer(self):
        db, rpc = make_db({"admin_delete_supplier_contact": {"deleted": True}})
        self.assertTrue(db.delete_supplier_contact(7))
        self.assertEqual(rpc.calls, [("admin_delete_supplier_contact", {"p_id": 7})])
        for answer in (None, {"deleted": False}, {"deleted": "yes"}, []):
            db, _ = make_db({"admin_delete_supplier_contact": answer})
            with self.assertRaises(dbm.AppError):
                db.delete_supplier_contact(7)

    def test_bad_save_answers_are_rejected(self):
        for method, name, args in ((lambda d: d.save_supplier(None, "А", ""), "admin_save_supplier", None),
                                   (lambda d: d.save_supplier_contact(1, None, "phone", "1", ""), "admin_save_supplier_contact", None)):
            for answer in (None, {}, {"supplier_id": "1", "contact_id": "1"}, {"supplier_id": True, "contact_id": True}, []):
                db, _ = make_db({name: answer})
                with self.subTest(name=name, answer=answer), self.assertRaises(dbm.AppError):
                    method(db)

    def test_summary_params_and_decimals(self):
        db, rpc = make_db({"supplier_summary": {"supplier_id": 4, "purchases_total": 1250.5, "receipts": [
            {"id": 3, "doc_number": None, "doc_date": "2026-12-01", "total": 1250.5, "status": "confirmed", "confirmed_at": "2026-12-01T10:00:00+00:00"},
            {"id": 2, "doc_number": "А", "doc_date": "2026-11-01", "total": 10, "status": "cancelled", "confirmed_at": None}]}})
        data = db.load_supplier_summary(4)
        self.assertEqual(rpc.calls, [("supplier_summary", {"p_supplier_id": 4})])
        self.assertEqual(data["purchases_total"], D("1250.5"))
        self.assertEqual([r["total"] for r in data["receipts"]], [D("1250.5"), D("10")])
        for answer in (None, {"purchases_total": "5", "receipts": []}, {"purchases_total": 5}, {"purchases_total": 5, "receipts": [{"id": 1, "status": "x", "total": 1}]}):
            db, _ = make_db({"supplier_summary": answer})
            with self.assertRaises(dbm.AppError):
                db.load_supplier_summary(4)

    def test_missing_warehouse_and_network_for_every_method(self):
        calls = {
            "admin_list_suppliers": lambda d: d.load_suppliers(), "admin_save_supplier": lambda d: d.save_supplier(None, "А", ""),
            "admin_save_supplier_contact": lambda d: d.save_supplier_contact(1, None, "phone", "1", ""),
            "admin_delete_supplier_contact": lambda d: d.delete_supplier_contact(1), "supplier_summary": lambda d: d.load_supplier_summary(1)}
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

    def test_server_errors_use_plain_texts(self):
        cases = {"SUPPLIER_NAME_TAKEN": "Поставщик с таким названием уже есть.", "SUPPLIER_NOT_FOUND": "Поставщик не найден. Обновите список.",
                 "CONTACT_NOT_FOUND": "Контакт не найден. Обновите список.", "INVALID_DATA": "Некорректные данные. Проверьте заполнение полей."}
        for message, text in cases.items():
            with self.subTest(message):
                db, _ = make_db({"admin_save_supplier": api_error(message, "23505")})
                with self.assertRaises(dbm.AppError) as ctx:
                    db.save_supplier(None, "А", "")
                self.assertEqual(str(ctx.exception), text)
                self.assertNotRegex(str(ctx.exception), r"23505|[A-Z_]{6,}")

    def test_there_is_no_way_to_delete_a_supplier(self):
        for name in ("delete_supplier", "remove_supplier", "admin_delete_supplier"):
            self.assertFalse(hasattr(dbm.Database, name), name)
        for path in ("db.py", "ui_warehouse.py"):
            source = (ROOT / path).read_text(encoding="utf-8")
            self.assertNotIn('"admin_delete_supplier"', source)
            self.assertNotIn("delete_supplier(", source.replace("delete_supplier_contact(", ""))


# ============================================================ Вкладка
class SuppliersTabTest(UiCase):
    def make_suppliers(self, rows=(), loaded=True):
        self.db.load_suppliers.return_value = list(rows)
        tab = W.SuppliersTab(self.root, self.db, self.auth)
        tab.pack(fill="both", expand=True)
        self.addCleanup(lambda: tab.winfo_exists() and tab.destroy())
        if loaded:
            tab.on_show()
        self.root.update()
        return tab

    def rows(self, tab):
        return [tab.tree.item(i, "values") for i in tab.tree.get_children()]

    def select(self, tab, supplier_id):
        tab.tree.selection_set(str(supplier_id))
        self.root.update()

    def test_data_is_read_on_first_show_only(self):
        tab = self.make_suppliers([supplier()], loaded=False)
        self.db.load_suppliers.assert_not_called()
        self.assertEqual(tab.tree.get_children(), ())
        tab.on_show()
        self.root.update()
        self.assertEqual(self.db.load_suppliers.call_count, 1)
        tab.on_show()
        tab.on_show()
        self.assertEqual(self.db.load_suppliers.call_count, 1)
        self.assertEqual(len(tab.tree.get_children()), 1)

    def test_list_card_and_filters(self):
        rows = [supplier(id=1, name="Рынок", comment="у входа", contacts=[contact(10, "phone", "+7 701"), contact(11, "email", "a@b.kz", "заказы")]),
                supplier(id=2, name="Оптовик", active=False), supplier(id=3, name="Мясной двор", contacts=[contact(12, "person", "Иван")])]
        tab = self.make_suppliers(rows)
        self.assertEqual(self.rows(tab), [("Рынок", "+7 701, a@b.kz", "Активен"), ("Мясной двор", "Иван", "Активен")])
        tab.inactive_var.set(True)
        tab._render()
        self.assertEqual([r[0] for r in self.rows(tab)], ["Рынок", "Оптовик", "Мясной двор"])
        self.assertEqual(self.rows(tab)[1], ("Оптовик", "—", "Отключён"))
        self.assertEqual(tab.tree.item("2", "tags")[0], "off")
        tab.search_var.set("мяс")
        self.root.update()
        self.assertEqual([r[0] for r in self.rows(tab)], ["Мясной двор"])
        tab.search_var.set("")
        self.select(tab, 1)
        self.assertIn("у входа", tab.comment_label["text"])
        contacts = [tab.contacts_tree.item(i, "values") for i in tab.contacts_tree.get_children()]
        self.assertEqual(contacts, [("Телефон", "+7 701", ""), ("Эл. почта", "a@b.kz", "заказы")])

    def test_empty_states(self):
        tab = self.make_suppliers([])
        self.assertEqual(tab.empty_label["text"], "Поставщиков пока нет. Добавьте первого.")
        tab.destroy()
        tab = self.make_suppliers([supplier(name="Рынок")])
        self.assertEqual(tab.empty_label["text"], "")
        tab.search_var.set("zzz")
        self.root.update()
        self.assertEqual(tab.empty_label["text"], "Ничего не найдено.")

    def test_buttons_follow_the_selection(self):
        tab = self.make_suppliers([supplier(contacts=[contact()]), supplier(id=2, name="Оптовик", active=False)])
        buttons = (tab.edit_btn, tab.toggle_btn, tab.summary_btn, tab.add_contact_btn)
        for btn in buttons + (tab.edit_contact_btn, tab.delete_contact_btn):
            self.assertEqual(str(btn["state"]), "disabled")
        self.select(tab, 1)
        for btn in buttons:
            self.assertEqual(str(btn["state"]), "normal")
        self.assertEqual(str(tab.delete_contact_btn["state"]), "disabled")
        tab.contacts_tree.selection_set("10")
        self.root.update()
        self.assertEqual(str(tab.delete_contact_btn["state"]), "normal")
        self.assertEqual(tab.toggle_btn["text"], "Отключить")

    def test_create_and_edit_dialogs(self):
        tab = self.make_suppliers([supplier(id=1, name="Рынок", comment="старый")])
        tab.new()
        dialog = FakeDialog.created[-1]
        self.assertEqual(dialog.keys, ["name", "comment"])
        self.assertIn("Введите название поставщика", dialog.on_submit({"name": " ", "comment": ""}))
        self.assertIn("не длиннее 100", dialog.on_submit({"name": "я" * 101, "comment": ""}))
        self.assertIn("не длиннее 500", dialog.on_submit({"name": "А", "comment": "я" * 501}))
        self.db.save_supplier.assert_not_called()
        self.assertIsNone(dialog.on_submit({"name": " Оптовик ", "comment": "склад"}))
        self.root.update()
        self.db.save_supplier.assert_called_once_with(None, " Оптовик ", "склад")
        self.assertEqual(tab.status["text"], "Поставщик «Оптовик» создан.")
        self.select(tab, 1)
        tab.edit()
        dialog = FakeDialog.created[-1]
        self.assertEqual(dialog.defaults, {"name": "Рынок", "comment": "старый"})
        dialog.on_submit({"name": "Рынок", "comment": "новый"})
        self.root.update()
        self.db.save_supplier.assert_called_with(1, "Рынок", "новый")
        self.assertEqual(tab.status["text"], "Поставщик «Рынок» сохранён.")
        self.assertEqual(tab.tree.selection(), ("1",))

    def test_deactivation_has_a_warning_and_activation_does_not(self):
        tab = self.make_suppliers([supplier(id=1, name="Рынок")])
        self.select(tab, 1)
        self.askyesno.return_value = False
        tab.toggle_active()
        message = self.askyesno.call_args.args[1]
        self.assertIn("Новые накладные на него создать будет нельзя", message)
        self.assertIn("после его включения", message)
        self.db.set_supplier_active.assert_not_called()
        self.askyesno.return_value = True
        tab.toggle_active()
        self.db.set_supplier_active.assert_called_once_with(1, False)
        self.askyesno.reset_mock()
        self.db.load_suppliers.return_value = [supplier(id=1, name="Рынок", active=False)]
        tab.reload()
        tab.inactive_var.set(True)
        tab._render()
        self.select(tab, 1)
        self.assertEqual(tab.toggle_btn["text"], "Включить")
        tab.toggle_active()
        self.askyesno.assert_not_called()
        self.db.set_supplier_active.assert_called_with(1, True)

    def test_contact_dialogs(self):
        tab = self.make_suppliers([supplier(id=1, contacts=[contact(10, "email", "a@b.kz", "заказы")])])
        self.select(tab, 1)
        tab.add_contact()
        dialog = FakeDialog.created[-1]
        self.assertEqual(dialog.keys, ["kind", "value", "note"])
        self.assertEqual(dialog.choices("kind"), ["Контактное лицо", "Телефон", "Эл. почта", "Адрес", "Другое"])
        self.assertIn("Введите значение контакта", dialog.on_submit({"kind": "Телефон", "value": " ", "note": ""}))
        self.assertIn("не длиннее 200", dialog.on_submit({"kind": "Телефон", "value": "я" * 201, "note": ""}))
        self.assertIn("не длиннее 200", dialog.on_submit({"kind": "Телефон", "value": "1", "note": "я" * 201}))
        self.db.save_supplier_contact.assert_not_called()
        self.assertIsNone(dialog.on_submit({"kind": "Телефон", "value": "+7 701", "note": ""}))
        self.root.update()
        self.db.save_supplier_contact.assert_called_once_with(1, None, "phone", "+7 701", "")
        self.assertEqual(tab.status["text"], "Контакт сохранён.")
        self.select(tab, 1)
        tab.contacts_tree.selection_set("10")
        self.root.update()
        tab.edit_contact()
        dialog = FakeDialog.created[-1]
        self.assertEqual(dialog.defaults, {"kind": "Эл. почта", "value": "a@b.kz", "note": "заказы"})
        dialog.on_submit({"kind": "Адрес", "value": "ул. Мира", "note": ""})
        self.root.update()
        self.db.save_supplier_contact.assert_called_with(1, 10, "address", "ул. Мира", "")

    def test_contact_delete_needs_confirmation(self):
        tab = self.make_suppliers([supplier(id=1, contacts=[contact(10, "phone", "+7 701")])])
        self.select(tab, 1)
        tab.contacts_tree.selection_set("10")
        self.root.update()
        self.askyesno.return_value = False
        tab.delete_contact()
        self.assertIn("Удалить контакт", self.askyesno.call_args.args[0])
        self.assertIn("+7 701", self.askyesno.call_args.args[1])
        self.db.delete_supplier_contact.assert_not_called()
        self.askyesno.return_value = True
        tab.delete_contact()
        self.root.update()
        self.db.delete_supplier_contact.assert_called_once_with(10)
        self.assertEqual(tab.status["text"], "Контакт удалён.")

    def test_summary_is_loaded_only_by_the_button(self):
        tab = self.make_suppliers([supplier(id=1, name="Рынок"), supplier(id=2, name="Оптовик")])
        self.select(tab, 1)
        self.select(tab, 2)
        self.db.load_supplier_summary.assert_not_called()
        self.assertEqual(tab.summary_label["text"], "Закупки: нажмите «Закупки…»")
        self.db.load_supplier_summary.return_value = {"purchases_total": D("1250.5"), "receipts": [
            {"id": 3, "status": "confirmed", "total": D("1000")}, {"id": 4, "status": "confirmed", "total": D("250.5")}, {"id": 5, "status": "cancelled", "total": D("10")}]}
        tab.summary()
        self.root.update()
        self.db.load_supplier_summary.assert_called_once_with(2)
        text = tab.summary_label["text"]
        self.assertIn("1 250.50 ₸", text)
        self.assertIn("проведено: 2", text)
        self.assertIn("отменено: 1", text)
        self.select(tab, 1)
        self.assertEqual(tab.summary_label["text"], "Закупки: нажмите «Закупки…»")

    def test_late_summary_for_another_supplier_is_ignored(self):
        tab = self.make_suppliers([supplier(id=1, name="Рынок"), supplier(id=2, name="Оптовик")])
        self.select(tab, 1)
        self.db.load_supplier_summary.return_value = {"purchases_total": D("5"), "receipts": []}
        with mock.patch.object(ui_base.threading, "Thread", HeldThread):
            tab.summary()
            self.select(tab, 2)
            HeldThread.started.pop()()
            self.root.update()
        self.assertEqual(tab.summary_label["text"], "Закупки: нажмите «Закупки…»")

    def test_busy_double_clicks_and_closing(self):
        tab = self.make_suppliers([supplier(id=1)])
        self.select(tab, 1)
        with mock.patch.object(ui_base.threading, "Thread", HeldThread):
            tab.reload()
            self.root.update()
            self.assertTrue(tab.busy)
            for btn in (tab.new_btn, tab.reload_btn, tab.edit_btn, tab.toggle_btn, tab.summary_btn, tab.add_contact_btn):
                self.assertEqual(str(btn["state"]), "disabled")
            tab.reload()
            tab.new()
            tab.edit()
            tab.toggle_active()
            tab.summary()
            tab.add_contact()
            self.assertEqual(len(HeldThread.started), 1)
            self.assertEqual(FakeDialog.created, [])
            HeldThread.started.pop()()
            self.root.update()
        self.assertFalse(tab.busy)
        with mock.patch.object(ui_base.threading, "Thread", HeldThread):
            tab.reload()
            tab.destroy()
            HeldThread.started.pop()()
            self.root.update()
        self.assertFalse(self.showerror.called)

    def test_errors_are_shown(self):
        self.db.load_suppliers.side_effect = dbm.AppError("Сессия истекла. Войдите снова.", "auth")
        self.make_suppliers([])
        self.auth.assert_called_once_with()
        self.db.load_suppliers.side_effect = dbm.AppError(dbm.NO_NETWORK, "network")
        tab = self.make_suppliers([])
        self.assertEqual(self.showerror.call_args.args[0], "Нет связи")
        self.assertEqual(tab.status["text"], dbm.NO_NETWORK)
        self.db.load_suppliers.side_effect = None
        tab = self.make_suppliers([supplier(id=1)])
        self.select(tab, 1)
        tab.edit()
        self.db.save_supplier.side_effect = dbm.AppError("Поставщик с таким названием уже есть.", "invalid")
        FakeDialog.created[-1].on_submit({"name": "Рынок", "comment": ""})
        self.root.update()
        self.assertEqual(tab.status["text"], "Поставщик с таким названием уже есть.")

    def test_there_is_nothing_to_delete_a_supplier_with(self):
        tab = self.make_suppliers([supplier(id=1, contacts=[contact()])])
        texts = [t for t in all_texts(tab) if "удал" in t.lower()]
        self.assertEqual(texts, ["Удалить контакт"])
        source = (ROOT / "ui_warehouse.py").read_text(encoding="utf-8")
        part = source.split("class SuppliersTab")[1].split("class ReceiptsTab")[0]
        self.assertNotIn("delete_supplier(", part)


# ============================================================ Сверка с SQL (чтение файла миграции 19)
class SuppliersSqlContractTest(unittest.TestCase):
    def test_rpc_names_and_parameters(self):
        used = {}
        db, rpc = make_db({"admin_list_suppliers": [], "admin_save_supplier": {"supplier_id": 1}, "admin_save_supplier_contact": {"contact_id": 1},
                           "admin_delete_supplier_contact": {"deleted": True}, "supplier_summary": {"purchases_total": 0, "receipts": []}})
        db.load_suppliers()
        db.save_supplier(None, "А", "")
        db.save_supplier_contact(1, None, "phone", "1", "")
        db.delete_supplier_contact(1)
        db.load_supplier_summary(1)
        used = {name: params for name, params in rpc.calls}
        self.assertEqual(set(used), {"admin_list_suppliers", "admin_save_supplier", "admin_save_supplier_contact", "admin_delete_supplier_contact", "supplier_summary"})
        for name, params in used.items():
            with self.subTest(name):
                allowed, required = sql_params(SQL19, name) if name != "supplier_summary" else sql_params(SQL20_TEXT, name)
                self.assertTrue(set(params) <= allowed)
                self.assertTrue(required <= set(params))

    def test_payload_keys_and_limits(self):
        body = func_text(SQL19, "admin_save_supplier")
        self.assertEqual(set(re.findall(r"_json_\w+\(p_data, '(\w+)'", body)), {"name", "comment", "active"})
        self.assertEqual(int(re.search(r"_json_text\(p_data, 'name', (\d+)\)", body).group(1)), dbm.MAX_SUPPLIER_NAME)
        self.assertEqual(int(re.search(r"_json_text\(p_data, 'comment', (\d+)\)", body).group(1)), dbm.MAX_SUPPLIER_COMMENT)
        contact_body = func_text(SQL19, "admin_save_supplier_contact")
        self.assertEqual(set(re.findall(r"_json_text\(p_data, '(\w+)'", contact_body)), {"kind", "value", "note"})
        self.assertEqual(int(re.search(r"_json_text\(p_data, 'value', (\d+)\)", contact_body).group(1)), dbm.MAX_CONTACT_VALUE)
        self.assertEqual(int(re.search(r"_json_text\(p_data, 'note', (\d+)\)", contact_body).group(1)), dbm.MAX_CONTACT_NOTE)
        kinds = re.search(r"v_kind not in \(([^)]*)\)", contact_body).group(1)
        self.assertEqual(tuple(re.findall(r"'(\w+)'", kinds)), dbm.CONTACT_KINDS)
        tables = SQL19.split("create table public.suppliers")[1].split("create table public.supplier_contacts")[0]
        self.assertIn("length(name) between 1 and 100", tables)
        self.assertIn("length(comment) <= 500", tables)
        self.assertIn("length(btrim(value)) between 1 and 200", SQL19)
        self.assertIn("length(note) <= 200", SQL19)

    def test_answers_contain_the_fields_the_screen_uses(self):
        listing = func_text(SQL19, "admin_list_suppliers")
        for field in ("id", "name", "comment", "active", "contacts", "kind", "value", "note"):
            self.assertIn(f"'{field}'", listing)
        self.assertIn("'supplier_id'", func_text(SQL19, "admin_save_supplier"))
        self.assertIn("'contact_id'", func_text(SQL19, "admin_save_supplier_contact"))
        self.assertIn("'deleted', true", func_text(SQL19, "admin_delete_supplier_contact"))
        summary = func_text(SQL20_TEXT, "supplier_summary")
        for field in ("purchases_total", "receipts", "status", "total", "id"):
            self.assertIn(f"'{field}'", summary)
        self.assertIn("status = 'confirmed'", summary)

    def test_functions_are_closed_to_non_admins_and_suppliers_cannot_be_deleted(self):
        for name in ("admin_list_suppliers", "admin_save_supplier", "admin_save_supplier_contact", "admin_delete_supplier_contact"):
            self.assertIn("perform public._require_admin();", func_text(SQL19, name))
        self.assertIn("perform public._require_admin();", func_text(SQL20_TEXT, "supplier_summary"))
        self.assertNotRegex(SQL19, r"create function public\.\w*delete_supplier\(")
        self.assertIn("references public.suppliers (id) on delete restrict", SQL20_TEXT)


SQL20_TEXT = (ROOT / "sql" / "20_stock_receipts.sql").read_text(encoding="utf-8")


if __name__ == "__main__":
    unittest.main()
