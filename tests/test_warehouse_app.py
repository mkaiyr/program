"""Этап A раздела «Склад» (docs/WAREHOUSE_UI_IMPLEMENTATION_PLAN.md, раздел 15.3): складские тексты ошибок, диагностика склада, пункт меню и панель.

Запуск из папки проекта:  python3.12 -m unittest discover -s tests -p "test_warehouse_app.py" -v
Без подключения к Supabase и к любой базе: у Database подменён клиент (MagicMock), ошибки сервера — настоящие postgrest.exceptions.APIError,
панель получает заглушку базы. Тесты проверяют только приложение; поведение складских функций на PostgreSQL проверяют SQL-тесты в sql/tests/.
"""

import re
import subprocess
import sys
import tempfile
import unittest
import uuid
from decimal import Decimal
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

import httpx  # noqa: E402
from postgrest.exceptions import APIError  # noqa: E402

import db as dbm  # noqa: E402
import ui_base  # noqa: E402
import ui_shell  # noqa: E402
import ui_warehouse  # noqa: E402
from _tk import get_root  # noqa: E402
from test_new_modules import FakeDB  # noqa: E402

STOCK_TEXT = "Операция не выполнена: недостаточно продуктов на складе."
ORDER_TEXT = "Операция недоступна для этого заказа. Обновите список."
LOCK_TEXT = "Единицу товара нельзя менять: есть движения, рецепты, черновики, цена или минимальный остаток."
FROZEN_TEXT = "Накладная уже проведена или отменена — изменить её нельзя."

# Ожидаемые складские сообщения (раздел 15.3 плана): код сервера -> (код UI, текст)
EXPECTED = {
    "INSUFFICIENT_STOCK": ("stock", STOCK_TEXT),
    "ORDER_NOT_SELLABLE": ("order_changed", ORDER_TEXT),
    "ORDER_ITEMS_LOCKED": ("order_changed", ORDER_TEXT),
    "WEB_ORDER_NOT_ACCEPTED": ("order_changed", ORDER_TEXT),
    "ORDER_SOURCE_IMMUTABLE": ("order_changed", ORDER_TEXT),
    "COOKING_MARK_IMMUTABLE": ("order_changed", ORDER_TEXT),
    "PRODUCT_NOT_FOUND": ("invalid", "Товар не найден. Обновите список."),
    "SUPPLIER_NOT_FOUND": ("invalid", "Поставщик не найден. Обновите список."),
    "CONTACT_NOT_FOUND": ("invalid", "Контакт не найден. Обновите список."),
    "RECEIPT_NOT_FOUND": ("invalid", "Накладная не найдена. Обновите список."),
    "ITEM_NOT_FOUND": ("invalid", "Блюдо не найдено. Обновите список."),
    "INGREDIENT_NOT_FOUND": ("invalid", "Ингредиент каталога не найден. Обновите список."),
    "CATEGORY_NOT_FOUND": ("invalid", "Категория не найдена. Обновите список."),
    "PRODUCT_NAME_TAKEN": ("invalid", "Товар с таким названием уже есть."),
    "SUPPLIER_NAME_TAKEN": ("invalid", "Поставщик с таким названием уже есть."),
    "CATEGORY_NAME_TAKEN": ("invalid", "Категория склада с таким названием уже есть."),
    "UNIT_EXISTS": ("invalid", "Такая единица измерения уже есть."),
    "INVALID_DATA": ("invalid", "Некорректные данные. Проверьте заполнение полей."),
    "INVALID_LINE": ("invalid", "Некорректная строка (товар, количество или единица). Проверьте значения."),
    "INVALID_DOC_DATE": ("invalid", "Дата документа — не позже завтрашнего дня и не старше года."),
    "REASON_REQUIRED": ("invalid", "Причина — от 3 до 300 символов."),
    "RECIPE_QTY_TOO_SMALL": ("invalid", "Количество слишком мало для единицы товара ({details}): не меньше 0,000001."),
    "UNKNOWN_UNIT": ("invalid", "Неизвестная единица измерения."),
    "UNIT_MISMATCH": ("invalid", "Единица несовместима с единицей хранения товара."),
    "UNIT_LOCKED": ("invalid", LOCK_TEXT),
    "UNIT_IN_USE": ("invalid", LOCK_TEXT),
    "RECEIPT_NOT_DRAFT": ("invalid", FROZEN_TEXT),
    "RECEIPT_IS_FROZEN": ("invalid", FROZEN_TEXT),
    "RECEIPT_CANCELLED": ("invalid", "Накладная отменена."),
    "RECEIPT_EMPTY": ("invalid", "В накладной нет строк."),
    "RECEIPT_STALE": ("invalid", "Данные товара изменились после ввода строки. Сохраните черновик заново и повторите проведение."),
    "RECEIPT_CANNOT_CANCEL": ("invalid", "Отмена невозможна: остаток по товарам стал бы отрицательным ({details})."),
    "RECEIPT_IS_PERMANENT": ("invalid", "Накладную удалить нельзя."),
    "SUPPLIER_INACTIVE": ("invalid", "Поставщик отключён."),
    "PRODUCT_INACTIVE": ("invalid", "Товар отключён."),
    "RETURN_EXCEEDS": ("invalid", "Нельзя вернуть больше, чем списано: {details}."),
    "IDEMPOTENCY_KEY_REUSED": ("invalid", "Повтор операции с другими данными. Повторите действие заново."),
}
# Сообщения, описанные до склада: не должны измениться
UNCHANGED = {
    "ORDER_NOT_FOUND": ("order_changed", "Заказ не найден или недоступен. Список обновлён."),
    "ADMIN_REQUIRED": ("forbidden", "Это действие доступно только администратору."),
    "NOT_ALLOWED": ("auth", "У этой учётной записи больше нет доступа к этому действию. Войдите снова."),
    "NOT_AUTHENTICATED": ("auth", "Сессия истекла. Войдите снова."),
}
PROBE_NAMES = ["admin_list_units", "admin_receipts_list", "admin_get_recipe"]
MISSING_CODES = ("PGRST202", "PGRST205", "42703", "42P01")


