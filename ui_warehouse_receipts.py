"""Редактор накладной раздела «Склад» (этап C, docs/WAREHOUSE_UI_IMPLEMENTATION_PLAN.md, раздел 17).

Окно с реквизитами (поставщик, номер, дата, комментарий) и таблицей строк. Итог накладной и суммы строк показываются ТОЛЬКО из ответа сервера
после сохранения черновика: интерфейс их не считает. Проведённая и отменённая накладные открываются только для чтения. «Провести» здесь нет —
оно в списке поступлений.

Повторная отправка: при создании черновика уходит ключ `request_id`. Тот же ключ — при повторе той же попытки без изменений формы; при любом
изменении формы — новый. Если результат попытки неизвестен из-за обрыва связи, а форму после этого изменили, перед отправкой показывается
предупреждение: предыдущая попытка могла сохраниться. После создания окно работает по номеру накладной (обновление черновика, ключ не нужен).
"""

import tkinter as tk
import uuid
from datetime import datetime
from tkinter import messagebox, ttk

import ui_theme as theme
from db import (MAX_RECEIPT_LINES, RPC_ERRORS, AppError, check_receipt_header, fmt_decimal, fmt_doc_date, parse_doc_date,
                parse_receipt_qty, parse_unit_price)
from money import fmt_money
from ui_base import Panel
from ui_dialogs import FormDialog

STATUS_LABELS = {"draft": "Черновик", "confirmed": "Проведена", "cancelled": "Отменена"}
NO_PRODUCTS = "Нет активных товаров. Добавьте товар на вкладке «Товары и остатки»."
UNCONFIRMED_TITLE = "Предыдущая попытка не подтверждена"
UNCONFIRMED_TEXT = ("Прошлая попытка сохранить накладную прервалась из-за связи — накладная могла сохраниться.\n"
                    "Проверьте список поступлений, чтобы не создать дубль.\n\nСохранить текущий вариант как новую накладную?")
TOTAL_PENDING = "Итог по накладной: появится после сохранения черновика (его рассчитывает сервер)."


def product_label(product):
    return f"{product['name']} ({product['unit']})"


def compatible_units(product, units):
    """Коды единиц той же величины, что и единица хранения товара (кг и г, л и мл); первой идёт единица хранения."""
    dimension = next((u["dimension"] for u in units if u["code"] == product["unit"]), None)
    codes = [u["code"] for u in units if u["dimension"] == dimension and u["code"] != product["unit"]]
    return [product["unit"]] + codes


class LineDialog(FormDialog):
    """Диалог строки накладной: товар (активные, по алфавиту), количество, единица (только совместимые с товаром), цена за единицу."""

    def __init__(self, master, title, products, units, on_submit, product_id=None, qty="", unit=None, price="", ok_text="ОК"):
        self.product_by_label = {product_label(p): p for p in products}
        self.units = units
        labels = list(self.product_by_label)
        current = next((label for label, p in self.product_by_label.items() if p["id"] == product_id), labels[0])
        codes = compatible_units(self.product_by_label[current], units)
        super().__init__(master, title, [
            ("product", "Товар:", current, False, labels), ("qty", "Количество:", qty, False),
            ("unit", "Единица:", unit if unit in codes else codes[0], False, codes), ("unit_price", "Цена за единицу, ₸:", price, False)],
            on_submit, ok_text=ok_text, hint="Единицы — только совместимые с единицей хранения товара. Итог и суммы строк рассчитывает сервер после сохранения.")
        self.entries["product"].bind("<<ComboboxSelected>>", self._product_changed)

    def _product_changed(self, _event=None):
        product = self.product_by_label[self.entries["product"].get()]
        codes = compatible_units(product, self.units)
        self.entries["unit"].config(values=codes)
        self.entries["unit"].set(codes[0])


