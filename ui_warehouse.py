"""Раздел «Склад» (docs/WAREHOUSE_UI_IMPLEMENTATION_PLAN.md, разделы 15.3 и 16): каркас (этап A) и вкладка «Товары и остатки» (этап B).

Панель при открытии спрашивает сервер, есть ли складские возможности (Database.probe_warehouse — диагностика, а не доказательство
применения миграций). Если да — показывает шесть вкладок (первая — товары, остальные пока заглушки); если нет или возможности доступны
не полностью — единое сообщение и кнопку «Проверить снова». Остальные разделы приложения от результата не зависят.

Вкладка товаров только вызывает серверные функции и показывает их ответ: остатки интерфейс не считает, цвет строк берётся из полей ответа.
Остаток нового товара равен 0, изменения остатка здесь нет; удаления категорий и добавления единиц измерения нет.
"""

import uuid
from decimal import Decimal
import tkinter as tk
from tkinter import messagebox, ttk

import ui_theme as theme
from db import (MOVEMENT_LIMIT, PRICE_HISTORY_LIMIT, RECEIPT_LIST_LIMIT, WAREHOUSE_MISSING, AppError, check_price_reason, check_stock_category_name, check_write_off_reason,
                check_stock_product, check_supplier, check_supplier_contact, fmt_decimal, fmt_doc_date, fmt_price, parse_doc_date,
                parse_min_stock, parse_purchase_price, parse_receipt_qty, to_local_time)
from money import fmt_money
from search import search
from ui_base import Panel
from ui_dialogs import FormDialog
from ui_warehouse_receipts import STATUS_LABELS, ReceiptEditor, product_label
from ui_warehouse_recipes import STATE_LABELS, RecipeEditor

NOT_DEPLOYED = WAREHOUSE_MISSING   # единый текст берётся из db.py
COMING_NEXT = "Раздел появится на следующем этапе."
COMING_LATER = "Появится позже"
RECHECK = "Проверить снова"
TABS = ("Товары и остатки", "Поставщики", "Поступления", "Технологические карты", "Движения", "Инвентаризация")
LAST_TAB_LATER = "Инвентаризация"  # неактивная вкладка: зависит от более поздней части склада
REQUIRED = ("19", "20", "21")

# Вкладка «Товары и остатки»
PRODUCT_LIMIT = 300                  # больше строк не рисуется (как TILE_LIMIT в кассе)
ALL_CATEGORIES = "Все категории"
NO_CATEGORY_FILTER = "Без категории"
NO_CATEGORY_CHOICE = "— без категории —"
PRICE_COLUMN = "Цена, ₸ за единицу хранения"
EMPTY_PRODUCTS = "Товаров пока нет. Добавьте первый."
NOTHING_FOUND = "Ничего не найдено."
NEW_PRODUCT_HINT = "Остаток нового товара равен 0: он изменяется приходом товара (эта возможность появится позже)."
SOURCE_LABELS = {"receipt": "Поступление", "manual": "Вручную", "receipt_cancel": "Отмена поступления"}
NO_HISTORY = "Истории цен пока нет."

# Вкладка «Поставщики»
CONTACT_LABELS = {"person": "Контактное лицо", "phone": "Телефон", "email": "Эл. почта", "address": "Адрес", "other": "Другое"}
EMPTY_SUPPLIERS = "Поставщиков пока нет. Добавьте первого."
SUMMARY_HINT = "Закупки: нажмите «Закупки…»"

# Вкладка «Технологические карты»
EMPTY_MENU = "Блюд пока нет."
RECIPE_NONE = "Рецепта нет: блюдо продаётся, но продукты склада по нему не списываются."
RECIPE_INVALID = "Рецепт некорректен (единицы несовместимы или количество слишком мало): продукты по нему не списываются."
COST_PARTIAL = " — оценка неполная: закупочная цена задана не у всех товаров"

# Вкладка «Движения»
KIND_LABELS = {"receipt": "Поступление", "receipt_cancel": "Отмена поступления", "sale": "Продажа", "cancel": "Возврат при отмене заказа",
               "return": "Возврат по заказу", "loss": "Потери", "count": "Инвентаризация", "adjust": "Корректировка"}
PICK_PRODUCT = "Выберите товар, чтобы увидеть его движения."
NO_MOVEMENTS = "Движений по товару пока нет."
INACTIVE_NOTE = " (отключён)"
LOSS_UNCONFIRMED_TITLE = "Предыдущая попытка не подтверждена"
LOSS_UNCONFIRMED_TEXT = ("Прошлая попытка списать потери прервалась из-за связи — списание могло выполниться.\n"
                         "Проверьте историю движений, чтобы не списать дважды.\n\nВыполнить текущее списание как новое?")
LOSS_DUPLICATE = "Это списание уже было выполнено ранее: повторно оно не записано."

# Вкладка «Поступления»
ALL_SUPPLIERS = "Все поставщики"
ALL_STATUSES = "Все статусы"
EMPTY_RECEIPTS = "Накладных пока нет. Создайте первую."
RECEIPTS_LIMIT_NOTE = f"Показаны последние {RECEIPT_LIST_LIMIT}"


def product_tag(row):
    """Цвет строки только по значениям из ответа сервера: неактивный — серый; иначе нулевой остаток при заданном минимуме — красный;
    иначе недостаток (`low`) — жёлтый; иначе без выделения."""
    if not row["active"]:
        return "off"
    if row["min_stock"] > 0 and row["stock"] == 0:
        return "zero"
    if row["low"]:
        return "low"
    return ""


def product_state(row):
    return {"off": "Отключён", "zero": "Нет остатка", "low": "Мало", "": ""}[product_tag(row)]


def source_label(row):
    label = SOURCE_LABELS.get(row["source"], "Иное")
    if row["source"] in ("receipt", "receipt_cancel") and row.get("receipt_id") is not None:
        label += f" №{row['receipt_id']}"
    return label


class WarehousePanel(Panel):
    def __init__(self, master, db, on_auth_error):
        super().__init__(master, db, on_auth_error)
        self.notebook = None
        self.message = None
        self.recheck_btn = None
        self.products_tab = self.suppliers_tab = self.receipts_tab = self.recipes_tab = self.movements_tab = None
        head, _right = theme.header(self, "Склад", "Товары, поставщики, поступления и технологические карты")
        head.pack(fill="x")
        self.body = ttk.Frame(self)
        self.body.pack(fill="both", expand=True, pady=theme.GAP)
        self.build_status(self).pack(fill="x")
        self.reload()

    # ---------- Проверка ----------

    def reload(self):
        """Спросить сервер, что доступно. Повторный вызов во время запроса игнорируется."""
        if self.busy:
            return
        self.show_status("Проверка склада...", "gray")
        self.run(self.db.probe_warehouse, self._probed, self._failed)

    def _probed(self, result):
        self.show_status("")
        ready = isinstance(result, dict) and all(result.get(key) is True for key in REQUIRED)
        if ready:
            self._render_tabs()
        else:
            self._render_not_deployed()

    def _failed(self, error):
        """Нет связи или иная ошибка: текст ошибки — в строке состояния, повторить проверку можно кнопкой."""
        self.handle_error(error)
        if not self.closed and error.code != "auth":
            self._clear()
            self._add_recheck_button()

    # ---------- Отрисовка ----------

    def _clear(self):
        for child in self.body.winfo_children():
            child.destroy()
        self.notebook = None
        self.message = None
        self.recheck_btn = None
        self.products_tab = self.suppliers_tab = self.receipts_tab = self.recipes_tab = self.movements_tab = None
        self.busy_widgets = []

    def _add_recheck_button(self):
        self.recheck_btn = ttk.Button(self.body, text=RECHECK, style="Primary.TButton", command=self.reload)
        self.recheck_btn.pack(anchor="w", pady=(theme.GAP, 0))
        self.busy_widgets.append(self.recheck_btn)

    def _render_not_deployed(self):
        self._clear()
        self.message = ttk.Label(self.body, text=NOT_DEPLOYED, wraplength=720, justify="left")
        self.message.pack(anchor="w")
        self._add_recheck_button()

    def _render_tabs(self):
        self._clear()
        self.notebook = ttk.Notebook(self.body)
        self.notebook.pack(fill="both", expand=True)
        self.products_tab = ProductsTab(self.notebook, self.db, self.on_auth_error)
        # «Поставщики» и «Поступления» читают данные при первом показе (on_show); проведение и отмена накладной помечают товары устаревшими
        self.suppliers_tab = SuppliersTab(self.notebook, self.db, self.on_auth_error)
        self.receipts_tab = ReceiptsTab(self.notebook, self.db, self.on_auth_error, on_stock_changed=self._stock_changed)
        self.recipes_tab = RecipesTab(self.notebook, self.db, self.on_auth_error)
        self.movements_tab = MovementsTab(self.notebook, self.db, self.on_auth_error, on_stock_changed=self._stock_changed)
        real_tabs = {TABS[0]: self.products_tab, TABS[1]: self.suppliers_tab, TABS[2]: self.receipts_tab, TABS[3]: self.recipes_tab, TABS[4]: self.movements_tab}
        for title in TABS:
            if title in real_tabs:
                self.notebook.add(real_tabs[title], text=title)
                continue
            frame = ttk.Frame(self.notebook, padding=theme.PAD)
            later = title == LAST_TAB_LATER
            ttk.Label(frame, text=COMING_LATER if later else COMING_NEXT, style="Muted.TLabel").pack(anchor="w")
            self.notebook.add(frame, text=title, state="disabled" if later else "normal")
        ttk.Label(self.body, text=f"{LAST_TAB_LATER}: {COMING_LATER.lower()}.", style="Muted.TLabel").pack(anchor="w", pady=(4, 0))
        self.notebook.bind("<<NotebookTabChanged>>", self._tab_changed)

    def _stock_changed(self):
        """Остатки изменились (поступление проведено или отменено): товары и движения перечитать при следующем показе."""
        if self.products_tab is not None:
            self.products_tab.mark_stale()
        if self.movements_tab is not None:
            self.movements_tab.mark_stale()

    def _tab_changed(self, _event=None):
        """Вкладка стала видимой: поставщики и поступления читают данные при первом показе, товары — если их пометили устаревшими."""
        if self.notebook is None:
            return
        try:
            tab = self.nametowidget(self.notebook.select())
        except (KeyError, tk.TclError):
            return
        on_show = getattr(tab, "on_show", None)
        if on_show is not None:
            on_show()