def api_error(message, code="P0001", details=""):
    return APIError({"message": message, "code": code, "details": details, "hint": ""})


def make_db():
    db = dbm.Database.__new__(dbm.Database)
    db.client = mock.MagicMock()
    return db


def fake_client(rpc_errors=None, table_error=None):
    """Клиент, у которого указанные RPC (имя -> исключение) и запрос к orders (исключение) завершаются ошибкой."""
    client = mock.MagicMock()
    rpc_errors = rpc_errors or {}

    def rpc(name, params):
        call = mock.MagicMock()
        if name in rpc_errors:
            call.execute.side_effect = rpc_errors[name]
        return call

    client.rpc.side_effect = rpc
    if table_error is not None:
        client.table.return_value.select.return_value.limit.return_value.execute.side_effect = table_error
    return client


def texts(widget):
    """Все видимые подписи и кнопки внутри виджета."""
    found = []
    for child in widget.winfo_children():
        for option in ("text",):
            try:
                value = child.cget(option)
            except Exception:  # noqa: BLE001 — не у каждого виджета есть text
                value = ""
            if value:
                found.append(str(value))
        found.extend(texts(child))
    return found


class ErrorTextsTest(unittest.TestCase):
    """Группа 1: складские сообщения в RPC_ERRORS."""

    def test_every_warehouse_code_is_mapped_as_planned(self):
        self.assertEqual(len(EXPECTED), 37)   # 36 новых кодов и существующий CATEGORY_NOT_FOUND с новым текстом
        for code, expected in EXPECTED.items():
            with self.subTest(code):
                self.assertEqual(dbm.RPC_ERRORS[code], expected)

    def test_earlier_messages_are_unchanged(self):
        for code, expected in UNCHANGED.items():
            with self.subTest(code):
                self.assertEqual(dbm.RPC_ERRORS[code], expected)

    def test_category_not_found_has_the_neutral_text(self):
        self.assertEqual(dbm.RPC_ERRORS["CATEGORY_NOT_FOUND"], ("invalid", "Категория не найдена. Обновите список."))

    def test_insufficient_stock_has_one_text(self):
        self.assertEqual(dbm.RPC_ERRORS["INSUFFICIENT_STOCK"][1], STOCK_TEXT)
        self.assertNotIn("{", STOCK_TEXT)  # без названий товаров
        texts_with_stock = [t for _c, t in dbm.RPC_ERRORS.values() if "недостаточно продуктов" in t.lower() or "не хватает продуктов" in t.lower()]
        self.assertEqual(texts_with_stock, [STOCK_TEXT])

    def test_details_are_substituted_where_planned(self):
        cases = {"RECIPE_QTY_TOO_SMALL": "Мука", "RECEIPT_CANNOT_CANCEL": "Мука, Сыр", "RETURN_EXCEEDS": "Мука: можно вернуть не больше 0.34"}
        for code, details in cases.items():
            with self.subTest(code):
                error = dbm._api_error(api_error(code, details=details), "Не выполнено")
                self.assertIn(details, str(error))
                self.assertNotIn("{", str(error))

    def test_texts_have_no_internal_codes_or_sql_terms(self):
        for code, (_ui, text) in dbm.RPC_ERRORS.items():
            if code not in EXPECTED:
                continue
            with self.subTest(code):
                self.assertNotRegex(text, r"[A-Z_]{5,}")                    # внутренние коды сервера
                self.assertNotRegex(text, r"(?i)sqlstate|rpc|pgrst|миграци|sql|P0001|42501")
                self.assertTrue(text.endswith((".", "}.")) or text.endswith(")."), text)

    def test_inventory_codes_are_not_added_yet(self):
        for code in ("COUNT_NOT_FOUND", "COUNT_NOT_DRAFT", "COUNT_IS_FROZEN", "COUNT_IS_PERMANENT", "COUNT_EMPTY", "COUNT_CONFLICT",
                     "COUNT_SUPERSEDED", "COUNT_CONFIRMED_IMMUTABLE", "COUNT_CANCELLED", "NEGATIVE_ACTUAL"):
            self.assertNotIn(code, dbm.RPC_ERRORS)


