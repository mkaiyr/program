"""Этап D раздела «Склад» (docs/WAREHOUSE_UI_IMPLEMENTATION_PLAN.md, раздел 18): технологические карты — вкладка и редактор рецепта.

Запуск из папки проекта:  python3.12 -m unittest discover -s tests -p "test_warehouse_recipes.py" -v
Без подключения к Supabase и к любой базе: у Database подменён клиент, вкладка и редактор получают заглушку базы, диалоги заменены записывающими
заглушками. Группа «сверка с SQL» только читает файл миграции 21. Поведение складских функций на PostgreSQL проверяют SQL-тесты в sql/tests/.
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
import ui_warehouse_recipes as RE  # noqa: E402
from test_warehouse_products import FakeDialog, HeldThread, UiCase, all_texts, api_error, func_text, make_db, product, sql_params  # noqa: E402
from test_warehouse_receipts import UNITS, replace  # noqa: E402

D = Decimal
SQL21 = (ROOT / "sql" / "21_recipes_and_sales.sql").read_text(encoding="utf-8")
REAL_INGREDIENT_DIALOG = RE.IngredientDialog


def raw_rline(**fields):
    line = {"product_id": 1, "product": "Мука", "qty": 200, "unit": "г", "storage_unit": "кг", "qty_storage": 0.2}
    line.update(fields)
    return line


def raw_recipe(state="ok", lines=None, **fields):
    data = {"item_id": 7, "state": state, "lines": [raw_rline()] if lines is None else lines}
    data.update(fields)
    return data


def recipe(**kwargs):
    return dbm._check_recipe(raw_recipe(**kwargs))


def raw_cost(**fields):
    data = {"item_id": 7, "state": "ok", "cost": 16, "complete": True,
            "lines": [{"product_id": 1, "product": "Мука", "qty_storage": 0.2, "storage_unit": "кг", "purchase_price": 80, "cost": 16}]}
    data.update(fields)
    return data


def cost(**fields):
    return dbm._check_recipe_cost(raw_cost(**fields))


def dish(id=7, code=1001, name="Бургер", category="Основное", archived=False):
    return {"id": id, "code": code, "name": name, "category": category, "price": D("3000"), "is_available": True, "station": "kitchen", "status": "on_sale",
            "archived": archived}


def rline(product_id=1, qty="200", unit="г"):
    return {"product_id": product_id, "qty": D(qty), "unit": unit}


# ============================================================ Слой БД
class RecipesDbTest(unittest.TestCase):
    def test_load_recipe_params_and_decimals(self):
        db, rpc = make_db({"admin_get_recipe": raw_recipe(lines=[raw_rline(), raw_rline(product_id=2, product="Соль", qty=0.5, unit="кг", storage_unit="г", qty_storage=None)])})
        data = db.load_recipe(7)
        self.assertEqual(rpc.calls, [("admin_get_recipe", {"p_item_id": 7})])
        self.assertEqual(data["state"], "ok")
        self.assertEqual((data["lines"][0]["qty"], data["lines"][0]["qty_storage"]), (D("200"), D("0.2")))
        self.assertIsNone(data["lines"][1]["qty_storage"])
        self.assertEqual(data["lines"][1]["qty"], D("0.5"))

    def test_bad_recipe_and_cost_shapes_are_rejected(self):
        for answer in (None, [], {"state": "ok"}, raw_recipe(state="done"), raw_recipe(lines="x"), raw_recipe(lines=[{"product_id": 1}]), raw_recipe(lines=[raw_rline(qty="1")]),
                       raw_recipe(lines=[raw_rline(storage_unit=None)]), raw_recipe(item_id="7"), raw_recipe(lines=[raw_rline(qty_storage="1")])):
            with self.subTest(recipe=str(answer)[:50]):
                db, _ = make_db({"admin_get_recipe": answer})
                with self.assertRaises(dbm.AppError) as ctx:
                    db.load_recipe(7)
                self.assertIn("неожиданный ответ", str(ctx.exception))
        for answer in (None, [], raw_cost(state="x"), raw_cost(complete="да"), raw_cost(cost="16"), raw_cost(lines=None), raw_cost(lines=[{"product_id": 1}]),
                       raw_cost(lines=[{"product_id": 1, "product": "М", "qty_storage": "1", "storage_unit": "кг", "purchase_price": None, "cost": None}])):
            with self.subTest(cost=str(answer)[:50]):
                db, _ = make_db({"admin_recipe_cost": answer})
                with self.assertRaises(dbm.AppError):
                    db.load_recipe_cost(7)

    def test_cost_params_and_values(self):
        db, rpc = make_db({"admin_recipe_cost": raw_cost(cost=16.5, complete=False)})
        data = db.load_recipe_cost(7)
        self.assertEqual(rpc.calls, [("admin_recipe_cost", {"p_item_id": 7})])
        self.assertEqual(data["cost"], D("16.5"))
        self.assertIs(data["complete"], False)
        db, _ = make_db({"admin_recipe_cost": {"item_id": 7, "state": "none", "cost": None, "complete": False, "lines": []}})
        self.assertIsNone(db.load_recipe_cost(7)["cost"])

    def test_set_recipe_payload_is_exact(self):
        db, rpc = make_db({"admin_set_recipe": {"item_id": 7, "lines": 2}})
        result = db.set_recipe(7, [rline(1, "200", "г"), rline(2, "2.5", "шт.")])
        self.assertEqual(rpc.calls, [("admin_set_recipe", {"p_item_id": 7, "p_lines": [{"product_id": 1, "qty": 200, "unit": "г"}, {"product_id": 2, "qty": 2.5, "unit": "шт."}]})])
        self.assertEqual(result, {"item_id": 7, "lines": 2})
        for call in rpc.calls:
            for item in call[1]["p_lines"]:
                self.assertEqual(set(item), {"product_id", "qty", "unit"})

    def test_empty_list_clears_the_recipe(self):
        db, rpc = make_db({"admin_set_recipe": {"item_id": 7, "lines": 0}})
        self.assertEqual(db.set_recipe(7, []), {"item_id": 7, "lines": 0})
        self.assertEqual(rpc.calls[0][1]["p_lines"], [])

    def test_boundaries_are_checked_before_any_request(self):
        db, rpc = make_db({"admin_set_recipe": {"item_id": 7, "lines": 1}})
        bad = {"41 строка": [rline(i) for i in range(1, 42)], "дубль товара": [rline(1), rline(1, "5")], "количество 0": [rline(qty="0")], "количество < 0": [rline(qty="-1")],
               "количество 7 знаков": [rline(qty="0.0000001")], "количество 1e9": [rline(qty="1000000000")], "единица пустая": [rline(unit="")],
               "единица 11 символов": [rline(unit="я" * 11)], "товар строкой": [{"product_id": "1", "qty": D("1"), "unit": "г"}], "товар bool": [{"product_id": True, "qty": D("1"), "unit": "г"}],
               "количество None": [{"product_id": 1, "qty": None, "unit": "г"}], "не список": "x"}
        for name, lines in bad.items():
            with self.subTest(name), self.assertRaises(dbm.AppError):
                db.set_recipe(7, lines)
        self.assertEqual(rpc.calls, [])
        for lines in ([rline(i) for i in range(1, 41)], [rline(qty="0.000001")], [rline(qty="999999999.999999")], [rline(unit="я" * 10)]):
            db.set_recipe(7, lines)
        self.assertEqual(len(rpc.calls), 4)
        self.assertEqual(dbm.MAX_RECIPE_LINES, 40)

    def test_bad_set_answers_are_rejected(self):
        for answer in (None, [], {}, {"item_id": "7", "lines": 1}, {"item_id": 7, "lines": "1"}, {"item_id": 7}, {"item_id": 7, "lines": True}):
            db, _ = make_db({"admin_set_recipe": answer})
            with self.subTest(answer=answer), self.assertRaises(dbm.AppError):
                db.set_recipe(7, [rline()])

    def test_recipe_quantity_rules(self):
        self.assertEqual(dbm.parse_recipe_qty("0,000001"), D("0.000001"))
        self.assertEqual(dbm.parse_recipe_qty(" 2,5 "), D("2.5"))
        for text in ("", "0", "-1", "1,1234567", "abc", "1000000000"):
            with self.subTest(text), self.assertRaises(dbm.AppError):
                dbm.parse_recipe_qty(text)

    def test_missing_warehouse_and_network_for_every_method(self):
        calls = {"admin_get_recipe": lambda d: d.load_recipe(7), "admin_set_recipe": lambda d: d.set_recipe(7, [rline()]), "admin_recipe_cost": lambda d: d.load_recipe_cost(7)}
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
        codes = ["RECIPE_QTY_TOO_SMALL", "UNIT_MISMATCH", "UNKNOWN_UNIT", "INVALID_LINE", "ITEM_NOT_FOUND", "INVALID_DATA", "PRODUCT_INACTIVE"]
        for code in codes:
            with self.subTest(code):
                db, _ = make_db({"admin_set_recipe": api_error(code, "22023", "Мука")})
                with self.assertRaises(dbm.AppError) as ctx:
                    db.set_recipe(7, [rline()])
                self.assertEqual(str(ctx.exception), dbm.RPC_ERRORS[code][1].format(details="Мука"))
                self.assertNotRegex(str(ctx.exception), r"22023|[A-Z_]{6,}")
        db, _ = make_db({"admin_set_recipe": api_error("RECIPE_QTY_TOO_SMALL", "22023", "Мука")})
        with self.assertRaises(dbm.AppError) as ctx:
            db.set_recipe(7, [rline()])
        self.assertIn("(Мука)", str(ctx.exception))
        self.assertIn("0,000001", str(ctx.exception))


# ============================================================ Вкладка «Технологические карты»
class FakeRecipeEditor:
    created = []

    def __init__(self, master, db, on_auth_error, item, on_saved=None):
        self.item, self.on_saved = item, on_saved
        FakeRecipeEditor.created.append(self)

    def winfo_exists(self):
        return True

    def lift(self):
        self.lifted = True

    def destroy(self):
        pass


class RecipesTabTest(UiCase):
    def setUp(self):
        super().setUp()
        FakeRecipeEditor.created.clear()
        replace(self, W, "RecipeEditor", FakeRecipeEditor)
        self.db.load_all_menu.return_value = [dish(7, 1001, "Бургер", "Основное"), dish(8, 1002, "Кола", "Напитки"), dish(9, 1003, "Старое блюдо", "Основное", archived=True)]
        self.db.load_recipe.return_value = recipe()
        self.db.load_recipe_cost.return_value = cost()

    def make_tab(self, loaded=True):
        tab = W.RecipesTab(self.root, self.db, self.auth)
        tab.pack(fill="both", expand=True)
        self.addCleanup(lambda: tab.winfo_exists() and tab.destroy())
        if loaded:
            tab.on_show()
        self.root.update()
        return tab

    def rows(self, tab):
        return [tab.tree.item(i, "values") for i in tab.tree.get_children()]

    def select(self, tab, item_id):
        tab.tree.selection_set(str(item_id))
        self.root.update()

    def test_data_is_read_on_first_show_only(self):
        tab = self.make_tab(loaded=False)
        self.db.load_all_menu.assert_not_called()
        tab.on_show()
        self.root.update()
        tab.on_show()
        self.assertEqual(self.db.load_all_menu.call_count, 1)

    def test_dishes_archived_hidden_and_search(self):
        tab = self.make_tab()
        self.assertEqual(self.rows(tab), [("1001", "Бургер", "Основное", "—"), ("1002", "Кола", "Напитки", "—")])
        tab.search_var.set("кол")
        self.root.update()
        self.assertEqual([r[1] for r in self.rows(tab)], ["Кола"])
        tab.search_var.set("1001")
        self.root.update()
        self.assertEqual([r[1] for r in self.rows(tab)], ["Бургер"])
        tab.search_var.set("zzz")
        self.root.update()
        self.assertEqual(tab.empty_label["text"], "Ничего не найдено.")
        self.db.load_all_menu.return_value = []
        tab.search_var.set("")
        tab.reload()
        self.root.update()
        self.assertEqual(tab.empty_label["text"], "Блюд пока нет.")

    def test_selecting_a_dish_loads_recipe_and_cost_from_the_server(self):
        tab = self.make_tab()
        self.db.load_recipe.assert_not_called()                    # без выбора рецепты не читаются
        self.select(tab, 7)
        self.db.load_recipe.assert_called_once_with(7)
        self.db.load_recipe_cost.assert_called_once_with(7)
        lines = [tab.lines_tree.item(i, "values") for i in tab.lines_tree.get_children()]
        self.assertEqual(lines, [("Мука", "200", "г", "0.2 кг", "80", "16")])
        self.assertEqual(tab.cost_label["text"], "Стоимость порции (оценка по текущим закупочным ценам): 16 ₸")
        self.assertEqual(self.rows(tab)[0][3], "Есть")
        self.assertEqual(self.rows(tab)[1][3], "—")                 # у остальных блюд состояние ещё не известно: сервер не отдаёт его списком
        self.assertEqual(str(tab.edit_btn["state"]), "normal")

    def test_incomplete_cost_is_marked(self):
        self.db.load_recipe_cost.return_value = cost(cost=10, complete=False, lines=[{"product_id": 1, "product": "Мука", "qty_storage": 0.2, "storage_unit": "кг", "purchase_price": None, "cost": None}])
        tab = self.make_tab()
        self.select(tab, 7)
        self.assertIn("оценка неполная", tab.cost_label["text"])
        self.assertIn("не у всех товаров", tab.cost_label["text"])
        self.assertEqual(tab.lines_tree.item(tab.lines_tree.get_children()[0], "values")[4:], ("—", "—"))

    def test_missing_and_invalid_recipes_are_explained_and_cost_is_not_requested(self):
        tab = self.make_tab()
        self.db.load_recipe.return_value = recipe(state="none", lines=[])
        self.select(tab, 8)
        self.assertEqual(tab.state_label["text"], W.RECIPE_NONE)
        self.assertEqual(self.rows(tab)[1][3], "Нет")
        self.assertEqual(tab.cost_label["text"], "")
        self.db.load_recipe.return_value = recipe(state="invalid", lines=[raw_rline(unit="шт.", qty_storage=None)])
        self.select(tab, 7)
        self.assertEqual(tab.state_label["text"], W.RECIPE_INVALID)
        self.assertEqual(self.rows(tab)[0][3], "Некорректный")
        self.assertEqual(tab.lines_tree.item(tab.lines_tree.get_children()[0], "values")[3], "—")
        self.db.load_recipe_cost.assert_not_called()

    def test_selection_change_during_a_request_loads_the_new_dish(self):
        tab = self.make_tab()
        with mock.patch.object(ui_base.threading, "Thread", HeldThread):
            self.select(tab, 7)
            self.assertEqual(len(HeldThread.started), 1)
            tab.tree.selection_set("8")
            self.root.update()
            self.assertEqual(len(HeldThread.started), 1)           # запрос идёт: второй не отправляется
            HeldThread.started.pop()()
            self.root.update()
            self.assertEqual(len(HeldThread.started), 1)           # после ответа читается рецепт нового блюда
            self.db.load_recipe.return_value = recipe(state="none", lines=[])
            HeldThread.started.pop()()
            self.root.update()
        self.assertEqual(self.db.load_recipe.call_args.args, (8,))
        self.assertEqual(tab.state_label["text"], W.RECIPE_NONE)

    def test_edit_opens_the_editor_and_a_saved_recipe_is_reread(self):
        tab = self.make_tab()
        tab.edit()
        self.assertEqual(FakeRecipeEditor.created, [])             # блюдо не выбрано
        self.select(tab, 7)
        tab.edit()
        self.assertEqual(FakeRecipeEditor.created[-1].item, {"id": 7, "name": "Бургер"})
        tab.edit()                                                  # окно уже открыто: второе не создаётся
        self.assertEqual(len(FakeRecipeEditor.created), 1)
        self.assertEqual(self.db.load_recipe.call_count, 1)
        self.db.load_recipe.return_value = recipe(lines=[raw_rline(qty=250, qty_storage=0.25)])
        self.db.load_recipe_cost.return_value = cost(cost=20)
        FakeRecipeEditor.created[-1].on_saved()
        self.root.update()
        self.assertEqual(self.db.load_recipe.call_count, 2)
        self.assertEqual(tab.lines_tree.item(tab.lines_tree.get_children()[0], "values")[1], "250")
        self.assertIn("20 ₸", tab.cost_label["text"])

    def test_busy_and_closing(self):
        tab = self.make_tab()
        self.select(tab, 7)
        with mock.patch.object(ui_base.threading, "Thread", HeldThread):
            tab.reload()
            self.root.update()
            self.assertTrue(tab.busy)
            self.assertEqual(str(tab.reload_btn["state"]), "disabled")
            self.assertEqual(str(tab.edit_btn["state"]), "disabled")
            tab.reload()
            tab.edit()
            self.assertEqual(len(HeldThread.started), 1)
            self.assertEqual(FakeRecipeEditor.created, [])
            tab.destroy()
            HeldThread.started.pop()()
            self.root.update()
        self.assertFalse(self.showerror.called)

    def test_errors(self):
        self.db.load_all_menu.side_effect = dbm.AppError("Сессия истекла. Войдите снова.", "auth")
        self.make_tab()
        self.auth.assert_called_once_with()
        self.db.load_all_menu.side_effect = None
        tab = self.make_tab()
        self.db.load_recipe.side_effect = dbm.AppError("Блюдо не найдено. Обновите список.", "invalid")
        self.select(tab, 8)
        self.assertEqual(tab.status["text"], "Блюдо не найдено. Обновите список.")

    def test_nothing_is_calculated_on_the_client(self):
        source = (ROOT / "ui_warehouse.py").read_text(encoding="utf-8").split("class RecipesTab")[1]
        for needle in ("sum(", "qty\"] *", "* line", "purchase_price\"] *", "reduce("):
            self.assertNotIn(needle, source)
        editor = (ROOT / "ui_warehouse_recipes.py").read_text(encoding="utf-8")
        for needle in ("sum(", "qty\"] *", "* line", "reduce("):
            self.assertNotIn(needle, editor)


# ============================================================ Редактор рецепта
class FakeIngredientDialog:
    created = []

    def __init__(self, master, title, products, units, on_submit, product_id=None, qty="", unit=None, ok_text="ОК"):
        self.products, self.units, self.on_submit, self.product_id, self.qty, self.unit, self.ok_text = products, units, on_submit, product_id, qty, unit, ok_text
        FakeIngredientDialog.created.append(self)


class RecipeEditorTest(UiCase):
    def setUp(self):
        super().setUp()
        FakeIngredientDialog.created.clear()
        replace(self, RE, "IngredientDialog", FakeIngredientDialog)
        self.ask = self._patch(RE.messagebox, "askyesno", return_value=True)
        self.saved, self.closed = mock.Mock(), mock.Mock()
        self.db.load_recipe.return_value = recipe()
        self.db.load_stock_products.return_value = [product(id=2, name="Яблоки", unit="кг"), product(id=1, name="Мука", unit="кг"), product(id=3, name="Сок", unit="л"),
                                                    product(id=4, name="Старый", unit="кг", active=False)]
        self.db.load_stock_units.return_value = UNITS
        self.db.set_recipe.return_value = {"item_id": 7, "lines": 1}

    def make_editor(self):
        panel = RE.RecipeEditorPanel(self.root, self.db, self.auth, {"id": 7, "name": "Бургер"}, on_saved=self.saved, on_close=self.closed)
        panel.pack(fill="both", expand=True)
        self.addCleanup(lambda: panel.winfo_exists() and panel.destroy())
        self.root.update()
        return panel

    def add(self, panel, label="Сок (л)", qty="100", unit="мл"):
        panel.add_line()
        return FakeIngredientDialog.created[-1].on_submit({"product": label, "qty": qty, "unit": unit})

    def test_existing_recipe_opens_for_editing(self):
        panel = self.make_editor()
        self.db.load_recipe.assert_called_once_with(7)
        self.assertEqual(panel.tree.item("0", "values"), ("Мука", "200", "г", "0.2 кг"))
        self.assertIn("Есть", panel.state_label["text"])
        self.assertIn("1 из 40", panel.state_label["text"])
        for btn in (panel.add_btn, panel.save_btn, panel.close_btn):
            self.assertEqual(str(btn["state"]), "normal")
        panel.tree.selection_set("0")
        self.root.update()
        panel.edit_line()
        dialog = FakeIngredientDialog.created[-1]
        self.assertEqual((dialog.product_id, dialog.qty, dialog.unit, dialog.ok_text), (1, "200", "г", "Сохранить"))
        self.assertFalse(panel.is_dirty())

    def test_only_active_products_alphabetically(self):
        panel = self.make_editor()
        panel.add_line()
        self.assertEqual([p["name"] for p in FakeIngredientDialog.created[-1].products], ["Мука", "Сок", "Яблоки"])

    def test_line_validation_and_duplicates(self):
        panel = self.make_editor()
        panel.add_line()
        submit = FakeIngredientDialog.created[-1].on_submit
        base = {"product": "Сок (л)", "qty": "100", "unit": "мл"}
        for key, variants in {"qty": [("", "Введите количество"), ("0", "больше нуля"), ("-1", "Количество"), ("1,1234567", "не более 6 знаков")],
                              "unit": [("кг", "несовместима"), ("шт.", "несовместима")], "product": [("Нет (л)", "Товар не найден")]}.items():
            for value, expected in variants:
                with self.subTest(key=key, value=value):
                    self.assertIn(expected, submit({**base, key: value}))
        self.assertEqual(len(panel.lines), 1)
        self.assertIn("уже есть в рецепте", submit({"product": "Мука (кг)", "qty": "1", "unit": "кг"}))
        self.assertIsNone(submit(base))
        self.assertEqual([l["product"] for l in panel.lines], ["Мука", "Сок"])
        self.assertEqual(panel.lines[1]["qty"], D("100"))
        self.assertTrue(panel.is_dirty())

    def test_edit_and_remove_lines(self):
        panel = self.make_editor()
        self.add(panel)
        panel.tree.selection_set("1")
        self.root.update()
        panel.edit_line()
        dialog = FakeIngredientDialog.created[-1]
        self.assertIn("уже есть в рецепте", dialog.on_submit({"product": "Мука (кг)", "qty": "1", "unit": "кг"}))
        self.assertIsNone(dialog.on_submit({"product": "Сок (л)", "qty": "150", "unit": "мл"}))
        self.assertEqual(panel.lines[1]["qty"], D("150"))
        panel.tree.selection_set("0")
        self.root.update()
        panel.remove_line()
        self.assertEqual([l["product"] for l in panel.lines], ["Сок"])

    def test_limit_of_40_lines(self):
        self.db.load_stock_products.return_value = [product(id=i, name=f"Товар {i:03d}", unit="г") for i in range(1, 43)]
        self.db.load_recipe.return_value = recipe(state="none", lines=[])
        panel = self.make_editor()
        for i in range(1, 41):
            self.assertIsNone(self.add(panel, f"Товар {i:03d} (г)", "1", "г"))
        self.assertIn("Не больше 40 строк", self.add(panel, "Товар 041 (г)", "1", "г"))
        self.assertEqual(len(panel.lines), 40)

    def test_save_sends_the_whole_recipe_and_rereads_it(self):
        panel = self.make_editor()
        self.add(panel)
        self.db.set_recipe.return_value = {"item_id": 7, "lines": 2}
        self.db.load_recipe.return_value = recipe(lines=[raw_rline(), raw_rline(product_id=3, product="Сок", qty=100, unit="мл", storage_unit="л", qty_storage=0.1)])
        panel.save()
        self.root.update()
        self.db.set_recipe.assert_called_once_with(7, [{"product_id": 1, "qty": D("200"), "unit": "г"}, {"product_id": 3, "qty": D("100"), "unit": "мл"}])
        self.assertEqual(self.db.load_recipe.call_count, 2)
        self.assertEqual(panel.status["text"], "Рецепт сохранён. Строк: 2.")
        self.saved.assert_called_once_with()
        self.assertEqual(panel.tree.item("1", "values"), ("Сок", "100", "мл", "0.1 л"))
        self.assertFalse(panel.is_dirty())

    def test_empty_recipe_needs_confirmation(self):
        panel = self.make_editor()
        panel.tree.selection_set("0")
        self.root.update()
        panel.remove_line()
        self.ask.return_value = False
        panel.save()
        self.assertIn("Очистить рецепт", self.ask.call_args.args[0])
        self.assertIn("не списываются", self.ask.call_args.args[1])
        self.db.set_recipe.assert_not_called()
        self.ask.return_value = True
        self.db.set_recipe.return_value = {"item_id": 7, "lines": 0}
        self.db.load_recipe.return_value = recipe(state="none", lines=[])
        panel.save()
        self.root.update()
        self.db.set_recipe.assert_called_once_with(7, [])
        self.assertEqual(panel.status["text"], "Рецепт очищен: блюдо продаётся без списания продуктов.")

    def test_inactive_product_blocks_saving(self):
        self.db.load_recipe.return_value = recipe(lines=[raw_rline(product_id=4, product="Старый", unit="г", qty_storage=0.2)])
        panel = self.make_editor()
        self.assertEqual(panel.tree.item("0", "values")[0], "Старый (отключён)")
        panel.save()
        self.assertIn("отключённый товар «Старый»", panel.status["text"])
        self.db.set_recipe.assert_not_called()
        panel.tree.selection_set("0")
        self.root.update()
        panel.remove_line()
        self.assertIsNone(self.add(panel, "Мука (кг)", "200", "г"))
        self.ask.return_value = True
        panel.save()
        self.root.update()
        self.db.set_recipe.assert_called_once()

    def test_server_errors_are_shown_as_plain_texts(self):
        panel = self.make_editor()
        self.add(panel)
        for code in ("RECIPE_QTY_TOO_SMALL", "UNIT_MISMATCH", "UNKNOWN_UNIT", "INVALID_LINE", "ITEM_NOT_FOUND", "INVALID_DATA"):
            with self.subTest(code):
                self.db.set_recipe.side_effect = dbm._api_error(api_error(code, "22023", "Сок"), "Рецепт не сохранён")
                panel.save()
                self.root.update()
                self.assertEqual(panel.status["text"], dbm.RPC_ERRORS[code][1].format(details="Сок"))
                self.assertNotRegex(panel.status["text"], r"22023|[A-Z_]{6,}")
        self.saved.assert_not_called()

    def test_double_click_sends_one_request(self):
        panel = self.make_editor()
        with mock.patch.object(ui_base.threading, "Thread", HeldThread):
            panel.save()
            self.root.update()
            self.assertTrue(panel.busy)
            for btn in (panel.save_btn, panel.add_btn, panel.close_btn):
                self.assertEqual(str(btn["state"]), "disabled")
            panel.save()
            panel.add_line()
            self.assertEqual(len(HeldThread.started), 1)
            HeldThread.started.pop()()
            self.root.update()
            HeldThread.started.pop()()
            self.root.update()
        self.assertEqual(self.db.set_recipe.call_count, 1)
        self.assertFalse(panel.busy)

    def test_closing_during_a_request_and_with_unsaved_changes(self):
        panel = self.make_editor()
        with mock.patch.object(ui_base.threading, "Thread", HeldThread):
            panel.save()
            self.root.update()
            self.assertFalse(panel.request_close())
            self.closed.assert_not_called()
            panel.destroy()
            HeldThread.started.pop()()
            self.root.update()
        self.assertFalse(self.showerror.called)
        self.saved.assert_not_called()
        panel = self.make_editor()
        self.assertTrue(panel.request_close())
        self.closed.assert_called_once_with()
        self.closed.reset_mock()
        self.add(panel)
        self.ask.return_value = False
        self.assertFalse(panel.request_close())
        self.closed.assert_not_called()
        self.ask.return_value = True
        self.assertTrue(panel.request_close())

    def test_real_window_closes_through_its_protocol(self):
        window = RE.RecipeEditor(self.root, self.db, self.auth, {"id": 7, "name": "Бургер"})
        self.root.update()
        window.panel.request_close()
        self.assertFalse(window.winfo_exists())

    def test_real_ingredient_dialog_updates_the_units_for_the_chosen_product(self):
        products = [product(id=1, name="Мука", unit="кг"), product(id=3, name="Сок", unit="л")]
        dialog = REAL_INGREDIENT_DIALOG(self.root, "Ингредиент", products, UNITS, lambda v: None)
        try:
            self.assertEqual(sorted(dialog.entries), ["product", "qty", "unit"])
            self.assertEqual(tuple(dialog.entries["unit"]["values"]), ("кг", "г"))
            dialog.entries["product"].set("Сок (л)")
            dialog.entries["product"].event_generate("<<ComboboxSelected>>")
            self.root.update()
            self.assertEqual(tuple(dialog.entries["unit"]["values"]), ("л", "мл"))
        finally:
            dialog.destroy()

    def test_load_errors(self):
        self.db.load_recipe.side_effect = dbm.AppError("Сессия истекла. Войдите снова.", "auth")
        panel = self.make_editor()
        self.auth.assert_called_once_with()
        self.assertEqual(str(panel.save_btn["state"]), "disabled")


class TabIntegrationTest(UiCase):
    def test_recipes_tab_reads_data_on_first_show_in_the_panel(self):
        self.db.probe_warehouse.return_value = {"19": True, "20": True, "21": True}
        self.db.load_all_menu.return_value = [dish()]
        panel = W.WarehousePanel(self.root, self.db, self.auth)
        panel.pack(fill="both", expand=True)
        self.addCleanup(lambda: panel.winfo_exists() and panel.destroy())
        self.root.update()
        self.db.load_all_menu.assert_not_called()
        panel.notebook.select(panel.recipes_tab)
        self.root.update()
        self.assertEqual(self.db.load_all_menu.call_count, 1)
        self.assertEqual(panel.notebook.tab(panel.recipes_tab, "text"), "Технологические карты")
        panel.notebook.select(panel.products_tab)
        panel.notebook.select(panel.recipes_tab)
        self.root.update()
        self.assertEqual(self.db.load_all_menu.call_count, 1)


# ============================================================ Сверка с SQL (чтение файла миграции 21)
class RecipesSqlContractTest(unittest.TestCase):
    def test_rpc_names_and_parameters(self):
        db, rpc = make_db({"admin_get_recipe": raw_recipe(), "admin_set_recipe": {"item_id": 7, "lines": 1}, "admin_recipe_cost": raw_cost()})
        db.load_recipe(7)
        db.set_recipe(7, [rline()])
        db.load_recipe_cost(7)
        used = {name: params for name, params in rpc.calls}
        self.assertEqual(set(used), {"admin_get_recipe", "admin_set_recipe", "admin_recipe_cost"})
        for name, params in used.items():
            with self.subTest(name):
                allowed, required = sql_params(SQL21, name)
                self.assertEqual(set(params), allowed)
                self.assertEqual(required, allowed)

    def test_line_keys_limits_and_rules(self):
        body = func_text(SQL21, "admin_set_recipe")
        self.assertEqual(set(re.findall(r"_json_\w+\(e, '(\w+)'", body)), {"product_id", "qty", "unit"})
        self.assertIn("_json_int(e, 'product_id', 1, 2000000000)", body)
        self.assertIn("_json_num(e, 'qty', -1000000000, 1000000000)", body)
        self.assertIn("_json_text(e, 'unit', 10)", body)
        self.assertEqual(dbm.MAX_UNIT_CODE, 10)
        self.assertIn(f"jsonb_array_length(p_lines) > {dbm.MAX_RECIPE_LINES}", body)
        self.assertIn("v_qty <= 0", body)
        scale = re.search(r"_scale_ok\(v_qty, (\d+)\)", body)
        self.assertEqual(int(scale.group(1)), dbm.RECEIPT_QTY_PLACES)
        self.assertIn("where id = v_pid and active for share", body)                  # только активные товары
        self.assertIn("'RECIPE_QTY_TOO_SMALL'", body)
        self.assertIn("< 0.000001", body)
        self.assertIn("duplicate product", body)
        self.assertIn("delete from public.recipe_lines where menu_item_id = p_item_id", body)    # замена целиком; пустой список очищает
        self.assertIn("'ITEM_NOT_FOUND'", body)
        self.assertIn("perform public._require_admin();", body)
        self.assertIn("from public.menu_items where id = p_item_id for update", body)

    def test_states_and_answers(self):
        state = func_text(SQL21, "_recipe_state")
        self.assertEqual(set(re.findall(r"then '(\w+)'|else '(\w+)'", state)) - {("", "")}, {("none", ""), ("invalid", ""), ("", "ok")})
        self.assertEqual(set(dbm.RECIPE_STATES), {"none", "invalid", "ok"})
        self.assertIn("'item_id', p_item_id, 'lines', v_n", func_text(SQL21, "admin_set_recipe"))
        get = func_text(SQL21, "admin_get_recipe")
        for field in ("item_id", "state", "lines", "product_id", "product", "qty", "unit", "storage_unit", "qty_storage"):
            self.assertIn(f"'{field}'", get)
        self.assertIn("case when ru.dimension = pu.dimension then round(rl.qty * ru.to_base / pu.to_base, 6) end", get)    # qty_storage пуст при несовместимых единицах
        cost_body = func_text(SQL21, "admin_recipe_cost")
        for field in ("item_id", "state", "cost", "complete", "lines", "product_id", "product", "qty_storage", "storage_unit", "purchase_price"):
            self.assertIn(f"'{field}'", cost_body)
        self.assertIn("bool_and(z.purchase_price is not null)", cost_body)             # complete = false, если цена задана не у всех товаров
        self.assertIn("if v_state <> 'ok' then", cost_body)
        self.assertIn("'cost', null, 'complete', false", cost_body)

    def test_all_three_functions_are_admin_only_and_codes_are_known(self):
        for name in ("admin_get_recipe", "admin_set_recipe", "admin_recipe_cost"):
            self.assertIn("perform public._require_admin();", func_text(SQL21, name))
        for code in ("ITEM_NOT_FOUND", "INVALID_LINE", "RECIPE_QTY_TOO_SMALL", "UNIT_MISMATCH", "UNKNOWN_UNIT", "INVALID_DATA"):
            self.assertIn(code, dbm.RPC_ERRORS)
        self.assertIn("primary key (menu_item_id, product_id)", SQL21)


# ============================================================ Границы этапа
class StageDBoundariesTest(unittest.TestCase):
    def test_no_later_stage_calls(self):
        for path in ("db.py", "ui_warehouse.py", "ui_warehouse_recipes.py", "ui_warehouse_receipts.py"):
            source = (ROOT / path).read_text(encoding="utf-8")
            for needle in ("stock_check_items", "admin_stock_adjust", "admin_create_count"):
                self.assertNotIn(needle, source, f"{path}: {needle}")

    def test_cash_screens_and_settings_do_not_touch_recipes(self):
        for name in ("ui_order.py", "ui_orders.py", "ui_admin_panels.py", "ui_kitchen.py", "ui_kitchen_menu.py", "ui_shell.py", "main.py"):
            source = (ROOT / name).read_text(encoding="utf-8")
            for needle in ("load_recipe", "set_recipe", "RecipesTab", "RecipeEditor", "admin_set_recipe"):
                self.assertNotIn(needle, source, f"{name}: {needle}")

    def test_probe_features_is_unchanged(self):
        db, _ = make_db()
        self.assertEqual(list(db.probe_features()), ["10 Удаление заказов", "11 Надбавка 10% и аннулирование", "12 Кассовые смены", "13 Управление сотрудниками",
                                                      "14 Отчёты и категории", "16 Категории меню"])

    def test_no_new_methods_beyond_stage_d_and_no_cycles(self):
        for name in ("load_recipes", "save_recipe", "delete_recipe", "check_stock_items"):
            self.assertFalse(hasattr(dbm.Database, name), name)
        import subprocess
        import tempfile
        for module in ("ui_warehouse_recipes", "ui_warehouse", "db", "ui_shell"):
            with tempfile.TemporaryDirectory() as tmp:
                result = subprocess.run([sys.executable, "-E", "-c", f"import sys; sys.path.insert(0, {str(ROOT)!r}); import {module}"], cwd=tmp,
                                        capture_output=True, text=True, timeout=60)
                self.assertEqual(result.returncode, 0, f"{module}: {result.stderr}")


if __name__ == "__main__":
    unittest.main()