class ProductsTab(Panel):
    """Вкладка «Товары и остатки»: список, поиск, фильтры, товар, цена, история цен, категории. Собственное состояние «занято»."""

    def __init__(self, master, db, on_auth_error):
        super().__init__(master, db, on_auth_error)
        self.products = []
        self.units = []
        self.categories = []
        self.by_id = {}
        self.history_window = None
        self.categories_window = None
        self.stale = False          # остатки и цены могли измениться (проведена или отменена накладная): перечитать при следующем показе
        self._build()
        self.reload()

    def mark_stale(self):
        self.stale = True

    def on_show(self):
        if self.stale and not self.busy:
            self.stale = False
            self.reload()

    # ---------- Разметка ----------

    def _build(self):
        bar = ttk.Frame(self)
        bar.pack(fill="x", pady=(0, theme.GAP))
        self.new_btn = ttk.Button(bar, text="＋ Новый товар", style="Primary.TButton", command=self.new)
        self.new_btn.pack(side="left")
        self.edit_btn = ttk.Button(bar, text="Изменить", command=self.edit)
        self.edit_btn.pack(side="left", padx=8)
        self.price_btn = ttk.Button(bar, text="Цена…", command=self.price)
        self.price_btn.pack(side="left")
        self.history_btn = ttk.Button(bar, text="История цен", command=self.history)
        self.history_btn.pack(side="left", padx=8)
        self.toggle_btn = ttk.Button(bar, text="Сделать неактивным", command=self.toggle_active)
        self.toggle_btn.pack(side="left")
        self.categories_btn = ttk.Button(bar, text="Категории…", command=self.open_categories)
        self.categories_btn.pack(side="left", padx=8)
        self.reload_btn = ttk.Button(bar, text="Обновить", command=self.reload)
        self.reload_btn.pack(side="right")

        filters = ttk.Frame(self)
        filters.pack(fill="x", pady=(0, theme.GAP))
        ttk.Label(filters, text="Поиск:").pack(side="left")
        self.search_var = tk.StringVar()
        self.search_var.trace_add("write", lambda *_a: self._render())
        ttk.Entry(filters, textvariable=self.search_var, width=24).pack(side="left", padx=8)
        ttk.Label(filters, text="Категория:").pack(side="left", padx=(8, 0))
        self.category_box = ttk.Combobox(filters, values=[ALL_CATEGORIES, NO_CATEGORY_FILTER], state="readonly", width=20)
        self.category_box.set(ALL_CATEGORIES)
        self.category_box.pack(side="left", padx=8)
        self.category_box.bind("<<ComboboxSelected>>", lambda _e: self._render())
        self.low_var = tk.BooleanVar(value=False)
        ttk.Checkbutton(filters, text="Только с недостатком", variable=self.low_var, command=self._render).pack(side="left", padx=8)
        self.inactive_var = tk.BooleanVar(value=False)
        ttk.Checkbutton(filters, text="Показывать неактивные", variable=self.inactive_var, command=self._render).pack(side="left")
        self.count_label = ttk.Label(filters, text="", style="Muted.TLabel")
        self.count_label.pack(side="right")

        frame, self.tree = theme.make_table(
            self, [("name", "Название", 230, "w"), ("category", "Категория", 140, "w"), ("unit", "Ед.", 60, "center"),
                   ("stock", "Остаток", 100, "e"), ("min_stock", "Мин. остаток", 110, "e"), ("price", PRICE_COLUMN, 190, "e"),
                   ("state", "Состояние", 110, "center")],
            height=12, tags={"off": theme.DISABLED_FG, "zero": theme.DANGER, "low": theme.WARNING})
        frame.pack(fill="both", expand=True)
        self.tree.bind("<<TreeviewSelect>>", lambda _e: self._update_buttons())
        self.tree.bind("<Double-1>", lambda _e: self.edit())
        self.empty_label = ttk.Label(self, text="", style="Muted.TLabel")
        self.empty_label.pack(anchor="w", pady=(4, 0))
        self.limit_label = ttk.Label(self, text="", style="Muted.TLabel")
        self.limit_label.pack(anchor="w")
        self.build_status(self).pack(fill="x", pady=(8, 0))
        self.busy_widgets += [self.new_btn, self.reload_btn, self.categories_btn]
        self._update_buttons()

    def set_busy(self, busy):
        super().set_busy(busy)
        if busy:
            for btn in (self.edit_btn, self.price_btn, self.history_btn, self.toggle_btn):
                btn.config(state="disabled")
        else:
            self._update_buttons()

    # ---------- Данные ----------

    def _fetch(self):
        return {"products": self.db.load_stock_products(), "units": self.db.load_stock_units(),
                "categories": self.db.load_stock_categories()}

    def reload(self, done_text=None):
        if self.busy:
            return
        self.show_status("Загрузка товаров...", "gray")
        self.run(self._fetch, lambda data: self._loaded(data, done_text))

    def _loaded(self, data, done_text):
        self.products, self.units, self.categories = data["products"], data["units"], data["categories"]
        self.by_id = {row["id"]: row for row in self.products}
        values = [ALL_CATEGORIES, NO_CATEGORY_FILTER] + [c["name"] for c in self.categories]
        current = self.category_box.get()
        self.category_box.config(values=values)
        self.category_box.set(current if current in values else ALL_CATEGORIES)
        self._render()
        self.show_status(done_text or "", "green" if done_text else "gray")

    def visible(self):
        """Строки после фильтров и поиска (до ограничения числа строк)."""
        rows = self.products
        if not self.inactive_var.get():
            rows = [r for r in rows if r["active"]]
        if self.low_var.get():
            rows = [r for r in rows if r["low"]]
        category = self.category_box.get()
        if category == NO_CATEGORY_FILTER:
            rows = [r for r in rows if r["category_id"] is None]
        elif category != ALL_CATEGORIES:
            rows = [r for r in rows if r["category"] == category]
        return search(rows, self.search_var.get())

    def _render(self):
        selected = self._selected_id()
        rows = self.visible()
        shown = rows[:PRODUCT_LIMIT]
        self.tree.delete(*self.tree.get_children())
        for row in shown:
            tag = product_tag(row)
            self.tree.insert("", "end", iid=str(row["id"]), tags=(tag,) if tag else (), values=(
                row["name"], row["category"] or "—", row["unit"], fmt_decimal(row["stock"]), fmt_decimal(row["min_stock"]),
                fmt_price(row["purchase_price"]), product_state(row)))
        if selected is not None and self.tree.exists(str(selected)):
            self.tree.selection_set(str(selected))
        self.count_label.config(text=f"Найдено: {len(rows)} из {len(self.products)}")
        self.empty_label.config(text=EMPTY_PRODUCTS if not self.products else (NOTHING_FOUND if not rows else ""))
        self.limit_label.config(text=f"Показаны первые {PRODUCT_LIMIT} из {len(rows)} — уточните поиск" if len(rows) > PRODUCT_LIMIT else "")
        self._update_buttons()

    def _selected_id(self):
        selected = self.tree.selection()
        return int(selected[0]) if selected else None

    def _selected(self):
        return self.by_id.get(self._selected_id())

    def _update_buttons(self):
        row = self._selected()
        state = "normal" if row and not self.busy else "disabled"
        for btn in (self.edit_btn, self.price_btn, self.history_btn, self.toggle_btn):
            btn.config(state=state)
        if row:
            self.toggle_btn.config(text="Сделать неактивным" if row["active"] else "Сделать активным")

    def _category_choices(self):
        return [NO_CATEGORY_CHOICE] + [c["name"] for c in self.categories]

    def _category_id(self, label):
        """id категории по выбранной подписи; None — «без категории»; KeyError — категории больше нет в списке."""
        if label == NO_CATEGORY_CHOICE:
            return None
        return next(c["id"] for c in self.categories if c["name"] == label)

    # ---------- Товар ----------

    def new(self):
        if self.busy:
            return
        if not self.units:
            self.show_status("Единицы измерения не загружены. Нажмите «Обновить».", "red")
            return
        codes = [u["code"] for u in self.units]

        def submit(v):
            try:
                name, _note = check_stock_product(v["name"], v["note"])
                parse_min_stock(v["min_stock"])
                category_id = self._category_id(v["category"])
            except AppError as e:
                return str(e)
            except StopIteration:
                return "Категория не найдена. Обновите список."
            self.show_status("Создание товара...", "gray")
            self.run(lambda: self.db.add_stock_product(v["name"], v["unit"], category_id, v["min_stock"], v["note"]),
                     lambda _id: self.reload(f"Товар «{name}» создан. Остаток — 0."))
            return None

        FormDialog(self, "Новый товар", [
            ("name", "Название:", "", False), ("unit", "Единица измерения:", codes[0], False, codes),
            ("category", "Категория:", NO_CATEGORY_CHOICE, False, self._category_choices()),
            ("min_stock", "Минимальный остаток (пусто — 0):", "", False), ("note", "Примечание:", "", False)],
            submit, ok_text="Создать", hint=NEW_PRODUCT_HINT)

    def edit(self):
        row = self._selected()
        if row is None or self.busy:
            return
        product_id = row["id"]

        def submit(v):
            try:
                name, _note = check_stock_product(v["name"], v["note"])
                parse_min_stock(v["min_stock"])
                category_id = self._category_id(v["category"])
            except AppError as e:
                return str(e)
            except StopIteration:
                return "Категория не найдена. Обновите список."
            self.show_status("Сохранение...", "gray")
            self.run(lambda: self.db.update_stock_product(product_id, v["name"], category_id, v["min_stock"], v["note"]),
                     lambda _id: self.reload(f"Товар «{name}» сохранён."))
            return None

        choices = self._category_choices()
        FormDialog(self, "Товар", [
            ("name", "Название:", row["name"], False),
            ("category", "Категория:", row["category"] if row["category"] in choices else NO_CATEGORY_CHOICE, False, choices),
            ("min_stock", "Минимальный остаток (пусто — 0):", fmt_decimal(row["min_stock"]), False),
            ("note", "Примечание:", row["note"], False)],
            submit, ok_text="Сохранить", hint=f"Единица измерения: {row['unit']} (изменить нельзя).")

    def toggle_active(self):
        row = self._selected()
        if row is None or self.busy:
            return
        activate = not row["active"]
        if not activate and not messagebox.askyesno(
                "Отключить товар",
                f"Отключить товар «{row['name']}»?\n\nОтключённый товар по-прежнему списывается при продаже блюд, в рецептах которых он есть. "
                "Использовать его в новых рецептах и при проведении накладных будет нельзя.", parent=self):
            return
        self.show_status("Сохранение...", "gray")
        self.run(lambda: self.db.set_stock_product_active(row["id"], activate),
                 lambda _id: self.reload(f"Товар «{row['name']}» " + ("включён." if activate else "отключён.")))

    # ---------- Цена и история цен ----------

    def price(self):
        row = self._selected()
        if row is None or self.busy:
            return
        current = "не задана" if row["purchase_price"] is None else f"{fmt_price(row['purchase_price'])} ₸ за {row['unit']}"

        def submit(v):
            try:
                parse_purchase_price(v["price"])
                check_price_reason(v["reason"])
            except AppError as e:
                return str(e)
            self.show_status("Сохранение цены...", "gray")
            self.run(lambda: self.db.set_purchase_price(row["id"], v["price"], v["reason"]), lambda result: self._price_saved(row, result))
            return None

        FormDialog(self, f"Цена: {row['name']}", [
            ("price", "Цена, ₸ за единицу хранения:", "" if row["purchase_price"] is None else fmt_decimal(row["purchase_price"]), False),
            ("reason", "Причина:", "", False)],
            submit, ok_text="Сохранить", hint=f"Единица хранения: {row['unit']}. Действующая цена: {current}.")

    def _price_saved(self, row, result):
        effective = result["effective_price"]
        if effective == result["price"]:
            text = f"Цена товара «{row['name']}»: {fmt_price(effective)} ₸ за единицу хранения ({row['unit']})."
        else:
            now = "действующая цена не задана" if effective is None else f"действующей остаётся {fmt_price(effective)} ₸ за единицу хранения"
            text = (f"Введённая цена записана в историю, но {now}: действует последняя цена по дате документа или записи.")
        self.reload(text)

    def history(self):
        row = self._selected()
        if row is None or self.busy:
            return
        self.show_status("Загрузка истории цен...", "gray")
        self.run(lambda: self.db.load_price_history(row["id"]), lambda rows: self._show_history(row, rows))

    def _show_history(self, row, rows):
        self.show_status("")
        if self.history_window is not None and self.history_window.winfo_exists():
            self.history_window.destroy()
        self.history_window = PriceHistoryWindow(self, row, rows)

    # ---------- Категории ----------

    def open_categories(self):
        if self.busy:
            return
        if self.categories_window is not None and self.categories_window.winfo_exists():
            self.categories_window.lift()
            return
        self.categories_window = CategoriesWindow(self, self.db, self.on_auth_error, self.categories, on_changed=self.reload)

    def destroy(self):
        for window in (self.history_window, self.categories_window):
            if window is not None and window.winfo_exists():
                window.destroy()
        super().destroy()