class ErrorBranchesTest(unittest.TestCase):
    """Группа 2: ветки _api_error и create_order."""

    def test_insufficient_stock_gives_text_and_code_not_sqlstate(self):
        error = dbm._api_error(api_error("INSUFFICIENT_STOCK", "P0001", "Мясо, Сыр"), "Заказ не сохранён")
        self.assertEqual((str(error), error.code), (STOCK_TEXT + " Не хватает: Мясо, Сыр.", "stock"))     # этап F: названия из details показываются
        self.assertNotIn("P0001", str(error))
        error = dbm._api_error(api_error("INSUFFICIENT_STOCK", "P0001", ""), "Заказ не сохранён")
        self.assertEqual(str(error), STOCK_TEXT)      # без названий — единый текст

    def test_other_operations_do_not_get_the_order_suffix(self):
        error = dbm._api_error(api_error("INSUFFICIENT_STOCK", "P0001", "Мясо: нужно 5 кг, есть 2 кг"), "Потери не списаны")
        self.assertEqual(str(error), STOCK_TEXT + " Не хватает: Мясо: нужно 5 кг, есть 2 кг.")
        self.assertNotIn("Заказ не сохранён", str(error))

    def test_create_order_adds_the_suffix_only_for_stock(self):
        db = make_db()
        db.client.rpc.return_value.execute.side_effect = api_error("INSUFFICIENT_STOCK", "P0001", "Мясо")
        with self.assertRaises(dbm.AppError) as ctx:
            db.create_order(uuid.uuid4(), [(1, 1, Decimal("100"))], Decimal("110"))
        self.assertEqual(str(ctx.exception), STOCK_TEXT + " Не хватает: Мясо. Заказ не сохранён.")
        self.assertEqual(ctx.exception.code, "stock")
        self.assertEqual(str(ctx.exception).count("Заказ не сохранён"), 1)

    def test_create_order_other_errors_keep_their_texts(self):
        db = make_db()
        for message, code, details in (("INVALID_ITEMS", "22023", ""), ("TOTAL_MISMATCH", "P0001", "1100"), ("MENU_CHANGED", "P0001", "Суп")):
            db.client.rpc.return_value.execute.side_effect = api_error(message, code, details)
            with self.subTest(message), self.assertRaises(dbm.AppError) as ctx:
                db.create_order(uuid.uuid4(), [(1, 1, Decimal("100"))])
            self.assertEqual(str(ctx.exception), dbm._api_error(api_error(message, code, details), "Заказ не сохранён").args[0])
            self.assertNotIn("Заказ не сохранён.", str(ctx.exception).replace("Заказ не сохранён. Код", ""))

    def test_create_order_network_error_is_unchanged(self):
        db = make_db()
        db.client.rpc.return_value.execute.side_effect = httpx.ConnectError("нет сети")
        with self.assertRaises(dbm.AppError) as ctx:
            db.create_order(uuid.uuid4(), [(1, 1, Decimal("100"))])
        self.assertEqual(ctx.exception.code, "network")
        self.assertIn("Заказ не подтверждён", str(ctx.exception))

    def test_trigger_error_with_42501_gets_its_own_text(self):
        error = dbm._api_error(api_error("RECEIPT_IS_FROZEN", "42501"), "Не выполнено")
        self.assertEqual(str(error), FROZEN_TEXT)
        self.assertNotIn("Недостаточно прав", str(error))
        self.assertEqual(error.code, "invalid")

    def test_not_allowed_logs_out_and_admin_required_does_not(self):
        self.assertEqual(dbm._api_error(api_error("NOT_ALLOWED", "42501"), "x").code, "auth")
        self.assertEqual(dbm._api_error(api_error("ADMIN_REQUIRED", "42501"), "x").code, "forbidden")
        self.assertEqual(dbm._api_error(api_error("NOT_AUTHENTICATED", "28000"), "x").code, "auth")

    def test_unmapped_error_keeps_the_fallback(self):
        # поведение для неописанных ошибок не менялось (решение владельца: SQLSTATE в запасном тексте пока остаётся)
        with self.assertLogs("db", level="WARNING"):
            error = dbm._api_error(api_error("SOMETHING_NEW", "P0001"), "Операция не выполнена")
        self.assertIn("Код ошибки: P0001", str(error))


