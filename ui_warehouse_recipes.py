"""Редактор технологической карты блюда раздела «Склад» (этап D, docs/WAREHOUSE_UI_IMPLEMENTATION_PLAN.md, раздел 18).

Окно со списком ингредиентов блюда: добавить, изменить, удалить строку, сохранить рецепт. Сохранение заменяет рецепт целиком (admin_set_recipe) и
безопасно повторяется. Расход при продаже интерфейс не считает: показываются только количества на порцию и данные, которые вернул сервер.
Показываются только активные складские товары; один товар — одна строка; единицы строки — только совместимые с единицей хранения товара.
"""

import tkinter as tk
from tkinter import messagebox, ttk

import ui_theme as theme
from db import MAX_RECIPE_LINES, AppError, fmt_decimal, parse_recipe_qty
from ui_base import Panel
from ui_dialogs import FormDialog
from ui_warehouse_receipts import compatible_units, product_label

STATE_LABELS = {"none": "Нет", "invalid": "Некорректный", "ok": "Есть"}
INACTIVE_MARK = " (отключён)"
CLEAR_QUESTION = ("Рецепт будет очищен: у блюда не останется ни одной строки.\n\nПока рецепта нет, блюдо продаётся, но продукты склада по нему не "
                  "списываются. Очистить рецепт?")


class IngredientDialog(FormDialog):
    """Диалог строки рецепта: товар (активные, по алфавиту), количество на порцию, единица (только совместимые с товаром)."""

    def __init__(self, master, title, products, units, on_submit, product_id=None, qty="", unit=None, ok_text="ОК"):
        self.product_by_label = {product_label(p): p for p in products}
        self.units = units
        labels = list(self.product_by_label)
        current = next((label for label, p in self.product_by_label.items() if p["id"] == product_id), labels[0])
        codes = compatible_units(self.product_by_label[current], units)
        super().__init__(master, title, [("product", "Товар:", current, False, labels), ("qty", "Количество на порцию:", qty, False),
                                         ("unit", "Единица:", unit if unit in codes else codes[0], False, codes)],
                         on_submit, ok_text=ok_text, hint="Единицы — только совместимые с единицей хранения товара. Расход при продаже рассчитывает сервер.")
        self.entries["product"].bind("<<ComboboxSelected>>", self._product_changed)

    def _product_changed(self, _event=None):
        codes = compatible_units(self.product_by_label[self.entries["product"].get()], self.units)
        self.entries["unit"].config(values=codes)
        self.entries["unit"].set(codes[0])


