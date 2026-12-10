"""Этап G раздела «Склад» (docs/WAREHOUSE_UI_IMPLEMENTATION_PLAN.md, раздел 21): сквозная проверка согласованности клиента и миграций 19–21.

Цепочка: товары → поставщики → поступления → рецепты → движения → касса и заказы. Эти тесты не заменяют тесты этапов A–F, а проверяют то, что видно только
целиком: каждая серверная функция либо используется, либо явно не используется; границы и коды ошибок совпадают с SQL; роли; обновление данных между вкладками.

Запуск из папки проекта:  python3.12 -m unittest discover -s tests -p "test_warehouse_final.py" -v
Без подключения к Supabase и к любой базе: SQL читается как текст, база подменена заглушкой.
"""

import re
import sys
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

import db as dbm  # noqa: E402
import ui_warehouse as W  # noqa: E402
from test_warehouse_products import FakeDialog, UiCase, func_text, product  # noqa: E402

SQL = {n: (ROOT / "sql" / f).read_text(encoding="utf-8") for n, f in ((19, "19_stock_core.sql"), (20, "20_stock_receipts.sql"), (21, "21_recipes_and_sales.sql"))}
ALL_SQL = "\n".join(SQL.values())
DB_SOURCE = (ROOT / "db.py").read_text(encoding="utf-8")
# Клиентские функции миграций 19–21, которые интерфейс сознательно не вызывает
NOT_USED = {
    "admin_add_unit": "добавление единиц измерения вне объёма разделов A–F (решение владельца, раздел 15.1)",
    "convert_qty": "внутренняя: у authenticated EXECUTE отозван",
    "stock_check_items": "предпроверка корзины необязательна и не решена владельцем (раздел 20.3)",
}


def client_functions():
    return sorted(f for f in set(re.findall(r"create function public\.(\w+)\(", ALL_SQL)) if not f.startswith("_"))


def used_rpcs():
    """Складские вызовы: все они передают единый текст WAREHOUSE_MISSING на случай, если функции нет на сервере."""
    return set(re.findall(r'_rpc\(\s*"(\w+)",.{0,400}?WAREHOUSE_MISSING', DB_SOURCE, re.S))