class ProbeWarehouseTest(unittest.TestCase):
    """Группа 3: диагностика склада."""

    def make(self, **kwargs):
        db = dbm.Database.__new__(dbm.Database)
        db.client = fake_client(**kwargs)
        return db

    def test_three_probes_with_full_parameters(self):
        db = self.make()
        self.assertEqual(db.probe_warehouse(), {"19": True, "20": True, "21": True})
        calls = [(c.args[0], c.args[1]) for c in db.client.rpc.call_args_list]
        self.assertEqual(calls, [("admin_list_units", {}), ("admin_receipts_list", {}), ("admin_get_recipe", {"p_item_id": 0})])
        db.client.table.assert_called_once_with("orders")
        db.client.table.return_value.select.assert_called_once_with("source, cooking_started_at")

    def test_probe_is_read_only_and_never_checks_the_cart(self):
        db = self.make()
        db.probe_warehouse()
        names = {c.args[0] for c in db.client.rpc.call_args_list}
        self.assertEqual(names, set(PROBE_NAMES))
        self.assertNotIn("stock_check_items", names)
        table = db.client.table.return_value
        for method in ("insert", "update", "delete", "upsert"):
            getattr(table, method).assert_not_called()

    def test_missing_codes_mean_no(self):
        for code in MISSING_CODES:
            for name, key in (("admin_list_units", "19"), ("admin_receipts_list", "20"), ("admin_get_recipe", "21")):
                with self.subTest(code=code, probe=name):
                    result = self.make(rpc_errors={name: api_error("нет", code)}).probe_warehouse()
                    self.assertFalse(result[key])
                    self.assertEqual([k for k, ok in result.items() if not ok], [key])
            with self.subTest(code=code, probe="orders.columns"):
                result = self.make(table_error=api_error("нет столбца", code)).probe_warehouse()
                self.assertEqual(result, {"19": True, "20": True, "21": False})

    def test_any_other_error_means_yes(self):
        for code in ("42501", "P0001", "P0002", "22023", "PGRST301"):
            with self.subTest(code=code):
                errors = {name: api_error("ITEM_NOT_FOUND", code) for name in PROBE_NAMES}
                result = self.make(rpc_errors=errors, table_error=api_error("permission denied", code)).probe_warehouse()
                self.assertEqual(result, {"19": True, "20": True, "21": True})

    def test_migration_21_needs_both_signs(self):
        function_missing = self.make(rpc_errors={"admin_get_recipe": api_error("нет", "PGRST202")}).probe_warehouse()
        columns_missing = self.make(table_error=api_error("нет столбца", "42703")).probe_warehouse()
        self.assertFalse(function_missing["21"])
        self.assertFalse(columns_missing["21"])
        self.assertTrue(function_missing["19"] and function_missing["20"])

    def test_no_connection_is_a_network_error(self):
        db = self.make(rpc_errors={"admin_receipts_list": httpx.ConnectError("нет сети")})
        with self.assertRaises(dbm.AppError) as ctx:
            db.probe_warehouse()
        self.assertEqual(ctx.exception.code, "network")
        self.assertEqual(str(ctx.exception), dbm.NO_NETWORK)

    def test_probe_exists_helper(self):
        self.assertTrue(dbm._probe_exists(lambda: None))
        self.assertFalse(dbm._probe_exists(mock.Mock(side_effect=api_error("нет", "PGRST202"))))
        self.assertTrue(dbm._probe_exists(mock.Mock(side_effect=api_error("нет прав", "42501"))))
        with self.assertRaises(dbm.AppError):
            dbm._probe_exists(mock.Mock(side_effect=httpx.ReadTimeout("долго")))