class PriceHistoryWindow(tk.Toplevel):
    """История цен товара — только чтение: новые записи первыми (порядок задаёт сервер)."""

    def __init__(self, master, product, rows):
        super().__init__(master)
        self.title(f"История цен: {product['name']}")
        self.transient(master.winfo_toplevel())
        self.minsize(640, 320)
        body = ttk.Frame(self, padding=theme.PAD)
        body.pack(fill="both", expand=True)
        ttk.Label(body, text=f"История цен: {product['name']}", style="H2.TLabel").pack(anchor="w")
        ttk.Label(body, text=f"Цена — ₸ за единицу хранения ({product['unit']}).", style="Muted.TLabel").pack(anchor="w", pady=(0, theme.GAP))
        frame, self.tree = theme.make_table(
            body, [("date", "Дата", 130, "center"), ("price", PRICE_COLUMN, 190, "e"), ("source", "Источник", 170, "w"),
                   ("reason", "Причина", 200, "w"), ("who", "Кто", 130, "w")], height=10)
        frame.pack(fill="both", expand=True)
        self.rows = rows
        for row in rows:
            self.tree.insert("", "end", iid=str(row["id"]), values=(
                to_local_time(row["set_at"]), fmt_price(row["price"]), source_label(row), row["reason"] or "", row["set_by_name"] or ""))
        self.empty_label = ttk.Label(body, text=NO_HISTORY if not rows else "", style="Muted.TLabel")
        self.empty_label.pack(anchor="w", pady=(4, 0))
        self.limit_label = ttk.Label(
            body, text=f"Показаны последние {PRICE_HISTORY_LIMIT} записей" if len(rows) >= PRICE_HISTORY_LIMIT else "", style="Muted.TLabel")
        self.limit_label.pack(anchor="w")
        ttk.Button(body, text="Закрыть", command=self.destroy).pack(anchor="e", pady=(theme.GAP, 0))
        self.bind("<Escape>", lambda _e: self.destroy())