class ContractTest(unittest.TestCase):
    def test_every_client_function_is_used_or_explicitly_not_used(self):
        used = used_rpcs()
        unused = {f for f in client_functions() if f not in used}
        self.assertEqual(unused, set(NOT_USED), "новая серверная функция без вызова из приложения или лишняя запись в NOT_USED")

    def test_every_used_rpc_exists_in_the_migrations_and_is_granted_to_clients(self):
        defined = set(re.findall(r"create function public\.(\w+)\(", ALL_SQL))
        granted = set()
        for array in re.findall(r"array\[((?:\s*'\w+',?\s*)+)\]", ALL_SQL):
            granted |= set(re.findall(r"'(\w+)'", array))
        for name in sorted(used_rpcs()):
            with self.subTest(name):
                self.assertIn(name, defined)
                self.assertIn(name, granted)

    def test_all_raised_codes_have_texts_without_internal_details(self):
        raised = set(re.findall(r"message = '([A-Z][A-Z_0-9]+)'", ALL_SQL))
        self.assertGreater(len(raised), 30)
        self.assertEqual(sorted(raised - set(dbm.RPC_ERRORS)), [], "код сервера без текста для пользователя")
        for code in sorted(raised):
            kind, text = dbm.RPC_ERRORS[code]
            with self.subTest(code):
                self.assertTrue(text and text[0].isupper() or text[0].isdigit(), text)
                self.assertNotRegex(text.replace("{details}", ""), r"\b(?:P0001|P0002|22023|23505|42501)\b|[A-Z]{3,}_[A-Z_]{3,}")
                self.assertIn(kind, {"auth", "forbidden", "invalid", "stock", "order_changed", "menu_changed", "network"})

    def test_client_limits_match_the_sql(self):
        checks = [
            (dbm.MAX_PRODUCT_NAME, func_text(SQL[19], "admin_save_stock_product"), r"_json_text\(p_data, 'name', (\d+)\)"),
            (dbm.MAX_PRODUCT_NOTE, func_text(SQL[19], "admin_save_stock_product"), r"_json_text\(p_data, 'note', (\d+)\)"),
            (dbm.MAX_CATEGORY_NAME, func_text(SQL[19], "admin_save_stock_category"), r"_json_text\(p_data, 'name', (\d+)\)"),
            (dbm.MAX_SUPPLIER_NAME, func_text(SQL[19], "admin_save_supplier"), r"_json_text\(p_data, 'name', (\d+)\)"),
            (dbm.MAX_SUPPLIER_COMMENT, func_text(SQL[19], "admin_save_supplier"), r"_json_text\(p_data, 'comment', (\d+)\)"),
            (dbm.MAX_CONTACT_VALUE, func_text(SQL[19], "admin_save_supplier_contact"), r"_json_text\(p_data, 'value', (\d+)\)"),
            (dbm.MAX_CONTACT_NOTE, func_text(SQL[19], "admin_save_supplier_contact"), r"_json_text\(p_data, 'note', (\d+)\)"),
            (dbm.MAX_UNIT_CODE, func_text(SQL[20], "_receipt_norm_lines"), r"_json_text\(e, 'unit', (\d+)\)"),
            (dbm.MAX_UNIT_CODE, func_text(SQL[21], "admin_set_recipe"), r"_json_text\(e, 'unit', (\d+)\)"),
            (dbm.MAX_RECEIPT_LINES, func_text(SQL[20], "_receipt_norm_lines"), r"jsonb_array_length\(p_lines\) not between 1 and (\d+)"),
            (dbm.MAX_RECIPE_LINES, func_text(SQL[21], "admin_set_recipe"), r"jsonb_array_length\(p_lines\) > (\d+)"),
            (dbm.STOCK_QTY_PLACES, func_text(SQL[19], "admin_save_stock_product"), r"_scale_ok\(v_min, (\d+)\)"),
            (dbm.RECEIPT_QTY_PLACES, func_text(SQL[20], "_receipt_norm_lines"), r"_scale_ok\(v_qty, (\d+)\)"),
            (dbm.RECEIPT_PRICE_PLACES, func_text(SQL[20], "_receipt_norm_lines"), r"_scale_ok\(v_price, (\d+)\)"),
            (dbm.STOCK_PRICE_PLACES, func_text(SQL[20], "admin_set_purchase_price"), r"_scale_ok\(p_price, (\d+)\)"),
            (dbm.RECEIPT_QTY_PLACES, func_text(SQL[21], "stock_write_off"), r"_scale_ok\(p_qty, (\d+)\)"),
            (dbm.RECEIPT_QTY_PLACES, func_text(SQL[21], "admin_set_recipe"), r"_scale_ok\(v_qty, (\d+)\)"),
        ]
        for client, body, pattern in checks:
            with self.subTest(pattern=pattern):
                match = re.search(pattern, body)
                self.assertIsNotNone(match, pattern)
                self.assertEqual(client, int(match.group(1)))

    def test_reason_limits_and_list_limits(self):
        for fn, sql in (("admin_cancel_receipt", 20), ("admin_set_purchase_price", 20), ("stock_write_off", 21), ("stock_return_selected", 21)):
            with self.subTest(fn):
                body = func_text(SQL[sql], fn)
                self.assertRegex(body, r"length\(v_reason\) < 3 or length\(v_reason\) > 300")
        self.assertEqual(dbm.MAX_PRICE_REASON, 300)
        self.assertLessEqual(dbm.RECEIPT_LIST_LIMIT, 500)
        self.assertIn("500", func_text(SQL[20], "admin_receipts_list"))
        self.assertLessEqual(dbm.MOVEMENT_LIMIT, 1000)
        self.assertIn("1000", func_text(SQL[19], "stock_product_history"))
        self.assertLessEqual(dbm.PRICE_HISTORY_LIMIT, 1000)

    def test_roles_in_the_database_functions(self):
        staff = {"stock_check_items", "order_stock_info"}
        for fn in client_functions():
            body = func_text(SQL[19 if fn in re.findall(r"create function public\.(\w+)\(", SQL[19]) else 20 if fn in re.findall(r"create function public\.(\w+)\(", SQL[20]) else 21], fn)
            with self.subTest(fn):
                if fn in staff:
                    self.assertIn("_require_staff()", body)
                elif fn != "convert_qty":
                    self.assertIn("_require_admin()", body)

    def test_nothing_from_later_work_is_called(self):
        for needle in ("admin_stock_adjust", "admin_create_count", "admin_confirm_count", "admin_cancel_count", "admin_count_get", "admin_counts_list", "admin_set_count_line", "stock_check_items"):
            self.assertNotIn(f'"{needle}"', DB_SOURCE)
        for path in ROOT.glob("ui_*.py"):
            source = path.read_text(encoding="utf-8")
            self.assertNotRegex(source, r"\.rpc\(|client\.", path.name)           # интерфейс не ходит к серверу мимо Database


class RolesAndScreensTest(unittest.TestCase):
    def test_warehouse_is_only_in_the_admin_shell(self):
        shell = (ROOT / "ui_shell.py").read_text(encoding="utf-8")
        self.assertEqual(shell.count("WarehousePanel("), 1)
        for name in ("ui_order.py", "ui_orders.py", "ui_kitchen.py", "ui_kitchen_menu.py", "main.py"):
            self.assertNotIn("WarehousePanel", (ROOT / name).read_text(encoding="utf-8"), name)
        self.assertNotIn("ui_warehouse", (ROOT / "ui_order.py").read_text(encoding="utf-8"))

    def test_only_active_products_and_suppliers_reach_the_operations(self):
        receipts = (ROOT / "ui_warehouse_receipts.py").read_text(encoding="utf-8")
        self.assertIn('if p["active"]', receipts)
        self.assertIn('if s["active"]', receipts)
        recipes = (ROOT / "ui_warehouse_recipes.py").read_text(encoding="utf-8")
        self.assertIn('if p["active"]', recipes)
        self.assertIn('if not r.get("archived")', (ROOT / "ui_warehouse.py").read_text(encoding="utf-8"))          # архивные блюда не попадают в рецепты

    def test_clean_imports_of_every_warehouse_and_cash_module(self):
        import subprocess
        import tempfile
        for module in ("db", "ui_warehouse", "ui_warehouse_receipts", "ui_warehouse_recipes", "ui_order", "ui_orders", "ui_shell", "main"):
            with tempfile.TemporaryDirectory() as tmp:
                result = subprocess.run([sys.executable, "-E", "-c", f"import sys; sys.path.insert(0, {str(ROOT)!r}); import {module}"], cwd=tmp,
                                        capture_output=True, text=True, timeout=60)
                self.assertEqual(result.returncode, 0, f"{module}: {result.stderr[-300:]}")

    def test_probe_features_unchanged(self):
        self.assertEqual(len(re.findall(r'"\d\d [^"]+"', (ROOT / "db.py").read_text(encoding="utf-8").split("def probe_features")[1].split("def probe_warehouse")[0])), 6)