class ProbeFeaturesUnchangedTest(unittest.TestCase):
    """Группа 4: probe_features и «Настройки» на этапе A не менялись."""

    def test_probe_features_keys_and_calls(self):
        db = make_db()
        result = db.probe_features()
        self.assertEqual(list(result), ["10 Удаление заказов", "11 Надбавка 10% и аннулирование", "12 Кассовые смены",
                                        "13 Управление сотрудниками", "14 Отчёты и категории", "16 Категории меню"])
        self.assertTrue(all(result.values()))
        names = {c.args[0] for c in db.client.rpc.call_args_list}
        self.assertEqual(names, {"admin_purge_log", "shift_current", "admin_staff_list", "admin_report"})
        self.assertFalse(names & set(PROBE_NAMES))

    def test_probe_features_still_reports_a_missing_migration(self):
        db = make_db()
        db.client.table.return_value.select.return_value.limit.return_value.execute.side_effect = api_error("нет", "PGRST205")
        result = db.probe_features()
        self.assertFalse(result["16 Категории меню"])
        self.assertFalse(result["11 Надбавка 10% и аннулирование"])

    def test_settings_panel_does_not_know_the_warehouse(self):
        source = (ROOT / "ui_admin_panels.py").read_text(encoding="utf-8")
        self.assertIn("probe_features", source)
        self.assertNotIn("probe_warehouse", source)