class CategoriesPanel(Panel):
    """Категории склада: создание и переименование. Удаления и отключения нет (в данных уходит только название)."""

    def __init__(self, master, db, on_auth_error, categories, on_changed=None):
        super().__init__(master, db, on_auth_error)
        self.categories = list(categories)
        self.on_changed = on_changed
        head, right = theme.header(self, "Категории склада", "Создание и переименование")
        head.pack(fill="x")
        self.rename_btn = ttk.Button(right, text="Переименовать", command=self.rename)
        self.rename_btn.pack(side="right")
        self.new_btn = ttk.Button(right, text="＋ Новая категория", style="Primary.TButton", command=self.create)
        self.new_btn.pack(side="right", padx=8)
        frame, self.tree = theme.make_table(self, [("name", "Название", 260, "w"), ("products", "Товаров", 90, "center")], height=10)
        frame.pack(fill="both", expand=True, pady=theme.GAP)
        self.tree.bind("<<TreeviewSelect>>", lambda _e: self._update_buttons())
        self.empty_label = ttk.Label(self, text="", style="Muted.TLabel")
        self.empty_label.pack(anchor="w")
        self.build_status(self).pack(fill="x", pady=(8, 0))
        self.busy_widgets += [self.new_btn]
        self._render()

    def set_busy(self, busy):
        super().set_busy(busy)
        if busy:
            self.rename_btn.config(state="disabled")
        else:
            self._update_buttons()

    def reload(self, done_text=None):
        if self.busy:
            return
        self.run(self.db.load_stock_categories, lambda rows: self._loaded(rows, done_text))

    def _loaded(self, rows, done_text):
        self.categories = rows
        self._render()
        self.show_status(done_text or "", "green" if done_text else "gray")
        if done_text and self.on_changed is not None:
            self.on_changed()

    def _has_counts(self):
        """Число товаров показывается только если сервер передал его для каждой категории (само не считается)."""
        return bool(self.categories) and all(c.get("products") is not None for c in self.categories)

    def _render(self):
        selected = self._selected_id()
        self.tree.delete(*self.tree.get_children())
        self.tree["displaycolumns"] = ("name", "products") if self._has_counts() else ("name",)
        for c in self.categories:
            self.tree.insert("", "end", iid=str(c["id"]), values=(c["name"], "" if c.get("products") is None else c["products"]))
        if selected is not None and self.tree.exists(str(selected)):
            self.tree.selection_set(str(selected))
        self.empty_label.config(text="" if self.categories else "Категорий пока нет. Добавьте первую.")
        self._update_buttons()

    def _selected_id(self):
        selected = self.tree.selection()
        return int(selected[0]) if selected else None

    def _selected(self):
        return next((c for c in self.categories if c["id"] == self._selected_id()), None)

    def _update_buttons(self):
        self.rename_btn.config(state="normal" if self._selected() and not self.busy else "disabled")

    def _save(self, category_id, name, done_text):
        self.show_status("Сохранение...", "gray")
        self.run(lambda: self.db.save_stock_category(category_id, name), lambda _id: self.reload(done_text))

    def create(self):
        if self.busy:
            return

        def submit(v):
            try:
                name = check_stock_category_name(v["name"])
            except AppError as e:
                return str(e)
            self._save(None, name, f"Категория «{name}» создана.")
            return None

        FormDialog(self, "Новая категория", [("name", "Название:", "", False)], submit, ok_text="Создать")

    def rename(self):
        row = self._selected()
        if row is None or self.busy:
            return

        def submit(v):
            try:
                name = check_stock_category_name(v["name"])
            except AppError as e:
                return str(e)
            self._save(row["id"], name, f"Категория переименована: «{name}».")
            return None

        FormDialog(self, "Переименовать категорию", [("name", "Название:", row["name"], False)], submit, ok_text="Сохранить")


class CategoriesWindow(tk.Toplevel):
    def __init__(self, master, db, on_auth_error, categories, on_changed=None):
        super().__init__(master)
        self.title("Категории склада")
        self.transient(master.winfo_toplevel())
        self.minsize(460, 360)
        self.panel = CategoriesPanel(self, db, on_auth_error, categories, on_changed=on_changed)
        self.panel.pack(fill="both", expand=True, padx=theme.PAD, pady=theme.PAD)
        ttk.Button(self, text="Закрыть", command=self.destroy).pack(anchor="e", padx=theme.PAD, pady=(0, theme.PAD))
        self.bind("<Escape>", lambda _e: self.destroy())


def contacts_text(contacts):
    """Краткий список контактов для таблицы: первые три значения."""
    text = ", ".join(c["value"] for c in contacts[:3])
    return text + ("…" if len(contacts) > 3 else "") if contacts else "—"