class ReceiptEditorPanel(Panel):
    def __init__(self, master, db, on_auth_error, receipt_id=None, on_saved=None, on_close=None):
        super().__init__(master, db, on_auth_error)
        self.receipt_id = receipt_id
        self.on_saved = on_saved
        self.on_close = on_close
        self.status_code = "draft" if receipt_id is None else None   # статус накладной; None — ещё не загружена
        self.loaded = False
        self.suppliers, self.products, self.units = [], [], []
        self.product_by_label = {}
        self.lines = []             # {product_id, product, qty, unit, unit_price} + поля сервера (line_total, qty_storage, storage_unit, price_storage) или None
        self.total = None           # итог из ответа сервера; None — не рассчитан
        self.cancel_reason = ""
        self.request_id = None      # ключ повторной отправки текущей попытки создания
        self.attempt_sig = None     # содержимое формы в попытке, для которой выдан ключ
        self.unconfirmed = None     # ключ попытки с неизвестным результатом (обрыв связи)
        self.saved_sig = None
        self._build()
        self._load_initial()

    # ---------- Разметка ----------

    def _build(self):
        self.title_label = ttk.Label(self, text="Накладная", style="H1.TLabel")
        self.title_label.pack(anchor="w")
        form = ttk.Frame(self)
        form.pack(fill="x", pady=theme.GAP)
        form.columnconfigure(1, weight=1)
        self.supplier_var, self.number_var, self.date_var, self.comment_var = (tk.StringVar() for _ in range(4))
        ttk.Label(form, text="Поставщик:").grid(row=0, column=0, sticky="w", pady=3, padx=(0, 10))
        self.supplier_box = ttk.Combobox(form, textvariable=self.supplier_var, values=[], state="readonly", width=34)
        self.supplier_box.grid(row=0, column=1, sticky="w", pady=3)
        ttk.Label(form, text="Номер документа:").grid(row=1, column=0, sticky="w", pady=3, padx=(0, 10))
        self.number_entry = ttk.Entry(form, textvariable=self.number_var, width=24)
        self.number_entry.grid(row=1, column=1, sticky="w", pady=3)
        ttk.Label(form, text="Дата (ДД.ММ.ГГГГ):").grid(row=2, column=0, sticky="w", pady=3, padx=(0, 10))
        self.date_entry = ttk.Entry(form, textvariable=self.date_var, width=14)
        self.date_entry.grid(row=2, column=1, sticky="w", pady=3)
        ttk.Label(form, text="Комментарий:").grid(row=3, column=0, sticky="w", pady=3, padx=(0, 10))
        self.comment_entry = ttk.Entry(form, textvariable=self.comment_var, width=60)
        self.comment_entry.grid(row=3, column=1, sticky="ew", pady=3)
        self.reason_label = ttk.Label(form, text="", foreground=theme.DANGER)
        self.reason_label.grid(row=4, column=0, columnspan=2, sticky="w")

        frame, self.tree = theme.make_table(
            self, [("product", "Товар", 220, "w"), ("qty", "Количество", 90, "e"), ("unit", "Ед.", 60, "center"),
                   ("price", "Цена за единицу, ₸", 130, "e"), ("sum", "Сумма, ₸", 100, "e"), ("storage", "В единице хранения", 230, "w")], height=8)
        frame.pack(fill="both", expand=True)
        self.tree.bind("<<TreeviewSelect>>", lambda _e: self._update_buttons())
        self.tree.bind("<Double-1>", lambda _e: self.edit_line())
        self.total_label = ttk.Label(self, text=TOTAL_PENDING, style="Muted.TLabel")
        self.total_label.pack(anchor="w", pady=(4, 0))
        actions = ttk.Frame(self)
        actions.pack(fill="x", pady=(theme.GAP, 0))
        self.add_btn = ttk.Button(actions, text="Добавить строку", command=self.add_line)
        self.add_btn.pack(side="left")
        self.edit_btn = ttk.Button(actions, text="Изменить строку", command=self.edit_line)
        self.edit_btn.pack(side="left", padx=8)
        self.remove_btn = ttk.Button(actions, text="Удалить строку", command=self.remove_line)
        self.remove_btn.pack(side="left")
        self.close_btn = ttk.Button(actions, text="Закрыть", command=self.request_close)
        self.close_btn.pack(side="right")
        self.save_btn = ttk.Button(actions, text="Сохранить черновик", style="Primary.TButton", command=self.save)
        self.save_btn.pack(side="right", padx=8)
        self.build_status(self).pack(fill="x", pady=(8, 0))
        self._update_buttons()

    def set_busy(self, busy):
        super().set_busy(busy)
        self._update_buttons()

    def _editable(self):
        return self.loaded and self.status_code == "draft"

    def _update_buttons(self):
        editable = self._editable() and not self.busy
        selected = bool(self.tree.selection())
        self.add_btn.config(state="normal" if editable else "disabled")
        self.edit_btn.config(state="normal" if editable and selected else "disabled")
        self.remove_btn.config(state="normal" if editable and selected else "disabled")
        self.save_btn.config(state="normal" if editable else "disabled")
        self.close_btn.config(state="disabled" if self.busy else "normal")
        field_state = "normal" if self._editable() else "disabled"
        self.number_entry.config(state=field_state)
        self.date_entry.config(state=field_state)
        self.comment_entry.config(state=field_state)
        self.supplier_box.config(state="readonly" if self._editable() else "disabled")

    # ---------- Загрузка ----------

    def _load_initial(self):
        self.show_status("Загрузка...", "gray")

        def task():
            return {"suppliers": self.db.load_suppliers(), "products": self.db.load_stock_products(), "units": self.db.load_stock_units(),
                    "receipt": self.db.load_receipt(self.receipt_id) if self.receipt_id is not None else None}

        self.run(task, self._initial_loaded)

    def _initial_loaded(self, data):
        self.suppliers, self.units = data["suppliers"], data["units"]
        self.products = sorted((p for p in data["products"] if p["active"]), key=lambda p: p["name"].casefold())
        self.product_by_label = {product_label(p): p for p in self.products}
        receipt = data["receipt"]
        names = [s["name"] for s in self.suppliers if s["active"]]
        if receipt is not None and receipt["supplier"] not in names:
            names.append(receipt["supplier"])
        self.supplier_box.config(values=names)
        self.loaded = True
        if receipt is None:
            self.date_var.set(datetime.now().strftime("%d.%m.%Y"))
            self.saved_sig = self._signature()
            self._refresh()
            self.show_status("")
        else:
            self._apply_receipt(receipt)
            self.show_status("")

    def _apply_receipt(self, receipt, done_text=None):
        """Показать накладную так, как её вернул сервер (суммы и итог — серверные)."""
        self.receipt_id = receipt["id"]
        self.status_code = receipt["status"]
        self.supplier_var.set(receipt["supplier"])
        self.number_var.set(receipt["doc_number"])
        self.date_var.set(fmt_doc_date(receipt["doc_date"]))
        self.comment_var.set(receipt["comment"])
        self.cancel_reason = receipt["cancel_reason"]
        self.lines = [{k: line[k] for k in ("product_id", "product", "qty", "unit", "unit_price", "line_total", "qty_storage", "storage_unit",
                                            "price_storage")} for line in receipt["lines"]]
        self.total = receipt["total"]
        self.saved_sig = self._signature()
        self._refresh()
        if done_text:
            self.show_status(done_text, "green")

    # ---------- Отображение ----------

    def _refresh(self):
        selected = self.tree.selection()
        self.tree.delete(*self.tree.get_children())
        for i, line in enumerate(self.lines):
            has_server = line.get("line_total") is not None
            storage = (f"{fmt_decimal(line['qty_storage'])} {line['storage_unit']}, {fmt_decimal(line['price_storage'])} ₸ за {line['storage_unit']}"
                       if has_server else "—")
            self.tree.insert("", "end", iid=str(i), values=(line["product"], fmt_decimal(line["qty"]), line["unit"], fmt_decimal(line["unit_price"]),
                                                            fmt_decimal(line["line_total"]) if has_server else "—", storage))
        if selected and self.tree.exists(selected[0]):
            self.tree.selection_set(selected[0])
        status = STATUS_LABELS.get(self.status_code, "")
        number = f" №{self.receipt_id}" if self.receipt_id is not None else " (новая)"
        suffix = "" if self.status_code in (None, "draft") else f" — {status.lower()}, только чтение"
        self.title_label.config(text=f"Накладная{number}{suffix}")
        self.reason_label.config(text=f"Причина отмены: {self.cancel_reason}" if self.status_code == "cancelled" and self.cancel_reason else "")
        self.total_label.config(text=f"Итог по накладной (рассчитан сервером): {fmt_money(self.total)}" if self.total is not None else TOTAL_PENDING)
        self._update_buttons()

    def _signature(self):
        return (self.supplier_var.get(), self.number_var.get().strip(), self.date_var.get().strip(), self.comment_var.get().strip(),
                tuple((l["product_id"], l["qty"], l["unit"], l["unit_price"]) for l in self.lines))

    def _lines_changed(self):
        """Строки изменены локально: итог сервера больше не относится к тому, что на экране."""
        self.total = None
        self._refresh()

    # ---------- Строки ----------

    def add_line(self):
        self._line_dialog(None)

    def edit_line(self):
        selected = self.tree.selection()
        if selected:
            self._line_dialog(int(selected[0]))

    def remove_line(self):
        selected = self.tree.selection()
        if not selected or not self._editable() or self.busy:
            return
        del self.lines[int(selected[0])]
        self._lines_changed()

    def _line_dialog(self, index):
        if not self._editable() or self.busy:
            return
        if not self.products:
            self.show_status(NO_PRODUCTS, "red")
            return
        line = self.lines[index] if index is not None else None

        def submit(v):
            product = self.product_by_label.get(v["product"])
            if product is None:
                return "Товар не найден. Закройте окно и откройте накладную заново."
            try:
                qty, price = parse_receipt_qty(v["qty"]), parse_unit_price(v["unit_price"])
            except AppError as e:
                return str(e)
            if v["unit"] not in compatible_units(product, self.units):
                return "Единица несовместима с единицей хранения товара."
            if any(i != index and other["product_id"] == product["id"] for i, other in enumerate(self.lines)):
                return "Этот товар уже есть в накладной: один товар — одна строка."
            if index is None and len(self.lines) >= MAX_RECEIPT_LINES:
                return f"Не больше {MAX_RECEIPT_LINES} строк в накладной."
            new = {"product_id": product["id"], "product": product["name"], "qty": qty, "unit": v["unit"], "unit_price": price}
            if index is None:
                self.lines.append(new)
            else:
                self.lines[index] = new
            self._lines_changed()
            return None

        LineDialog(self, "Строка накладной", self.products, self.units, submit, product_id=line["product_id"] if line else None,
                   qty=fmt_decimal(line["qty"]) if line else "", unit=line["unit"] if line else None,
                   price=fmt_decimal(line["unit_price"]) if line else "", ok_text="Сохранить" if line else "Добавить")

    # ---------- Сохранение ----------

    def _supplier_id(self):
        name = self.supplier_var.get()
        return next((s["id"] for s in self.suppliers if s["name"] == name), None)

    def _lines_for_db(self):
        return [{"product_id": l["product_id"], "qty": l["qty"], "unit": l["unit"], "unit_price": l["unit_price"]} for l in self.lines]

    def save(self):
        if self.busy or not self._editable():
            return
        try:
            supplier_id, number, comment = check_receipt_header(self._supplier_id(), self.number_var.get(), self.comment_var.get())
            parse_doc_date(self.date_var.get())
            if not self.lines:
                raise AppError("Добавьте хотя бы одну строку.", "invalid")
        except AppError as e:
            self.show_status(str(e), "red")
            return
        args = (supplier_id, number, self.date_var.get(), comment, self._lines_for_db())
        if self.receipt_id is None:
            self._create(self._signature(), args)
        else:
            self.show_status("Сохранение черновика...", "gray")
            self.run(lambda: self.db.update_receipt_draft(self.receipt_id, *args), self._saved, self._save_failed)

    def _create(self, signature, args):
        if signature != self.attempt_sig:           # форма изменилась — это новая попытка с новым ключом
            self.request_id = None
        if self.request_id is None:
            self.request_id = uuid.uuid4()
        if self.unconfirmed is not None and self.request_id != self.unconfirmed:
            if not messagebox.askyesno(UNCONFIRMED_TITLE, UNCONFIRMED_TEXT, parent=self):
                return
            self.unconfirmed = None
        self.attempt_sig = signature
        request_id = self.request_id
        self.show_status("Сохранение черновика...", "gray")
        self.run(lambda: self.db.create_receipt(request_id, *args), lambda result: self._created(result),
                 lambda error: self._create_failed(request_id, error))

    def _create_failed(self, request_id, error):
        if error.code == "network":
            self.unconfirmed = request_id           # ответа нет: накладная могла сохраниться; повтор с тем же ключом безопасен
        elif request_id == self.unconfirmed and error.code != "auth":
            self.unconfirmed = None                 # сервер ответил отказом: накладной с этим ключом нет
        self.handle_error(error)

    def _created(self, result):
        self.receipt_id = result["receipt_id"]
        self.status_code = result["status"]
        self.request_id = self.attempt_sig = self.unconfirmed = None
        self._saved(result)

    def _save_failed(self, error):
        self.handle_error(error)
        if str(error) in (RPC_ERRORS["RECEIPT_NOT_DRAFT"][1], RPC_ERRORS["RECEIPT_CANCELLED"][1]) and not self.closed:
            self._reload_receipt()                  # накладную уже провели или отменили: показать её как есть

    def _saved(self, result):
        self.saved_sig = self._signature()          # сервер принял именно это содержимое
        if self.on_saved is not None:
            self.on_saved()
        done = (f"Накладная №{result['receipt_id']} уже была сохранена ранее (повторный запрос)." if result.get("duplicate")
                else f"Черновик накладной №{result['receipt_id']} сохранён.")
        self._reload_receipt(done)

    def _reload_receipt(self, done_text=None):
        receipt_id = self.receipt_id
        self.show_status("Загрузка итога с сервера...", "gray")
        self.run(lambda: self.db.load_receipt(receipt_id), lambda receipt: self._apply_receipt(receipt, done_text))

    # ---------- Закрытие ----------

    def is_dirty(self):
        return self._editable() and self.saved_sig is not None and self._signature() != self.saved_sig

    def request_close(self):
        """Закрыть окно: во время запроса не закрывается; несохранённые изменения требуют подтверждения."""
        if self.busy:
            self.show_status("Дождитесь завершения запроса.", "orange")
            return False
        if self.is_dirty() and not messagebox.askyesno("Закрыть без сохранения", "Изменения накладной не сохранены. Закрыть окно без сохранения?", parent=self):
            return False
        if self.on_close is not None:
            self.on_close()
        return True


class ReceiptEditor(tk.Toplevel):
    def __init__(self, master, db, on_auth_error, receipt_id=None, on_saved=None):
        super().__init__(master)
        self.title("Накладная")
        self.transient(master.winfo_toplevel())
        self.minsize(820, 560)
        self.panel = ReceiptEditorPanel(self, db, on_auth_error, receipt_id, on_saved=on_saved, on_close=self.destroy)
        self.panel.pack(fill="both", expand=True, padx=theme.PAD, pady=theme.PAD)
        self.protocol("WM_DELETE_WINDOW", self.panel.request_close)
        self.bind("<Escape>", lambda _e: self.panel.request_close())