class ShellTest(unittest.TestCase):
    """Группа 5: пункт «Склад» в оболочке администратора."""

    @classmethod
    def setUpClass(cls):
        cls.root = get_root()

    def test_section_is_registered_after_categories(self):
        keys = [key for key, _title in ui_shell.SECTIONS]
        self.assertIn(("warehouse", "Склад"), ui_shell.SECTIONS)
        self.assertEqual(keys.index("warehouse"), keys.index("categories") + 1)

    def test_show_creates_the_panel_and_second_click_reloads(self):
        shell = ui_shell.AdminShell(self.root, FakeDB(), {"id": "a", "full_name": "Админ", "role": "admin"}, on_logout=mock.Mock())
        shell.pack(fill="both", expand=True)
        self.addCleanup(shell.destroy)
        self.root.update()
        shell.show("warehouse")
        self.root.update()
        self.assertIsInstance(shell.panel, ui_warehouse.WarehousePanel)
        self.assertEqual(shell.current, "warehouse")
        self.assertEqual(shell.nav["warehouse"]["style"], "NavActive.TButton")
        with mock.patch.object(shell.panel, "reload") as reload:
            shell.show("warehouse")
        reload.assert_called_once_with()

    def test_other_sections_still_open(self):
        shell = ui_shell.AdminShell(self.root, FakeDB(), {"id": "a", "full_name": "Админ", "role": "admin"}, on_logout=mock.Mock())
        shell.pack(fill="both", expand=True)
        self.addCleanup(shell.destroy)
        for key in ("staff", "settings", "warehouse", "menu"):
            shell.show(key)
            self.root.update()
            self.assertEqual(shell.current, key)


class SyncThread:
    """Фоновый запрос выполняется сразу в потоке теста (как в tests/test_station_refresh.py и test_new_modules.py)."""

    def __init__(self, target=None, args=(), daemon=None, **_kwargs):
        self.target, self.args = target, args

    def start(self):
        self.target(*self.args)


class HeldThread(SyncThread):
    """Запрос ставится в очередь и выполняется вручную: можно проверить состояние «запрос идёт»."""

    started = []

    def start(self):
        HeldThread.started.append(lambda: self.target(*self.args))