class SuppliersTab(Panel):
    """Вкладка «Поставщики»: список, карточка с контактами, создание и изменение, отключение, итог закупок (по кнопке «Закупки…»).

    Данные читаются при первом показе вкладки (on_show). Поставщиков удалить нельзя — только отключить; удалять можно контакт, с подтверждением.
    """

    def __init__(self, master, db, on_auth_error):
        super().__init__(master, db, on_auth_error)
        self.suppliers = []
        self.by_id = {}
        self.loaded = False
        self.summary_for = None
        self._build()

    def on_show(self):
        if not self.loaded:
            self.loaded = True
            self.reload()

    # ---------- Разметка ----------

    def _build(self):
        bar = ttk.Frame(self)
        bar.pack(fill="x", pady=(0, theme.GAP))
        self.new_btn = ttk.Button(bar, text="＋ Поставщик", style="Primary.TButton", command=self.new)
        self.new_btn.pack(side="left")
        self.edit_btn = ttk.Button(bar, text="Изменить", command=self.edit)
        self.edit_btn.pack(side="left", padx=8)
        self.toggle_btn = ttk.Button(bar, text="Отключить", command=self.toggle_active)
        self.toggle_btn.pack(side="left")
        self.summary_btn = ttk.Button(bar, text="Закупки…", command=self.summary)
        self.summary_btn.pack(side="left", padx=8)
        self.reload_btn = ttk.Button(bar, text="Обновить", command=self.reload)
        self.reload_btn.pack(side="right")
        filters = ttk.Frame(self)
        filters.pack(fill="x", pady=(0, theme.GAP))
        ttk.Label(filters, text="Поиск:").pack(side="left")
        self.search_var = tk.StringVar()
        self.search_var.trace_add("write", lambda *_a: self._render())
        ttk.Entry(filters, textvariable=self.search_var, width=24).pack(side="left", padx=8)
        self.inactive_var = tk.BooleanVar(value=False)
        ttk.Checkbutton(filters, text="Показывать отключённых", variable=self.inactive_var, command=self._render).pack(side="left", padx=8)
        self.count_label = ttk.Label(filters, text="", style="Muted.TLabel")
        self.count_label.pack(side="right")
        frame, self.tree = theme.make_table(
            self, [("name", "Название", 260, "w"), ("contacts", "Контакты", 300, "w"), ("status", "Состояние", 110, "center")],
            height=8, tags={"off": theme.DISABLED_FG})
        frame.pack(fill="both", expand=True)
        self.tree.bind("<<TreeviewSelect>>", lambda _e: self._selection_changed())
        self.tree.bind("<Double-1>", lambda _e: self.edit())
        self.empty_label = ttk.Label(self, text="", style="Muted.TLabel")
        self.empty_label.pack(anchor="w", pady=(4, 0))

        card = ttk.LabelFrame(self, text="Поставщик", padding=theme.PAD)
        card.pack(fill="x", pady=(theme.GAP, 0))
        self.comment_label = ttk.Label(card, text="", wraplength=760, justify="left")
        self.comment_label.pack(anchor="w")
        self.summary_label = ttk.Label(card, text=SUMMARY_HINT, style="Muted.TLabel", wraplength=760, justify="left")
        self.summary_label.pack(anchor="w", pady=(2, 4))
        cframe, self.contacts_tree = theme.make_table(
            card, [("kind", "Вид", 130, "w"), ("value", "Значение", 260, "w"), ("note", "Примечание", 260, "w")], height=4)
        cframe.pack(fill="x")
        self.contacts_tree.bind("<<TreeviewSelect>>", lambda _e: self._update_buttons())
        cbar = ttk.Frame(card)
        cbar.pack(fill="x", pady=(theme.GAP, 0))
        self.add_contact_btn = ttk.Button(cbar, text="＋ Контакт", command=self.add_contact)
        self.add_contact_btn.pack(side="left")
        self.edit_contact_btn = ttk.Button(cbar, text="Изменить контакт", command=self.edit_contact)
        self.edit_contact_btn.pack(side="left", padx=8)
        self.delete_contact_btn = ttk.Button(cbar, text="Удалить контакт", style="Danger.TButton", command=self.delete_contact)
        self.delete_contact_btn.pack(side="left")
        self.build_status(self).pack(fill="x", pady=(8, 0))
        self.busy_widgets += [self.new_btn, self.reload_btn]
        self._update_buttons()

    def set_busy(self, busy):
        super().set_busy(busy)
        if busy:
            for btn in (self.edit_btn, self.toggle_btn, self.summary_btn, self.add_contact_btn, self.edit_contact_btn, self.delete_contact_btn):
                btn.config(state="disabled")
        else:
            self._update_buttons()

    # ---------- Данные ----------

    def reload(self, done_text=None):
        if self.busy:
            return
        self.loaded = True
        self.show_status("Загрузка поставщиков...", "gray")
        self.run(self.db.load_suppliers, lambda rows: self._loaded(rows, done_text))

    def _loaded(self, rows, done_text):
        self.suppliers = rows
        self.by_id = {row["id"]: row for row in rows}
        self._render()
        self.show_status(done_text or "", "green" if done_text else "gray")

    def visible(self):
        rows = self.suppliers if self.inactive_var.get() else [r for r in self.suppliers if r["active"]]
        return search(rows, self.search_var.get())

    def _render(self):
        selected = self._selected_id()
        rows = self.visible()
        self.tree.delete(*self.tree.get_children())
        for row in rows:
            self.tree.insert("", "end", iid=str(row["id"]), tags=() if row["active"] else ("off",),
                             values=(row["name"], contacts_text(row["contacts"]), "Активен" if row["active"] else "Отключён"))
        if selected is not None and self.tree.exists(str(selected)):
            self.tree.selection_set(str(selected))
        self.count_label.config(text=f"Найдено: {len(rows)} из {len(self.suppliers)}")
        self.empty_label.config(text=EMPTY_SUPPLIERS if not self.suppliers else (NOTHING_FOUND if not rows else ""))
        self._show_card()

    def _selected_id(self):
        selected = self.tree.selection()
        return int(selected[0]) if selected else None

    def _selected(self):
        return self.by_id.get(self._selected_id())

    def _selected_contact(self):
        row, selected = self._selected(), self.contacts_tree.selection()
        return next((c for c in row["contacts"] if c["id"] == int(selected[0])), None) if row and selected else None

    def _selection_changed(self):
        self._show_card()

    def _show_card(self):
        row = self._selected()
        self.contacts_tree.delete(*self.contacts_tree.get_children())
        if row is None:
            self.comment_label.config(text="")
            self.summary_label.config(text=SUMMARY_HINT)
            self.summary_for = None
        else:
            if self.summary_for != row["id"]:
                self.summary_label.config(text=SUMMARY_HINT)
                self.summary_for = None
            self.comment_label.config(text=f"{row['name']}. Комментарий: {row['comment'] or '—'}")
            for c in row["contacts"]:
                self.contacts_tree.insert("", "end", iid=str(c["id"]), values=(CONTACT_LABELS.get(c["kind"], "Другое"), c["value"], c["note"]))
        self._update_buttons()

    def _update_buttons(self):
        row = self._selected()
        state = "normal" if row and not self.busy else "disabled"
        for btn in (self.edit_btn, self.toggle_btn, self.summary_btn, self.add_contact_btn):
            btn.config(state=state)
        contact_state = "normal" if row and self._selected_contact() and not self.busy else "disabled"
        self.edit_contact_btn.config(state=contact_state)
        self.delete_contact_btn.config(state=contact_state)
        if row:
            self.toggle_btn.config(text="Отключить" if row["active"] else "Включить")

    # ---------- Поставщик ----------

    def new(self):
        if self.busy:
            return

        def submit(v):
            try:
                name, _comment = check_supplier(v["name"], v["comment"])
            except AppError as e:
                return str(e)
            self.show_status("Создание поставщика...", "gray")
            self.run(lambda: self.db.save_supplier(None, v["name"], v["comment"]), lambda _id: self.reload(f"Поставщик «{name}» создан."))
            return None

        FormDialog(self, "Новый поставщик", [("name", "Название:", "", False), ("comment", "Комментарий:", "", False)], submit, ok_text="Создать")

    def edit(self):
        row = self._selected()
        if row is None or self.busy:
            return

        def submit(v):
            try:
                name, _comment = check_supplier(v["name"], v["comment"])
            except AppError as e:
                return str(e)
            self.show_status("Сохранение...", "gray")
            self.run(lambda: self.db.save_supplier(row["id"], v["name"], v["comment"]), lambda _id: self.reload(f"Поставщик «{name}» сохранён."))
            return None

        FormDialog(self, "Поставщик", [("name", "Название:", row["name"], False), ("comment", "Комментарий:", row["comment"], False)], submit,
                   ok_text="Сохранить")

    def toggle_active(self):
        row = self._selected()
        if row is None or self.busy:
            return
        activate = not row["active"]
        if not activate and not messagebox.askyesno(
                "Отключить поставщика",
                f"Отключить поставщика «{row['name']}»?\n\nНовые накладные на него создать будет нельзя, а черновики этого поставщика можно будет "
                "провести только после его включения. Проведённые накладные не меняются.", parent=self):
            return
        self.show_status("Сохранение...", "gray")
        self.run(lambda: self.db.set_supplier_active(row["id"], activate),
                 lambda _id: self.reload(f"Поставщик «{row['name']}» " + ("включён." if activate else "отключён.")))

    # ---------- Итог закупок (только по кнопке) ----------

    def summary(self):
        row = self._selected()
        if row is None or self.busy:
            return
        self.show_status("Загрузка итога закупок...", "gray")
        self.run(lambda: self.db.load_supplier_summary(row["id"]), lambda data: self._summary_loaded(row, data))

    def _summary_loaded(self, row, data):
        self.show_status("")
        if self._selected_id() != row["id"]:           # пока шёл запрос, выбрали другого поставщика
            return
        confirmed = sum(1 for r in data["receipts"] if r["status"] == "confirmed")
        cancelled = sum(1 for r in data["receipts"] if r["status"] == "cancelled")
        self.summary_for = row["id"]
        self.summary_label.config(text=f"Закупки (проведённые накладные): {fmt_money(data['purchases_total'])}. "
                                       f"Накладных проведено: {confirmed}, отменено: {cancelled}.")

    # ---------- Контакты ----------

    def _contact_dialog(self, title, row, contact):
        kinds = list(CONTACT_LABELS.values())
        by_label = {label: kind for kind, label in CONTACT_LABELS.items()}

        def submit(v):
            kind = by_label.get(v["kind"])
            try:
                check_supplier_contact(kind, v["value"], v["note"])
            except AppError as e:
                return str(e)
            self.show_status("Сохранение контакта...", "gray")
            self.run(lambda: self.db.save_supplier_contact(row["id"], contact["id"] if contact else None, kind, v["value"], v["note"]),
                     lambda _id: self.reload("Контакт сохранён."))
            return None

        FormDialog(self, title, [("kind", "Вид:", CONTACT_LABELS.get(contact["kind"], kinds[0]) if contact else kinds[0], False, kinds),
                                 ("value", "Значение:", contact["value"] if contact else "", False),
                                 ("note", "Примечание:", contact["note"] if contact else "", False)], submit,
                   ok_text="Сохранить" if contact else "Добавить")

    def add_contact(self):
        row = self._selected()
        if row is not None and not self.busy:
            self._contact_dialog("Новый контакт", row, None)

    def edit_contact(self):
        row, contact = self._selected(), self._selected_contact()
        if row is not None and contact is not None and not self.busy:
            self._contact_dialog("Контакт", row, contact)

    def delete_contact(self):
        contact = self._selected_contact()
        if contact is None or self.busy:
            return
        if not messagebox.askyesno("Удалить контакт", f"Удалить контакт «{contact['value']}»? Отменить это действие нельзя.", parent=self):
            return
        self.show_status("Удаление контакта...", "gray")
        self.run(lambda: self.db.delete_supplier_contact(contact["id"]), lambda _ok: self.reload("Контакт удалён."))