class ChainTest(UiCase):
    """Все вкладки раздела в одной панели: просмотр ничего не пишет, данные между вкладками остаются свежими."""

    WRITES = ("save_", "set_", "create_", "update_", "confirm_", "cancel_", "delete_", "write_off", "return_", "add_")

    def make_panel(self):
        self.db.probe_warehouse.return_value = {"19": True, "20": True, "21": True}
        self.db.load_all_menu.return_value = []
        self.db.load_suppliers.return_value = []
        self.db.load_receipts.return_value = []
        panel = W.WarehousePanel(self.root, self.db, self.auth)
        panel.pack(fill="both", expand=True)
        self.addCleanup(lambda: panel.winfo_exists() and panel.destroy())
        self.root.update()
        return panel

    def test_viewing_every_tab_reads_only(self):
        panel = self.make_panel()
        for tab in (panel.suppliers_tab, panel.receipts_tab, panel.recipes_tab, panel.movements_tab, panel.products_tab):
            panel.notebook.select(tab)
            self.root.update()
        written = [c[0] for c in self.db.mock_calls if c[0].startswith(self.WRITES)]
        self.assertEqual(written, [])
        self.assertEqual(self.errors, [])
        self.assertEqual(panel.notebook.tab(5, "state"), "disabled")                # инвентаризация — после миграции 22

    def test_a_new_product_is_visible_in_movements_after_switching_tabs(self):
        self.db.load_stock_products.return_value = [product(id=1, name="Мука", unit="кг")]
        panel = self.make_panel()
        panel.notebook.select(panel.movements_tab)
        self.root.update()
        self.assertEqual(list(panel.movements_tab.product_box["values"]), ["Мука (кг)"])
        self.db.load_stock_products.return_value = [product(id=1, name="Мука", unit="кг"), product(id=2, name="Сахар", unit="кг")]
        panel.notebook.select(panel.products_tab)
        panel.notebook.select(panel.movements_tab)
        self.root.update()
        self.assertEqual(list(panel.movements_tab.product_box["values"]), ["Мука (кг)", "Сахар (кг)"])

    def test_write_off_and_receipt_changes_make_the_products_tab_reread(self):
        self.db.load_stock_products.return_value = [product(id=1, name="Мука", unit="кг", stock=5)]
        panel = self.make_panel()
        panel.notebook.select(panel.movements_tab)
        self.root.update()
        self.assertFalse(panel.products_tab.stale)
        self.db.write_off_stock.return_value = {"duplicate": False, "written_off": 1}
        self.db.load_stock_movements.return_value = []
        panel.movements_tab.product_box.set("Мука (кг)")
        panel.movements_tab._selection_changed()
        self.root.update()
        with mock.patch.object(W.messagebox, "askyesno", return_value=True), mock.patch.object(W, "FormDialog", FakeDialog):
            panel.movements_tab.write_off()
            FakeDialog.created[-1].on_submit({"qty": "1", "reason": "Порча"})
        self.root.update()
        self.assertTrue(panel.products_tab.stale)
        self.db.load_stock_products.return_value = [product(id=1, name="Мука", unit="кг", stock=4)]
        calls = self.db.load_stock_products.call_count
        panel.notebook.select(panel.products_tab)
        self.root.update()
        self.assertGreater(self.db.load_stock_products.call_count, calls)
        panel.receipts_tab.on_stock_changed()
        self.assertTrue(panel.products_tab.stale)


class DocumentationTest(unittest.TestCase):
    def test_documents_record_the_completion_and_the_missing_real_check(self):
        for path in ("CHANGELOG.md", "docs/DEVELOPMENT.md", "docs/WAREHOUSE.md", "docs/WAREHOUSE_UI_IMPLEMENTATION_PLAN.md"):
            text = (ROOT / path).read_text(encoding="utf-8")
            self.assertIn("этап g", text.lower(), path)
        plan = (ROOT / "docs" / "WAREHOUSE_UI_IMPLEMENTATION_PLAN.md").read_text(encoding="utf-8")
        self.assertIn("Этапы A–G реализованы", plan)
        self.assertIn("не выполнялась", plan)


if __name__ == "__main__":
    unittest.main()