class PanelTest(unittest.TestCase):
    """Группа 6: панель «Склад»."""

    @classmethod
    def setUpClass(cls):
        cls.root = get_root()

    def setUp(self):
        self.auth = mock.Mock()
        self.db = mock.Mock()
        self.db.probe_warehouse.return_value = {"19": True, "20": True, "21": True}
        # вкладка «Товары и остатки» (этап B) читает списки при показе панели
        self.db.load_stock_products.return_value = []
        self.db.load_stock_units.return_value = []
        self.db.load_stock_categories.return_value = []
        self.errors = []
        self.root.report_callback_exception = lambda *a: self.errors.append(a)
        patcher = mock.patch.object(ui_base.messagebox, "showerror")
        self.showerror = patcher.start()
        self.addCleanup(patcher.stop)
        thread = mock.patch.object(ui_base.threading, "Thread", SyncThread)
        thread.start()
        self.addCleanup(thread.stop)
        HeldThread.started.clear()

    def tearDown(self):
        self.assertEqual(self.errors, [])

    def make_panel(self):
        panel = ui_warehouse.WarehousePanel(self.root, self.db, self.auth)
        panel.pack(fill="both", expand=True)
        self.addCleanup(lambda: panel.winfo_exists() and panel.destroy())
        return panel

    def settled(self, panel):
        self.root.update()
        self.assertFalse(panel.busy)

    def test_deployed_warehouse_shows_six_tabs(self):
        panel = self.make_panel()
        self.settled(panel)
        nb = panel.notebook
        self.assertIsNotNone(nb)
        titles = [nb.tab(i, "text") for i in range(len(nb.tabs()))]
        self.assertEqual(titles, ["Товары и остатки", "Поставщики", "Поступления", "Технологические карты", "Движения", "Инвентаризация"])
        states = [nb.tab(i, "state") for i in range(len(titles))]
        self.assertEqual(states, ["normal"] * 5 + ["disabled"])
        shown = " ".join(texts(panel))
        self.assertIn("Появится позже", shown)
        self.assertNotIn("22", shown)
        self.assertNotIn("миграци", shown.lower())
        self.assertIsNone(panel.message)
        self.assertIsNone(panel.recheck_btn)

    def test_deployed_panel_makes_no_claim_about_stock_checks(self):
        panel = self.make_panel()
        self.settled(panel)
        shown = " ".join(texts(panel)).lower()
        for phrase in ("остатки проверены", "проверка остатков", "готов к работе"):
            self.assertNotIn(phrase, shown)

    def test_missing_or_partial_warehouse_shows_one_message_and_no_tabs(self):
        cases = [{"19": False, "20": False, "21": False}, {"19": True, "20": True, "21": False}, {"19": True, "20": False, "21": True},
                 {"19": True, "20": True}, {}, None, "ответ неожиданной формы"]
        for result in cases:
            with self.subTest(result=result):
                self.db.probe_warehouse.return_value = result
                panel = self.make_panel()
                self.settled(panel)
                self.assertIsNone(panel.notebook)
                self.assertEqual(panel.message["text"], ui_warehouse.NOT_DEPLOYED)
                self.assertEqual(panel.message["text"],
                                 "Склад ещё не развёрнут на сервере или доступен не полностью. Обратитесь к администратору.")
                self.assertEqual(panel.recheck_btn["text"], "Проверить снова")
                panel.destroy()

    def test_message_has_no_technical_details(self):
        text = ui_warehouse.NOT_DEPLOYED
        self.assertNotRegex(text, r"\d")
        self.assertNotRegex(text, r"(?i)sql|rpc|pgrst|миграци|admin_|stock_|[A-Z]{4,}|код ошибки")
        for constant in (ui_warehouse.COMING_NEXT, ui_warehouse.COMING_LATER, *ui_warehouse.TABS):
            self.assertNotRegex(constant, r"(?i)\d|sql|rpc|миграци")

    def test_recheck_asks_again_and_switches_to_tabs(self):
        self.db.probe_warehouse.return_value = {"19": True, "20": True, "21": False}
        panel = self.make_panel()
        self.settled(panel)
        self.assertIsNone(panel.notebook)
        self.db.probe_warehouse.return_value = {"19": True, "20": True, "21": True}
        panel.recheck_btn.invoke()
        self.settled(panel)
        self.assertEqual(self.db.probe_warehouse.call_count, 2)
        self.assertIsNotNone(panel.notebook)
        self.assertIsNone(panel.recheck_btn)

    def test_button_is_blocked_and_double_request_is_ignored(self):
        self.db.probe_warehouse.return_value = {"19": False, "20": False, "21": False}
        panel = self.make_panel()
        self.settled(panel)
        self.assertEqual(self.db.probe_warehouse.call_count, 1)
        button = panel.recheck_btn
        with mock.patch.object(ui_base.threading, "Thread", HeldThread):
            button.invoke()
            self.root.update()
            self.assertTrue(panel.busy)
            self.assertEqual(str(button["state"]), "disabled")
            button.invoke()          # заблокированная кнопка ничего не делает
            panel.reload()           # повторный вызов во время запроса игнорируется
            self.assertEqual(len(HeldThread.started), 1)
            self.assertEqual(self.db.probe_warehouse.call_count, 1)    # запрос ещё не выполнялся
            HeldThread.started.pop()()
            self.root.update()
        self.assertFalse(panel.busy)
        self.assertEqual(self.db.probe_warehouse.call_count, 2)
        self.assertEqual(str(panel.recheck_btn["state"]), "normal")

    def test_closing_during_the_request_is_safe(self):
        with mock.patch.object(ui_base.threading, "Thread", HeldThread):
            panel = self.make_panel()
            self.root.update()
            self.assertTrue(panel.busy)
            panel.destroy()
            self.assertEqual(len(HeldThread.started), 1)
            HeldThread.started.pop()()       # ответ пришёл уже после закрытия панели
            self.root.update()
        self.assertEqual(self.errors, [])
        self.assertFalse(self.showerror.called)

    def test_auth_error_shows_the_window_and_logs_out(self):
        self.db.probe_warehouse.side_effect = dbm.AppError("Сессия истекла. Войдите снова.", "auth")
        panel = self.make_panel()
        self.settled(panel)
        self.auth.assert_called_once_with()
        self.showerror.assert_called_once()
        self.assertEqual(self.showerror.call_args.args[0], "Доступ")
        self.assertIsNone(panel.notebook)

    def test_network_error_shows_the_window_status_and_retry(self):
        self.db.probe_warehouse.side_effect = dbm.AppError(dbm.NO_NETWORK, "network")
        panel = self.make_panel()
        self.settled(panel)
        self.showerror.assert_called_once()
        self.assertEqual(self.showerror.call_args.args[0], "Нет связи")
        self.assertEqual(panel.status["text"], dbm.NO_NETWORK)
        self.assertIsNone(panel.notebook)
        self.assertEqual(panel.recheck_btn["text"], "Проверить снова")
        self.auth.assert_not_called()

    def test_unexpected_error_shows_the_plain_text_without_codes(self):
        self.db.probe_warehouse.side_effect = RuntimeError("секретная подробность")
        with self.assertLogs("db", level="ERROR"):
            panel = self.make_panel()
            self.settled(panel)
        self.assertEqual(panel.status["text"], dbm.UNEXPECTED_ERROR)
        self.assertNotIn("секретная", panel.status["text"])
        self.assertIsNone(panel.notebook)
        self.assertIsNotNone(panel.recheck_btn)