class ReceiptsTab(Panel):
    """Вкладка «Поступления»: список накладных с фильтрами, открытие, проведение и отмена. Данные читаются при первом показе (on_show).

    Итог накладной — из ответа сервера. «Провести» только здесь. После проведения и отмены вызывается on_stock_changed (вкладка товаров станет
    устаревшей и перечитается при следующем показе).
    """

    def __init__(self, master, db, on_auth_error, on_stock_changed=None):
        super().__init__(master, db, on_auth_error)
        self.on_stock_changed = on_stock_changed
        self.receipts = []
        self.suppliers = []
        self.by_id = {}
        self.loaded = False
        self.editor = None
        self._build()

    def on_show(self):
        if not self.loaded:
            self.loaded = True
            self.reload()

    # ---------- Разметка ----------

    def _build(self):
        bar = ttk.Frame(self)
        bar.pack(fill="x", pady=(0, theme.GAP))
        self.new_btn = ttk.Button(bar, text="＋ Новая накладная", style="Primary.TButton", command=self.new)
        self.new_btn.pack(side="left")
        self.open_btn = ttk.Button(bar, text="Открыть", command=self.open)
        self.open_btn.pack(side="left", padx=8)
        self.confirm_btn = ttk.Button(bar, text="Провести", style="Success.TButton", command=self.confirm)
        self.confirm_btn.pack(side="left")
        self.cancel_btn = ttk.Button(bar, text="Отменить", style="Danger.TButton", command=self.cancel)
        self.cancel_btn.pack(side="left", padx=8)
        self.reload_btn = ttk.Button(bar, text="Обновить", command=self.reload)
        self.reload_btn.pack(side="right")
        filters = ttk.Frame(self)
        filters.pack(fill="x", pady=(0, theme.GAP))
        ttk.Label(filters, text="Поставщик:").pack(side="left")
        self.supplier_box = ttk.Combobox(filters, values=[ALL_SUPPLIERS], state="readonly", width=22)
        self.supplier_box.set(ALL_SUPPLIERS)
        self.supplier_box.pack(side="left", padx=8)
        ttk.Label(filters, text="Статус:").pack(side="left")
        self.status_box = ttk.Combobox(filters, values=[ALL_STATUSES, *STATUS_LABELS.values()], state="readonly", width=14)
        self.status_box.set(ALL_STATUSES)
        self.status_box.pack(side="left", padx=8)
        ttk.Label(filters, text="Период с:").pack(side="left")
        self.from_var, self.to_var = tk.StringVar(), tk.StringVar()
        from_entry = ttk.Entry(filters, textvariable=self.from_var, width=11)
        from_entry.pack(side="left", padx=(4, 8))
        ttk.Label(filters, text="по:").pack(side="left")
        to_entry = ttk.Entry(filters, textvariable=self.to_var, width=11)
        to_entry.pack(side="left", padx=(4, 8))
        for entry in (from_entry, to_entry):
            entry.bind("<Return>", lambda _e: self.reload())
        self.apply_btn = ttk.Button(filters, text="Показать", command=self.reload)
        self.apply_btn.pack(side="left")
        self.reset_btn = ttk.Button(filters, text="Сбросить", command=self.reset_filters)
        self.reset_btn.pack(side="left", padx=8)
        frame, self.tree = theme.make_table(
            self, [("id", "№", 60, "center"), ("date", "Дата", 100, "center"), ("supplier", "Поставщик", 220, "w"), ("number", "Номер документа", 150, "w"),
                   ("status", "Статус", 110, "center"), ("total", "Итог", 130, "e")],
            height=12, tags={"draft": theme.WARNING, "confirmed": theme.SUCCESS, "cancelled": theme.DISABLED_FG})
        frame.pack(fill="both", expand=True)
        self.tree.bind("<<TreeviewSelect>>", lambda _e: self._update_buttons())
        self.tree.bind("<Double-1>", lambda _e: self.open())
        self.empty_label = ttk.Label(self, text="", style="Muted.TLabel")
        self.empty_label.pack(anchor="w", pady=(4, 0))
        self.limit_label = ttk.Label(self, text="", style="Muted.TLabel")
        self.limit_label.pack(anchor="w")
        self.build_status(self).pack(fill="x", pady=(8, 0))
        self.busy_widgets += [self.new_btn, self.reload_btn, self.apply_btn, self.reset_btn]
        self._update_buttons()

    def set_busy(self, busy):
        super().set_busy(busy)
        if busy:
            for btn in (self.open_btn, self.confirm_btn, self.cancel_btn):
                btn.config(state="disabled")
        else:
            self._update_buttons()

    # ---------- Данные ----------

    def _filters(self):
        supplier = self.supplier_box.get()
        supplier_id = next((s["id"] for s in self.suppliers if s["name"] == supplier), None) if supplier != ALL_SUPPLIERS else None
        status = next((code for code, label in STATUS_LABELS.items() if label == self.status_box.get()), None)
        return supplier_id, status, parse_doc_date(self.from_var.get()), parse_doc_date(self.to_var.get())

    def reset_filters(self):
        self.supplier_box.set(ALL_SUPPLIERS)
        self.status_box.set(ALL_STATUSES)
        self.from_var.set("")
        self.to_var.set("")
        self.reload()

    def reload(self, done_text=None):
        if self.busy:
            return
        self.loaded = True
        try:
            filters = self._filters()
        except AppError as e:
            self.show_status(str(e), "red")
            return
        self.show_status("Загрузка накладных...", "gray")
        self.run(lambda: {"receipts": self.db.load_receipts(*filters), "suppliers": self.db.load_suppliers()}, lambda data: self._loaded(data, done_text))

    def _loaded(self, data, done_text):
        self.receipts, self.suppliers = data["receipts"], data["suppliers"]
        self.by_id = {row["id"]: row for row in self.receipts}
        values = [ALL_SUPPLIERS] + [s["name"] for s in self.suppliers]
        current = self.supplier_box.get()
        self.supplier_box.config(values=values)
        self.supplier_box.set(current if current in values else ALL_SUPPLIERS)
        self._render()
        self.show_status(done_text or "", "green" if done_text else "gray")

    def _render(self):
        selected = self._selected_id()
        self.tree.delete(*self.tree.get_children())
        for row in self.receipts:
            self.tree.insert("", "end", iid=str(row["id"]), tags=(row["status"],), values=(
                row["id"], fmt_doc_date(row["doc_date"]), row["supplier"], row["doc_number"] or "", STATUS_LABELS[row["status"]], fmt_money(row["total"])))
        if selected is not None and self.tree.exists(str(selected)):
            self.tree.selection_set(str(selected))
        self.empty_label.config(text=EMPTY_RECEIPTS if not self.receipts else "")
        self.limit_label.config(text=RECEIPTS_LIMIT_NOTE if len(self.receipts) >= RECEIPT_LIST_LIMIT else "")
        self._update_buttons()

    def _selected_id(self):
        selected = self.tree.selection()
        return int(selected[0]) if selected else None

    def _selected(self):
        return self.by_id.get(self._selected_id())

    def _update_buttons(self):
        row = self._selected()
        free = bool(row) and not self.busy
        self.open_btn.config(state="normal" if free else "disabled")
        self.confirm_btn.config(state="normal" if free and row["status"] == "draft" else "disabled")
        self.cancel_btn.config(state="normal" if free and row["status"] in ("draft", "confirmed") else "disabled")

    # ---------- Действия ----------

    def _open_editor(self, receipt_id):
        if self.editor is not None and self.editor.winfo_exists():
            self.editor.lift()
            return
        self.editor = ReceiptEditor(self, self.db, self.on_auth_error, receipt_id, on_saved=self.reload)

    def new(self):
        if not self.busy:
            self._open_editor(None)

    def open(self):
        row = self._selected()
        if row is not None and not self.busy:
            self._open_editor(row["id"])

    def _stock_changed(self):
        if self.on_stock_changed is not None:
            self.on_stock_changed()

    def confirm(self):
        row = self._selected()
        if row is None or row["status"] != "draft" or self.busy:
            return
        if not messagebox.askyesno(
                "Провести накладную",
                f"Провести накладную №{row['id']} ({row['supplier']})?\n\nОстатки товаров увеличатся, закупочные цены обновятся. "
                "Проведённую накладную изменить нельзя — её можно только отменить.", parent=self):
            return
        self.show_status("Проведение накладной...", "gray")
        self.run(lambda: self.db.confirm_receipt(row["id"]), lambda result: self._confirmed(row, result))

    def _confirmed(self, row, result):
        self._stock_changed()
        text = (f"Накладная №{row['id']} уже была проведена ранее." if result["duplicate"]
                else f"Накладная №{row['id']} проведена: остатки и закупочные цены обновлены на сервере.")
        self.reload(text)

    def cancel(self):
        row = self._selected()
        if row is None or row["status"] not in ("draft", "confirmed") or self.busy:
            return
        confirmed = row["status"] == "confirmed"

        def submit(v):
            try:
                check_price_reason(v["reason"])
            except AppError as e:
                return str(e)
            self.show_status("Отмена накладной...", "gray")
            self.run(lambda: self.db.cancel_receipt(row["id"], v["reason"]), lambda result: self._cancelled(row, result))
            return None

        hint = ("Накладная проведена: её приход будет откатан, остатки товаров уменьшатся. Если товар уже израсходован, сервер откажет."
                if confirmed else "Черновик будет закрыт; вернуть его нельзя.")
        FormDialog(self, f"Отменить накладную №{row['id']}", [("reason", "Причина:", "", False)], submit, ok_text="Отменить накладную",
                   ok_style="Danger.TButton", hint=hint)

    def _cancelled(self, row, result):
        self._stock_changed()
        if result["duplicate"]:
            text = f"Накладная №{row['id']} уже была отменена ранее."
        elif result.get("discarded_draft"):
            text = f"Черновик накладной №{row['id']} отменён."
        else:
            text = f"Накладная №{row['id']} отменена: приход откатан, остатки товаров уменьшены."
        self.reload(text)

    def destroy(self):
        if self.editor is not None and self.editor.winfo_exists():
            self.editor.destroy()
        super().destroy()