class RecipeEditorPanel(Panel):
    def __init__(self, master, db, on_auth_error, item, on_saved=None, on_close=None):
        super().__init__(master, db, on_auth_error)
        self.item = item                    # {id, name}
        self.on_saved = on_saved
        self.on_close = on_close
        self.loaded = False
        self.products, self.units = [], []
        self.active_ids = set()
        self.product_by_label = {}
        self.lines = []                     # {product_id, product, qty, unit, storage_unit, qty_storage}; поля сервера есть только у сохранённых строк
        self.state = "none"
        self.saved_sig = None
        self._build()
        self._load()

    # ---------- Разметка ----------

    def _build(self):
        ttk.Label(self, text=f"Рецепт: {self.item['name']}", style="H1.TLabel").pack(anchor="w")
        self.state_label = ttk.Label(self, text="", style="Muted.TLabel")
        self.state_label.pack(anchor="w", pady=(0, theme.GAP))
        frame, self.tree = theme.make_table(
            self, [("product", "Ингредиент", 260, "w"), ("qty", "На порцию", 100, "e"), ("unit", "Ед.", 60, "center"), ("storage", "В единице хранения", 200, "w")], height=9)
        frame.pack(fill="both", expand=True)
        self.tree.bind("<<TreeviewSelect>>", lambda _e: self._update_buttons())
        self.tree.bind("<Double-1>", lambda _e: self.edit_line())
        ttk.Label(self, text="Рецепт заменяется целиком при сохранении. Повторное сохранение безопасно.", style="Muted.TLabel").pack(anchor="w", pady=(4, 0))
        actions = ttk.Frame(self)
        actions.pack(fill="x", pady=(theme.GAP, 0))
        self.add_btn = ttk.Button(actions, text="Добавить ингредиент", command=self.add_line)
        self.add_btn.pack(side="left")
        self.edit_btn = ttk.Button(actions, text="Изменить", command=self.edit_line)
        self.edit_btn.pack(side="left", padx=8)
        self.remove_btn = ttk.Button(actions, text="Удалить строку", command=self.remove_line)
        self.remove_btn.pack(side="left")
        self.close_btn = ttk.Button(actions, text="Закрыть", command=self.request_close)
        self.close_btn.pack(side="right")
        self.save_btn = ttk.Button(actions, text="Сохранить рецепт", style="Primary.TButton", command=self.save)
        self.save_btn.pack(side="right", padx=8)
        self.build_status(self).pack(fill="x", pady=(8, 0))
        self._update_buttons()

    def set_busy(self, busy):
        super().set_busy(busy)
        self._update_buttons()

    def _update_buttons(self):
        free = self.loaded and not self.busy
        selected = bool(self.tree.selection())
        self.add_btn.config(state="normal" if free else "disabled")
        self.edit_btn.config(state="normal" if free and selected else "disabled")
        self.remove_btn.config(state="normal" if free and selected else "disabled")
        self.save_btn.config(state="normal" if free else "disabled")
        self.close_btn.config(state="disabled" if self.busy else "normal")

    # ---------- Загрузка ----------

    def _load(self):
        self.show_status("Загрузка рецепта...", "gray")
        item_id = self.item["id"]
        self.run(lambda: {"recipe": self.db.load_recipe(item_id), "products": self.db.load_stock_products(), "units": self.db.load_stock_units()}, self._loaded)

    def _loaded(self, data):
        self.units = data["units"]
        self.products = sorted((p for p in data["products"] if p["active"]), key=lambda p: p["name"].casefold())
        self.active_ids = {p["id"] for p in self.products}
        self.product_by_label = {product_label(p): p for p in self.products}
        self.loaded = True
        self._apply(data["recipe"])
        self.show_status("")

    def _apply(self, recipe, done_text=None):
        """Показать рецепт так, как его вернул сервер."""
        self.state = recipe["state"]
        self.lines = [dict(line) for line in recipe["lines"]]
        self.saved_sig = self._signature()
        self._refresh()
        if done_text:
            self.show_status(done_text, "green")

    # ---------- Отображение ----------

    def _signature(self):
        return tuple((l["product_id"], l["qty"], l["unit"]) for l in self.lines)

    def _refresh(self):
        selected = self.tree.selection()
        self.tree.delete(*self.tree.get_children())
        for i, line in enumerate(self.lines):
            name = line["product"] + ("" if line["product_id"] in self.active_ids else INACTIVE_MARK)
            storage = (f"{fmt_decimal(line['qty_storage'])} {line['storage_unit']}" if line.get("qty_storage") is not None else "—")
            self.tree.insert("", "end", iid=str(i), values=(name, fmt_decimal(line["qty"]), line["unit"], storage))
        if selected and self.tree.exists(selected[0]):
            self.tree.selection_set(selected[0])
        self.state_label.config(text=f"Состояние сохранённого рецепта: {STATE_LABELS.get(self.state, '—')}. Строк: {len(self.lines)} из {MAX_RECIPE_LINES}.")
        self._update_buttons()

    # ---------- Строки ----------

    def add_line(self):
        self._dialog(None)

    def edit_line(self):
        selected = self.tree.selection()
        if selected:
            self._dialog(int(selected[0]))

    def remove_line(self):
        selected = self.tree.selection()
        if not selected or not self.loaded or self.busy:
            return
        del self.lines[int(selected[0])]
        self._refresh()

    def _dialog(self, index):
        if not self.loaded or self.busy:
            return
        if not self.products:
            self.show_status("Нет активных товаров. Добавьте товар на вкладке «Товары и остатки».", "red")
            return
        line = self.lines[index] if index is not None else None

        def submit(v):
            product = self.product_by_label.get(v["product"])
            if product is None:
                return "Товар не найден. Закройте окно и откройте рецепт заново."
            try:
                qty = parse_recipe_qty(v["qty"])
            except AppError as e:
                return str(e)
            if v["unit"] not in compatible_units(product, self.units):
                return "Единица несовместима с единицей хранения товара."
            if any(i != index and other["product_id"] == product["id"] for i, other in enumerate(self.lines)):
                return "Этот товар уже есть в рецепте: один товар — одна строка."
            if index is None and len(self.lines) >= MAX_RECIPE_LINES:
                return f"Не больше {MAX_RECIPE_LINES} строк в рецепте."
            new = {"product_id": product["id"], "product": product["name"], "qty": qty, "unit": v["unit"], "storage_unit": product["unit"], "qty_storage": None}
            if index is None:
                self.lines.append(new)
            else:
                self.lines[index] = new
            self._refresh()
            return None

        IngredientDialog(self, "Ингредиент", self.products, self.units, submit, product_id=line["product_id"] if line else None,
                         qty=fmt_decimal(line["qty"]) if line else "", unit=line["unit"] if line else None, ok_text="Сохранить" if line else "Добавить")

    # ---------- Сохранение ----------

    def save(self):
        if self.busy or not self.loaded:
            return
        inactive = [l["product"] for l in self.lines if l["product_id"] not in self.active_ids]
        if inactive:                       # сервер принимает в рецепте только активные товары
            self.show_status(f"В рецепте есть отключённый товар «{inactive[0]}»: замените или удалите строку.", "red")
            return
        if not self.lines and not messagebox.askyesno("Очистить рецепт", CLEAR_QUESTION, parent=self):
            return
        lines = [{"product_id": l["product_id"], "qty": l["qty"], "unit": l["unit"]} for l in self.lines]
        item_id = self.item["id"]
        self.show_status("Сохранение рецепта...", "gray")
        self.run(lambda: self.db.set_recipe(item_id, lines), lambda result: self._saved(result))

    def _saved(self, result):
        self.saved_sig = self._signature()          # сервер принял именно это содержимое
        if self.on_saved is not None:
            self.on_saved()
        done = "Рецепт очищен: блюдо продаётся без списания продуктов." if result["lines"] == 0 else f"Рецепт сохранён. Строк: {result['lines']}."
        item_id = self.item["id"]
        self.show_status("Загрузка рецепта с сервера...", "gray")
        self.run(lambda: self.db.load_recipe(item_id), lambda recipe: self._apply(recipe, done))

    # ---------- Закрытие ----------

    def is_dirty(self):
        return self.loaded and self.saved_sig is not None and self._signature() != self.saved_sig

    def request_close(self):
        """Во время запроса окно не закрывается; несохранённые изменения требуют подтверждения."""
        if self.busy:
            self.show_status("Дождитесь завершения запроса.", "orange")
            return False
        if self.is_dirty() and not messagebox.askyesno("Закрыть без сохранения", "Изменения рецепта не сохранены. Закрыть окно без сохранения?", parent=self):
            return False
        if self.on_close is not None:
            self.on_close()
        return True


class RecipeEditor(tk.Toplevel):
    def __init__(self, master, db, on_auth_error, item, on_saved=None):
        super().__init__(master)
        self.title(f"Рецепт: {item['name']}")
        self.transient(master.winfo_toplevel())
        self.minsize(700, 480)
        self.panel = RecipeEditorPanel(self, db, on_auth_error, item, on_saved=on_saved, on_close=self.destroy)
        self.panel.pack(fill="both", expand=True, padx=theme.PAD, pady=theme.PAD)
        self.protocol("WM_DELETE_WINDOW", self.panel.request_close)
        self.bind("<Escape>", lambda _e: self.panel.request_close())