class BoundariesTest(unittest.TestCase):
    """Группы 7–8: этап A не трогает кассу и других ролей; нет циклического импорта."""

    def test_cash_screen_has_no_warehouse_calls(self):
        for name in ("ui_order.py", "ui_orders.py", "ui_kitchen.py", "ui_kitchen_menu.py"):
            source = (ROOT / name).read_text(encoding="utf-8")
            with self.subTest(name):
                for needle in ("stock_check_items", "probe_warehouse", "WarehousePanel"):
                    self.assertNotIn(needle, source)

    def test_warehouse_panel_has_no_data_calls(self):
        source = (ROOT / "ui_warehouse.py").read_text(encoding="utf-8")
        for needle in ("stock_check_items", "stock_products_list", "admin_save", "place_order", "create_order", "supabase"):
            self.assertNotIn(needle, source)
        self.assertFalse((ROOT / "db_warehouse.py").exists())

    def test_database_has_no_later_stage_methods_yet(self):
        # этап B добавил методы товаров, единиц, категорий и цен, этап C — поставщиков и поступлений, этап D — рецептов, этап E — движений и потерь; методы возвратов,
        # проверки корзины и поправок (E–G) не должны появляться
        for name in ("stock_rpc", "_stock_rpc", "load_recipes", "save_recipe", "load_stock_history",
                     "return_selected", "check_stock_items", "stock_check_items",
                     "adjust_stock", "set_stock", "delete_stock_category", "add_stock_unit", "load_counts", "save_count",
                     "delete_supplier", "delete_receipt"):
            self.assertFalse(hasattr(dbm.Database, name), name)
        for name in ("load_stock_products", "load_stock_units", "load_stock_categories", "save_stock_product", "set_purchase_price",
                     "load_price_history", "save_stock_category", "load_suppliers", "save_supplier", "set_supplier_active", "save_supplier_contact",
                     "delete_supplier_contact", "load_supplier_summary", "load_receipts", "load_receipt", "create_receipt", "update_receipt_draft",
                     "confirm_receipt", "cancel_receipt", "load_recipe", "set_recipe", "load_recipe_cost"):
            self.assertTrue(hasattr(dbm.Database, name), name)

    def test_modules_import_in_a_clean_interpreter(self):
        # -E (а не -I): пользовательский site-packages с httpx и supabase при -I скрывается, и импорт падал бы по другой причине
        for module in ("db", "ui_warehouse", "ui_shell"):
            with self.subTest(module), tempfile.TemporaryDirectory() as tmp:
                code = f"import sys; sys.path.insert(0, {str(ROOT)!r}); import {module}"
                result = subprocess.run([sys.executable, "-E", "-c", code], cwd=tmp, capture_output=True, text=True, timeout=60)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertNotIn("circular", result.stderr)


if __name__ == "__main__":
    unittest.main()