class RecipesTab(Panel):
    """Вкладка «Технологические карты»: блюда меню, состав выбранного блюда, оценка стоимости порции, редактор рецепта.

    Данные читаются при первом показе (on_show). Сервер не умеет выдавать состояние рецептов для всего меню одним запросом, поэтому колонка «Рецепт»
    заполняется по мере просмотра блюд (до этого «—»). Расход при продаже интерфейс не считает; стоимость порции — оценка сервера.
    """

    def __init__(self, master, db, on_auth_error):
        super().__init__(master, db, on_auth_error)
        self.menu = []
        self.by_id = {}
        self.states = {}            # id блюда -> состояние рецепта, уже полученное от сервера
        self.loaded = False
        self.card_for = None        # блюдо, для которого показана карточка
        self.editor = None
        self._build()

    def on_show(self):
        if not self.loaded:
            self.loaded = True
            self.reload()

    # ---------- Разметка ----------

    def _build(self):
        bar = ttk.Frame(self)
        bar.pack(fill="x", pady=(0, theme.GAP))
        self.edit_btn = ttk.Button(bar, text="Изменить состав", style="Primary.TButton", command=self.edit)
        self.edit_btn.pack(side="left")
        ttk.Label(bar, text="Поиск:").pack(side="left", padx=(16, 0))
        self.search_var = tk.StringVar()
        self.search_var.trace_add("write", lambda *_a: self._render())
        ttk.Entry(bar, textvariable=self.search_var, width=24).pack(side="left", padx=8)
        self.reload_btn = ttk.Button(bar, text="Обновить", command=self.reload)
        self.reload_btn.pack(side="right")
        frame, self.tree = theme.make_table(
            self, [("code", "Код", 70, "center"), ("name", "Блюдо", 260, "w"), ("category", "Категория", 160, "w"), ("state", "Рецепт", 110, "center")], height=8)
        frame.pack(fill="both", expand=True)
        self.tree.bind("<<TreeviewSelect>>", lambda _e: self._selection_changed())
        self.tree.bind("<Double-1>", lambda _e: self.edit())
        self.empty_label = ttk.Label(self, text="", style="Muted.TLabel")
        self.empty_label.pack(anchor="w", pady=(4, 0))
        card = ttk.LabelFrame(self, text="Состав блюда", padding=theme.PAD)
        card.pack(fill="x", pady=(theme.GAP, 0))
        self.state_label = ttk.Label(card, text="Выберите блюдо, чтобы увидеть рецепт.", wraplength=760, justify="left")
        self.state_label.pack(anchor="w")
        cframe, self.lines_tree = theme.make_table(
            card, [("product", "Ингредиент", 240, "w"), ("qty", "На порцию", 90, "e"), ("unit", "Ед.", 50, "center"), ("storage", "В единице хранения", 150, "w"),
                   ("price", "Цена, ₸ за ед. хранения", 150, "e"), ("cost", "Стоимость, ₸", 100, "e")], height=5)
        cframe.pack(fill="x", pady=(4, 0))
        self.cost_label = ttk.Label(card, text="", style="Muted.TLabel", wraplength=760, justify="left")
        self.cost_label.pack(anchor="w", pady=(4, 0))
        self.build_status(self).pack(fill="x", pady=(8, 0))
        self.busy_widgets += [self.reload_btn]
        self._update_buttons()

    def set_busy(self, busy):
        super().set_busy(busy)
        if busy:
            self.edit_btn.config(state="disabled")
        else:
            self._update_buttons()

    # ---------- Блюда ----------

    def reload(self, done_text=None):
        if self.busy:
            return
        self.loaded = True
        self.show_status("Загрузка блюд...", "gray")
        self.run(self.db.load_all_menu, lambda rows: self._menu_loaded(rows, done_text))

    def _menu_loaded(self, rows, done_text):
        self.menu = [r for r in rows if not r.get("archived")]
        self.by_id = {r["id"]: r for r in self.menu}
        self._render()
        self.show_status(done_text or "", "green" if done_text else "gray")
        self._load_selected()

    def visible(self):
        return search(self.menu, self.search_var.get())

    def _render(self):
        selected = self._selected_id()
        rows = self.visible()
        self.tree.delete(*self.tree.get_children())
        for row in rows:
            self.tree.insert("", "end", iid=str(row["id"]), values=(row.get("code") or "", row["name"], row.get("category") or "", self._state_text(row["id"])))
        if selected is not None and self.tree.exists(str(selected)):
            self.tree.selection_set(str(selected))
        self.empty_label.config(text=EMPTY_MENU if not self.menu else (NOTHING_FOUND if not rows else ""))
        self._update_buttons()

    def _state_text(self, item_id):
        return STATE_LABELS.get(self.states.get(item_id), "—")

    def _selected_id(self):
        selected = self.tree.selection()
        return int(selected[0]) if selected else None

    def _selected(self):
        return self.by_id.get(self._selected_id())

    def _update_buttons(self):
        self.edit_btn.config(state="normal" if self._selected() and not self.busy else "disabled")

    # ---------- Карточка рецепта ----------

    def _selection_changed(self):
        self._update_buttons()
        self._load_selected()

    def _load_selected(self):
        """Прочитать рецепт и оценку стоимости выбранного блюда (если карточка ещё не показана для него)."""
        item_id = self._selected_id()
        if item_id is None:
            self.card_for = None
            self._clear_card("Выберите блюдо, чтобы увидеть рецепт.")
            return
        if self.busy or self.card_for == item_id:
            return
        self.show_status("Загрузка рецепта...", "gray")
        self.run(lambda: self._fetch_card(item_id), self._card_loaded)

    def _fetch_card(self, item_id):
        recipe = self.db.load_recipe(item_id)
        cost = self.db.load_recipe_cost(item_id) if recipe["state"] == "ok" else None
        return item_id, recipe, cost

    def _clear_card(self, text):
        self.lines_tree.delete(*self.lines_tree.get_children())
        self.state_label.config(text=text)
        self.cost_label.config(text="")

    def _card_loaded(self, data):
        item_id, recipe, cost = data
        self.states[item_id] = recipe["state"]
        self._render()
        self.show_status("")
        if self._selected_id() != item_id:          # пока шёл запрос, выбрали другое блюдо
            self.card_for = None
            self._load_selected()
            return
        self.card_for = item_id
        self._show_card(recipe, cost)

    def _show_card(self, recipe, cost):
        self._clear_card({"none": RECIPE_NONE, "invalid": RECIPE_INVALID}.get(recipe["state"], "Рецепт сохранён."))
        by_product = {line["product_id"]: line for line in (cost["lines"] if cost else [])}
        for line in recipe["lines"]:
            priced = by_product.get(line["product_id"], {})
            storage = f"{fmt_decimal(line['qty_storage'])} {line['storage_unit']}" if line["qty_storage"] is not None else "—"
            price = priced.get("purchase_price")
            line_cost = priced.get("cost")
            self.lines_tree.insert("", "end", values=(line["product"], fmt_decimal(line["qty"]), line["unit"], storage,
                                                      fmt_price(None if price is None else Decimal(str(price))) if priced else "—",
                                                      fmt_price(None if line_cost is None else Decimal(str(line_cost))) if priced else "—"))
        if cost is not None and cost["cost"] is not None:
            self.cost_label.config(text=f"Стоимость порции (оценка по текущим закупочным ценам): {fmt_money(cost['cost'])}" + ("" if cost["complete"] else COST_PARTIAL))

    # ---------- Редактор ----------

    def edit(self):
        row = self._selected()
        if row is None or self.busy:
            return
        if self.editor is not None and self.editor.winfo_exists():
            self.editor.lift()
            return
        self.editor = RecipeEditor(self, self.db, self.on_auth_error, {"id": row["id"], "name": row["name"]}, on_saved=lambda: self._recipe_saved(row["id"]))

    def _recipe_saved(self, item_id):
        self.states.pop(item_id, None)
        if self.card_for == item_id:
            self.card_for = None
        self._render()
        self._load_selected()

    def destroy(self):
        if self.editor is not None and self.editor.winfo_exists():
            self.editor.destroy()
        super().destroy()


class LedgerWindow(tk.Toplevel):
    """Результат сверки журнала и остатков — только чтение; показываются только расхождения, которые вернул сервер."""

    def __init__(self, master, rows):
        super().__init__(master)
        self.title("Сверка журнала и остатков")
        self.transient(master.winfo_toplevel())
        self.minsize(640, 280)
        body = ttk.Frame(self, padding=theme.PAD)
        body.pack(fill="both", expand=True)
        ttk.Label(body, text="Найдены расхождения", style="H2.TLabel").pack(anchor="w")
        ttk.Label(body, text="Остаток товара не совпадает с суммой его движений. Исправление — отдельной операцией (инвентаризация появится позже).",
                  style="Muted.TLabel", wraplength=600, justify="left").pack(anchor="w", pady=(0, theme.GAP))
        frame, self.tree = theme.make_table(
            body, [("name", "Товар", 220, "w"), ("stock", "Остаток", 110, "e"), ("ledger", "Сумма движений", 130, "e"), ("last", "Остаток после последнего", 170, "e")], height=8)
        frame.pack(fill="both", expand=True)
        for i, row in enumerate(rows):
            self.tree.insert("", "end", iid=str(i), values=(row["name"], fmt_decimal(row["stock"]), fmt_decimal(row["ledger"]),
                                                            "—" if row["last_balance"] is None else fmt_decimal(row["last_balance"])))
        ttk.Button(body, text="Закрыть", command=self.destroy).pack(anchor="e", pady=(theme.GAP, 0))
        self.bind("<Escape>", lambda _e: self.destroy())


def movement_document(row):
    """Откуда движение: заказ или документ (только номера из ответа сервера)."""
    parts = []
    if row["order_id"] is not None:
        parts.append(f"заказ №{row['order_id']}")
    if row["ref_id"] is not None:
        parts.append({"receipt": "накладная", "receipt_cancel": "накладная", "count": "инвентаризация"}.get(row["kind"], "документ") + f" №{row['ref_id']}")
    return ", ".join(parts)


def movement_delta(value):
    return ("+" if value > 0 else "") + fmt_decimal(value)


class MovementsTab(Panel):
    """Вкладка «Движения»: история движений выбранного товара (только чтение, порядок и состав задаёт сервер), списание потерь, сверка журнала.

    Сервер отдаёт историю одного товара без фильтров по виду и периоду, поэтому есть только выбор товара. Остатки и итоги интерфейс не считает.
    Данные читаются при каждом показе вкладки (on_show): товары и остатки могли измениться на других вкладках (новый товар, поступление, цена) и в кассе.
    """

    def __init__(self, master, db, on_auth_error, on_stock_changed=None):
        super().__init__(master, db, on_auth_error)
        self.on_stock_changed = on_stock_changed
        self.products = []
        self.by_label = {}
        self.loaded = False
        self.stale = False
        self.shown_for = None       # товар, для которого показана история
        self.rows = []
        self.op_key = self.attempt_sig = self.unconfirmed = None    # ключ повторной отправки списания потерь
        self._build()

    def mark_stale(self):
        self.stale = True

    def on_show(self):
        if not self.busy:
            self.reload()

    # ---------- Разметка ----------

    def _build(self):
        bar = ttk.Frame(self)
        bar.pack(fill="x", pady=(0, theme.GAP))
        ttk.Label(bar, text="Товар:").pack(side="left")
        self.product_box = ttk.Combobox(bar, values=[], state="readonly", width=34)
        self.product_box.pack(side="left", padx=8)
        self.product_box.bind("<<ComboboxSelected>>", lambda _e: self._selection_changed())
        self.write_off_btn = ttk.Button(bar, text="Списать потери…", style="Primary.TButton", command=self.write_off)
        self.write_off_btn.pack(side="left", padx=8)
        self.ledger_btn = ttk.Button(bar, text="Сверка журнала", command=self.ledger)
        self.ledger_btn.pack(side="left")
        self.reload_btn = ttk.Button(bar, text="Обновить", command=self.reload)
        self.reload_btn.pack(side="right")
        self.stock_label = ttk.Label(self, text="", style="Muted.TLabel")
        self.stock_label.pack(anchor="w", pady=(0, 4))
        frame, self.tree = theme.make_table(
            self, [("date", "Дата", 120, "center"), ("kind", "Вид", 170, "w"), ("delta", "Изменение", 90, "e"), ("balance", "Остаток после", 100, "e"),
                   ("cost", "Цена, ₸", 80, "e"), ("doc", "Документ", 130, "w"), ("reason", "Причина", 220, "w"), ("who", "Кто", 120, "w")],
            height=12, tags={"minus": theme.DANGER})
        frame.pack(fill="both", expand=True)
        self.empty_label = ttk.Label(self, text=PICK_PRODUCT, style="Muted.TLabel")
        self.empty_label.pack(anchor="w", pady=(4, 0))
        self.limit_label = ttk.Label(self, text="", style="Muted.TLabel")
        self.limit_label.pack(anchor="w")
        self.build_status(self).pack(fill="x", pady=(8, 0))
        self._update_buttons()

    def set_busy(self, busy):
        super().set_busy(busy)
        state = "disabled" if busy else "readonly"
        self.product_box.config(state=state)
        self.reload_btn.config(state="disabled" if busy else "normal")
        self._update_buttons()

    def _update_buttons(self):
        free = not self.busy
        self.write_off_btn.config(state="normal" if free and self._selected() is not None else "disabled")
        self.ledger_btn.config(state="normal" if free and self.loaded else "disabled")

    def _selected(self):
        return self.by_label.get(self.product_box.get())

    # ---------- Загрузка ----------

    def reload(self, done_text=None):
        """Перечитать товары и историю выбранного товара одним запросом."""
        if self.busy:
            return
        self.stale = False
        selected = self._selected()
        product_id = selected["id"] if selected else None
        self.show_status("Загрузка движений...", "gray")
        self.run(lambda: self._fetch(product_id), lambda data: self._loaded(data, done_text))

    def _fetch(self, product_id):
        products = self.db.load_stock_products()
        rows = self.db.load_stock_movements(product_id) if product_id is not None and any(p["id"] == product_id for p in products) else None
        return product_id, products, rows

    def _loaded(self, data, done_text):
        product_id, products, rows = data
        self.loaded = True
        self.products = sorted(products, key=lambda p: p["name"].casefold())
        self.by_label = {self._label(p): p for p in self.products}
        self.product_box.config(values=list(self.by_label))
        current = next((label for label, p in self.by_label.items() if p["id"] == product_id), "")
        self.product_box.set(current)
        self.show_status(done_text or "", "green" if done_text else "gray")
        if current:
            self._show(self.by_label[current], rows)
        else:
            self._show(None, None)

    @staticmethod
    def _label(product):
        return product_label(product) + ("" if product["active"] else INACTIVE_NOTE)

    def _selection_changed(self):
        product = self._selected()
        self._update_buttons()
        if product is None or self.busy:
            return
        self.show_status("Загрузка движений...", "gray")
        self.run(lambda: (product, self.db.load_stock_movements(product["id"])), lambda data: self._history_loaded(*data))

    def _history_loaded(self, product, rows):
        self.show_status("")
        current = self._selected()
        if current is None or current["id"] != product["id"]:       # пока шёл запрос, выбрали другой товар
            self._selection_changed()
            return
        self._show(current, rows)

    def _show(self, product, rows):
        self.tree.delete(*self.tree.get_children())
        self.shown_for = product["id"] if product else None
        self.rows = rows or []
        if product is None or rows is None:
            self.stock_label.config(text="")
            self.empty_label.config(text=PICK_PRODUCT)
            self.limit_label.config(text="")
            self._update_buttons()
            return
        self.stock_label.config(text=f"Остаток: {fmt_decimal(product['stock'])} {product['unit']}.")
        for row in rows:
            self.tree.insert("", "end", iid=str(row["id"]), tags=("minus",) if row["delta"] < 0 else (), values=(
                to_local_time(row["created_at"]), KIND_LABELS[row["kind"]], movement_delta(row["delta"]), fmt_decimal(row["balance_after"]),
                "" if row["unit_cost"] is None else fmt_price(row["unit_cost"]), movement_document(row), row["reason"] or "",
                row["actor_name"] or ("Система" if row["actor_kind"] == "system" else "")))
        self.empty_label.config(text=NO_MOVEMENTS if not rows else "")
        self.limit_label.config(text=f"Показаны последние {MOVEMENT_LIMIT} записей" if len(rows) >= MOVEMENT_LIMIT else "")
        self._update_buttons()

    # ---------- Потери ----------

    def write_off(self):
        product = self._selected()
        if product is None or self.busy:
            return

        def submit(v):
            try:
                qty = parse_receipt_qty(v["qty"])
                reason = check_write_off_reason(v["reason"])
            except AppError as e:
                return str(e)
            if qty > product["stock"]:
                return f"Нельзя списать больше остатка: сейчас {fmt_decimal(product['stock'])} {product['unit']}."
            if not messagebox.askyesno("Списать потери", f"Списать {fmt_decimal(qty)} {product['unit']} товара «{product['name']}»?\n\nПричина: {reason}\n\n"
                                       "Списание нельзя отменить из этого окна: оно останется в истории движений.", parent=self):
                return None
            self._send_write_off(product, qty, reason, v)
            return None

        FormDialog(self, f"Списание потерь: {product['name']}", [("qty", f"Количество, {product['unit']}:", "", False), ("reason", "Причина:", "", False)],
                   submit, ok_text="Списать", hint=f"Остаток: {fmt_decimal(product['stock'])} {product['unit']}. Количество — в единице хранения, до 6 знаков.")

    def _send_write_off(self, product, qty, reason, values):
        signature = (product["id"], qty, reason)
        if signature != self.attempt_sig:           # изменилось содержимое — это новая попытка с новым ключом
            self.op_key = None
        if self.op_key is None:
            self.op_key = uuid.uuid4()
        if self.unconfirmed is not None and self.op_key != self.unconfirmed:
            if not messagebox.askyesno(LOSS_UNCONFIRMED_TITLE, LOSS_UNCONFIRMED_TEXT, parent=self):
                return
            self.unconfirmed = None
        self.attempt_sig = signature
        key = self.op_key
        self.show_status("Списание...", "gray")
        self.run(lambda: self.db.write_off_stock(key, product["id"], values["qty"], values["reason"]), lambda result: self._written_off(product, result),
                 lambda error: self._write_off_failed(key, error))

    def _write_off_failed(self, key, error):
        if error.code == "network":
            self.unconfirmed = key                  # ответа нет: списание могло выполниться; повтор с тем же ключом безопасен
        elif key == self.unconfirmed and error.code != "auth":
            self.unconfirmed = None                 # сервер ответил отказом: списания с этим ключом нет
        self.handle_error(error)

    def _written_off(self, product, result):
        self.op_key = self.attempt_sig = self.unconfirmed = None
        if self.on_stock_changed is not None:
            self.on_stock_changed()
        if result["duplicate"]:
            text = LOSS_DUPLICATE
        else:
            text = f"Списано {fmt_decimal(result['written_off'])} {product['unit']}: «{product['name']}»."
        self.reload(text)

    # ---------- Сверка журнала ----------

    def ledger(self):
        if self.busy or not self.loaded:
            return
        self.show_status("Сверка журнала...", "gray")
        self.run(self.db.check_stock_ledger, self._ledger_done)

    def _ledger_done(self, rows):
        if not rows:
            self.show_status("Сверка: расхождений между журналом и остатками нет.", "green")
            return
        self.show_status(f"Сверка: найдены расхождения ({len(rows)}).", "red")
        LedgerWindow(self, rows)
