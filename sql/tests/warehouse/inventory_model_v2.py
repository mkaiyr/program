"""Эталонная модель склада, версия 2 (шаг 0 плана IMPLEMENTATION_PLAN_18_23.md).

ЭТО КОПИЯ С ИЗМЕНЕНИЯМИ, оригинал `inventory_model.py` в репозитории не тронут. Не подключено к приложению и не заменяет базу: это исполняемая
спецификация, которой должны подчиняться будущие SQL-функции (те же векторы — те же результаты).

Что изменено по сравнению с версией 1 (решения из OWNER_DECISIONS.md):
  * D14 — все количества и остатки хранятся с точностью 6 знаков (Q = 0.000001); расход по заказу суммируется ТОЧНО (по единицам рецепта),
    переводится в единицу продукта ОДИН раз и округляется один раз; нулевое списание движения не создаёт; `check_recipe` отклоняет строку рецепта,
    которая в единице продукта меньше 0.000001 (RECIPE_QTY_TOO_SMALL) или имеет несовместимую/неизвестную единицу.
  * D17 — инвентаризация фиксирует остаток на момент ввода факта по каждой строке (expected_at_entry); подтверждение проводит
    «факт − expected_at_entry», поэтому итог = факт + все движения после ввода. Отрицательный итог → COUNT_CONFLICT (всё или ничего).
  * Q8 — по умолчанию роль «cashier»: в отказе по нехватке и в складском статусе только название/идентификатор продукта, без количеств;
    роль «admin» видит need/have. Список недостающих — ВСЕ недостающие продукты (в порядке идентификатора), а не первый попавшийся.
  * D16 — `order_info`: deducted / warning / auto_cancelled / manual_required / voided. manual_required = заказ аннулирован,
    автовозврата не было, приготовление началось (необратимая отметка) и по заказу есть невозвращённое списание.
  * Необратимая отметка начала приготовления: `mark_cooking` (станция или принудительная выдача); отмена учитывает отметку, даже если вызывающий
    передал cooking_started=False.

Дополнения для миграций 19–22 (ветка feature/warehouse-19-22):
  * `recipe_state` / `consumption_ex`: блюдо без карты или с НЕКОРРЕКТНОЙ картой (несовместимые единицы, количество меньше 0.000001 в единице товара) ничего не списывает
    и попадает в предупреждение (no_recipe / invalid_recipe) — как `_recipe_state` в SQL;
  * `cancel_receipt`: отмена приёмки откатывает приход, если товар не израсходован (иначе RECEIPT_CANNOT_CANCEL), повтор ничего не меняет;
  * `adjust`: явная корректировка остатка с причиной (не ниже нуля, повтор по ключу ничего не меняет);
  * `advance`: смена статуса станции (preparing/ready) ставит отметку приготовления и НЕ меняет склад (проверка отсутствия повторного списания).
Известное отличие от SQL: SQL требует причину не короче 3 знаков, модель — непустую (исходные векторы содержат причины «ок», генератор SQL-тестов дополняет такие причины).
"""

from decimal import ROUND_HALF_UP, Decimal

Q = Decimal("0.000001")
MIN_QTY = Q
# единица -> (измерение, коэффициент к базовой единице: г, мл, шт)
UNITS = {"кг": ("mass", Decimal(1000)), "г": ("mass", Decimal(1)), "л": ("volume", Decimal(1000)), "мл": ("volume", Decimal(1)), "шт": ("count", Decimal(1)), "шт.": ("count", Decimal(1))}
ROLES = ("cashier", "admin")


class StockError(Exception):
    def __init__(self, code, message="", data=None):
        super().__init__(message or code)
        self.code, self.data = code, data or {}


def dec(v):
    return Decimal(str(v)).quantize(Q, rounding=ROUND_HALF_UP)


def _factor(from_unit, to_unit):
    if from_unit not in UNITS or to_unit not in UNITS:
        raise StockError("UNKNOWN_UNIT", f"{from_unit}→{to_unit}")
    (d1, k1), (d2, k2) = UNITS[from_unit], UNITS[to_unit]
    if d1 != d2:
        raise StockError("UNIT_MISMATCH", f"{from_unit}→{to_unit}")
    return k1 / k2


def convert(qty, from_unit, to_unit):
    """Количество из одной единицы в другую той же величины; результат округлён до 6 знаков. Разные величины (кг→шт) — ошибка."""
    return dec(Decimal(str(qty)) * _factor(from_unit, to_unit))


def recipe_state(recipe, products):
    """Как _recipe_state в SQL: 'none' (нет карты), 'invalid' (нет товара, несовместимые единицы или количество в единице товара меньше 0.000001), 'ok'."""
    if not recipe:
        return "none"
    for line in recipe:
        p = products.get(line["product_id"])
        if p is None:
            return "invalid"
        try:
            factor = _factor(line["unit"], p["unit"])
        except StockError:
            return "invalid"
        if dec(Decimal(str(line["qty"])) * factor) < MIN_QTY:
            return "invalid"
    return "ok"


def consumption(order_items, recipes, products):
    """Совместимая обёртка: (расход, блюда без карты). Блюда с некорректной картой пропускаются (см. consumption_ex)."""
    need, missing, _invalid = consumption_ex(order_items, recipes, products)
    return need, missing


def consumption_ex(order_items, recipes, products):
    """Расход продуктов по заказу. Возвращает (расход {product_id: Decimal в единице продукта}, блюда без карты).
    D14: суммируем количества точно по единицам рецепта, переводим в единицу продукта один раз и округляем один раз; нулевой расход пропускается."""
    exact, missing, invalid = {}, [], []
    for it in order_items:
        recipe = recipes.get(it["dish_id"]) or []
        state = recipe_state(recipe, products)
        if state == "none":
            if it["dish_id"] not in missing:
                missing.append(it["dish_id"])
            continue
        if state == "invalid":
            if it["dish_id"] not in invalid:
                invalid.append(it["dish_id"])
            continue
        for line in recipe:
            by_unit = exact.setdefault(line["product_id"], {})
            by_unit[line["unit"]] = by_unit.get(line["unit"], Decimal(0)) + Decimal(str(line["qty"])) * int(it["qty"])
    need = {}
    for pid, by_unit in exact.items():
        total = sum((q * _factor(u, products[pid]["unit"]) for u, q in by_unit.items()), Decimal(0))
        value = dec(total)
        if value != 0:
            need[pid] = value
    return need, missing, invalid


def check_recipe(lines, products):
    """Проверка строк технологической карты при вводе (admin_set_recipe): продукт существует, единицы совместимы, количество положительно и не меньше
    0.000001 в единице продукта. Возвращает расход на одну порцию {product_id: Decimal}."""
    seen, per_portion = set(), {}
    for ln in lines:
        pid = ln["product_id"]
        if pid not in products:
            raise StockError("UNKNOWN_PRODUCT", str(pid))
        if pid in seen:
            raise StockError("INVALID_LINE", f"продукт {pid} указан дважды")
        seen.add(pid)
        qty = Decimal(str(ln["qty"]))
        if qty <= 0:
            raise StockError("INVALID_LINE")
        in_product_unit = dec(qty * _factor(ln["unit"], products[pid]["unit"]))
        if in_product_unit < MIN_QTY:
            raise StockError("RECIPE_QTY_TOO_SMALL", data={"product_id": pid})
        per_portion[pid] = in_product_unit
    return per_portion


class Warehouse:
    """Остатки + журнал движений + учёт операций. Остаток равен начальному плюс сумме движений; отрицательным не бывает; повтор с тем же ключом ничего не меняет."""

    def __init__(self, products):
        self.products = {k: dict(v) for k, v in products.items()}
        self.stock = {k: dec(v.get("stock", 0)) for k, v in products.items()}
        self.ledger = []                       # {product_id, delta, kind, ref}
        self.done = {}                         # (kind, ref) -> (отпечаток содержимого, результат): защита от повторов (в базе — уникальные ключи + op_hash/request_hash)
        self.orders = {}                       # order_id -> {voided, cooking_started, warning, auto_cancelled}
        self.counts = {}                       # count_id -> {status, lines{pid: {actual, reason, expected_at_entry}}, result}
        self.receipts = {}                     # receipt_id -> {status, lines[(pid, qty в единице товара)]}

    # ---------- общее ----------
    def _replay(self, key, fingerprint):
        """D8: тот же ключ и то же содержимое — повтор (результат прежний, duplicate = True); тот же ключ с другим содержимым — IDEMPOTENCY_KEY_REUSED; ключа нет — None."""
        if key not in self.done:
            return None
        old_fp, old_res = self.done[key]
        if old_fp != fingerprint:
            raise StockError("IDEMPOTENCY_KEY_REUSED", data={"key": key})
        return {**old_res, "duplicate": True}

    def _post(self, product_id, delta, kind, ref):
        delta = dec(delta)
        if delta == 0:
            return                              # нулевых движений в журнале нет
        if self.stock[product_id] + delta < 0:
            raise StockError("INSUFFICIENT_STOCK", data={"short": [self._short(product_id, -delta, "admin")]})
        self.stock[product_id] = dec(self.stock[product_id] + delta)
        self.ledger.append({"product_id": product_id, "delta": delta, "kind": kind, "ref": ref})

    def _short(self, pid, need, role):
        """Запись о недостающем продукте. Кассир (Q8) — только название; администратор — ещё и сколько нужно и есть."""
        if role not in ROLES:
            raise ValueError(f"неизвестная роль: {role}")
        entry = {"product_id": pid, "name": self.products[pid].get("name", pid)}
        if role == "admin":
            entry.update(need=dec(need), have=self.stock[pid])
        return entry

    def _order(self, order_id):
        return self.orders.setdefault(order_id, {"voided": False, "cooking_started": False, "warning": None, "auto_cancelled": False})

    def verify(self):
        """Журнал сходится с остатками; отрицательных остатков и нулевых движений нет; все числа — не более 6 знаков."""
        for pid, qty in self.stock.items():
            total = dec(sum((m["delta"] for m in self.ledger if m["product_id"] == pid), Decimal(0)) + dec(self.products[pid].get("stock", 0)))
            if total != qty or qty < 0:
                return False
        return all(m["delta"] != 0 and m["delta"] == dec(m["delta"]) for m in self.ledger)

    # ---------- продажа ----------
    def sell(self, order_id, order_items, recipes, role="cashier"):
        """Списание по продаже. Всё или ничего: при нехватке любого продукта не меняется ничего, в отказе перечислены ВСЕ недостающие. Повтор — без изменений."""
        key = ("sale", order_id)
        if key in self.done:
            return {**self.done[key], "duplicate": True}
        need, missing, invalid = consumption_ex(order_items, recipes, self.products)
        short = [self._short(p, n, role) for p, n in sorted(need.items()) if self.stock[p] < n]
        if short:
            raise StockError("INSUFFICIENT_STOCK", "не хватает продуктов", {"short": short})
        for p, n in sorted(need.items()):
            self._post(p, -n, "sale", order_id)
        order = self._order(order_id)
        warning = {}
        if missing:
            warning["no_recipe"] = list(missing)
        if invalid:
            warning["invalid_recipe"] = list(invalid)
        order["warning"] = warning or None
        res = {"duplicate": False, "deducted": dict(need), "missing_recipe": missing, "invalid_recipe": invalid}
        self.done[key] = res
        return res

    def dish_status(self, dish_id, recipes, qty=1, role="cashier"):
        """Складской статус блюда для кассы: 'ok', 'insufficient' (продажа будет заблокирована), 'no_recipe' (карты нет: наличие НЕ подтверждено)."""
        state = recipe_state(recipes.get(dish_id) or [], self.products)
        if state == "none":
            return {"status": "no_recipe", "short": []}
        if state == "invalid":
            return {"status": "invalid_recipe", "short": []}
        need, _, _ = consumption_ex([{"dish_id": dish_id, "qty": qty}], recipes, self.products)
        short = [self._short(p, n, role) for p, n in sorted(need.items()) if self.stock[p] < n]
        return {"status": "insufficient" if short else "ok", "short": short}

    # ---------- приготовление, отмена, возврат, потери ----------
    def mark_cooking(self, order_id, via="station"):
        """Необратимая отметка «приготовление началось»: первый переход любой станции в preparing/ready (в том числе принудительная выдача). Сбросить нельзя."""
        if via not in ("station", "force_ready"):
            raise ValueError(via)
        order = self._order(order_id)
        first = not order["cooking_started"]
        order["cooking_started"] = True
        return {"cooking_started": True, "first": first}

    def advance(self, order_id, to):
        """Смена статуса станции (preparing / ready): ставит необратимую отметку приготовления и НЕ меняет склад — повторного списания нет."""
        if to not in ("preparing", "ready"):
            raise ValueError(to)
        self.mark_cooking(order_id, "station")
        return {"stock_changed": False}

    def _net_sold(self, order_id):
        """Сколько каждого продукта заказ списал и ещё не вернул (продажа минус любые возвраты по нему)."""
        net = {}
        for m in self.ledger:
            if m["ref"] == order_id and m["kind"] in ("sale", "cancel", "return"):
                net[m["product_id"]] = net.get(m["product_id"], Decimal(0)) - m["delta"]
        return {pid: dec(v) for pid, v in net.items() if v > 0}

    def cancel_order(self, order_id, cooking_started=None):
        """Аннулирование заказа. Если приготовление не начиналось — автоматический возврат всего списанного (один раз). Иначе склад НЕ меняется:
        нужны return_selected / write_off. Отметка начала необратима: если она уже стоит, возврата нет, что бы ни передал вызывающий."""
        key = ("cancel", order_id)
        if key in self.done:
            return {**self.done[key], "duplicate": True}
        order = self._order(order_id)
        if cooking_started:
            order["cooking_started"] = True
        started = order["cooking_started"]
        order["voided"] = True
        if started:
            res = {"duplicate": False, "restored": {}, "manual_required": bool(self._net_sold(order_id))}
        else:
            restored = self._net_sold(order_id)
            for pid, qty in restored.items():
                self._post(pid, qty, "cancel", order_id)
            order["auto_cancelled"] = True
            res = {"duplicate": False, "restored": restored, "manual_required": False}
        self.done[key] = res
        return res

    def order_info(self, order_id):
        """Для кассы (order_stock_info): что склад сделал по заказу и нужна ли ручная операция."""
        order = self._order(order_id)
        return {"deducted": ("sale", order_id) in self.done, "warning": order["warning"], "auto_cancelled": order["auto_cancelled"],
                "voided": order["voided"],
                "manual_required": order["voided"] and not order["auto_cancelled"] and order["cooking_started"] and bool(self._net_sold(order_id))}

    def return_selected(self, order_id, ref, lines, reason):
        """Возврат пригодных продуктов: причина обязательна, количество по продукту не больше списанного и ещё не возвращённого; повтор с тем же ref не меняет."""
        key = ("return", ref)
        if not str(reason).strip():
            raise StockError("REASON_REQUIRED")
        for ln in lines:
            if dec(ln["qty"]) <= 0:
                raise StockError("INVALID_LINE")
        agg = {}
        for ln in lines:
            agg[ln["product_id"]] = agg.get(ln["product_id"], Decimal(0)) + dec(ln["qty"])
        fp = (order_id, str(reason).strip(), tuple(sorted(agg.items())))
        again = self._replay(key, fp)
        if again is not None:
            return again
        left = self._net_sold(order_id)
        for ln in lines:
            q = dec(ln["qty"])
            if q <= 0:
                raise StockError("INVALID_LINE")
            if q > left.get(ln["product_id"], Decimal(0)):
                raise StockError("RETURN_EXCEEDS", data={"product_id": ln["product_id"], "left": left.get(ln["product_id"], Decimal(0))})
            left[ln["product_id"]] -= q
        restored = {}
        for ln in lines:
            self._post(ln["product_id"], dec(ln["qty"]), "return", order_id)
            restored[ln["product_id"]] = restored.get(ln["product_id"], Decimal(0)) + dec(ln["qty"])
        res = {"duplicate": False, "restored": {k: dec(v) for k, v in restored.items()}}
        self.done[key] = (fp, res)
        return res

    def write_off(self, ref, product_id, qty, reason):
        """Списание потерь (функция администратора, количества в отказе показываются): причина обязательна, больше остатка нельзя, повтор по ref не меняет."""
        key = ("loss", ref)
        if not str(reason).strip():
            raise StockError("REASON_REQUIRED")
        q = dec(qty)
        if q <= 0:
            raise StockError("INVALID_LINE")
        fp = (product_id, q, str(reason).strip())
        again = self._replay(key, fp)
        if again is not None:
            return again
        if q > self.stock[product_id]:
            raise StockError("INSUFFICIENT_STOCK", data={"short": [self._short(product_id, q, "admin")]})
        self._post(product_id, -q, "loss", ref)
        res = {"duplicate": False, "written_off": q}
        self.done[key] = (fp, res)
        return res

    # ---------- поступления ----------
    def confirm_receipt(self, receipt_id, lines):
        """Подтверждение поступления: остаток растёт на количество (в единице продукта); повтор не меняет остаток."""
        key = ("receipt", receipt_id)
        total = Decimal(0)
        for ln in lines:
            if Decimal(str(ln["qty"])) <= 0 or Decimal(str(ln["unit_price"])) < 0:
                raise StockError("INVALID_LINE")
        fp = tuple(sorted((ln["product_id"], Decimal(str(ln["qty"])).normalize(), ln["unit"], Decimal(str(ln["unit_price"])).normalize()) for ln in lines))
        again = self._replay(key, fp)
        if again is not None:
            return again
        stored = []
        for ln in lines:
            qty = convert(ln["qty"], ln["unit"], self.products[ln["product_id"]]["unit"])
            self._post(ln["product_id"], qty, "receipt", receipt_id)
            stored.append((ln["product_id"], qty))
            total += Decimal(str(ln["qty"])) * Decimal(str(ln["unit_price"]))
        res = {"duplicate": False, "total": total.quantize(Decimal("0.01"), rounding=ROUND_HALF_UP)}
        self.done[key] = (fp, res)
        self.receipts[receipt_id] = {"status": "confirmed", "lines": stored}
        return res

    def cancel_receipt(self, receipt_id, reason):
        """Отмена подтверждённого поступления: возможна, пока товар не израсходован (иначе RECEIPT_CANNOT_CANCEL — расхождения исправляются списанием или инвентаризацией); повтор не меняет."""
        rec = self.receipts.get(receipt_id)
        if rec is None:
            raise StockError("RECEIPT_NOT_FOUND")
        if rec["status"] == "cancelled":
            return {"duplicate": True, "status": "cancelled"}
        if not str(reason).strip():
            raise StockError("REASON_REQUIRED")
        short = [self._short(pid, qty, "cashier") for pid, qty in sorted(rec["lines"]) if self.stock[pid] < qty]
        if short:
            raise StockError("RECEIPT_CANNOT_CANCEL", data={"short": short})
        for pid, qty in sorted(rec["lines"]):
            self._post(pid, -qty, "receipt_cancel", receipt_id)
        rec["status"] = "cancelled"
        return {"duplicate": False, "status": "cancelled"}

    def adjust(self, op_key, product_id, delta, reason):
        """Явная корректировка остатка (в том числе исправление после подтверждённой инвентаризации): причина обязательна, остаток не ниже нуля, повтор по ключу не меняет."""
        key = ("adjust", op_key)
        if not str(reason).strip():
            raise StockError("REASON_REQUIRED")
        d = dec(delta)
        if d == 0:
            raise StockError("INVALID_LINE")
        fp = (product_id, d, str(reason).strip())
        again = self._replay(key, fp)
        if again is not None:
            return {"duplicate": True}
        if self.stock[product_id] + d < 0:
            raise StockError("INSUFFICIENT_STOCK", data={"short": [self._short(product_id, -d, "admin")]})
        self._post(product_id, d, "adjust", op_key)
        res = {"duplicate": False, "delta": d}
        self.done[key] = (fp, res)
        return res

    # ---------- инвентаризация (D17) ----------
    def count_open(self, count_id):
        if count_id in self.counts:
            return {"count_id": count_id, "duplicate": True}
        self.counts[count_id] = {"status": "draft", "lines": {}, "result": None}
        return {"count_id": count_id, "duplicate": False}

    def count_set(self, count_id, product_id, actual, reason=None):
        """Ввод факта по продукту: запоминается остаток на момент ввода (expected_at_entry). Повторный ввод обновляет его."""
        doc = self.counts.get(count_id)
        if doc is None:
            raise StockError("COUNT_NOT_FOUND")
        if doc["status"] != "draft":
            raise StockError("COUNT_CLOSED")
        if Decimal(str(actual)) < 0:
            raise StockError("NEGATIVE_ACTUAL")
        if product_id not in self.products:
            raise StockError("PRODUCT_NOT_FOUND")
        doc["lines"][product_id] = {"actual": dec(actual), "reason": (reason or "").strip(), "expected_at_entry": self.stock[product_id]}
        return {"count_id": count_id, "product_id": product_id}

    def count_confirm(self, count_id):
        """Подтверждение: проводится «факт − остаток на момент ввода», поэтому продажи и поступления после ввода сохраняются. Расхождение без причины —
        REASON_REQUIRED; итог ниже нуля — COUNT_CONFLICT; при любой ошибке ничего не проведено (документ остаётся черновиком). Повтор не меняет."""
        doc = self.counts.get(count_id)
        if doc is None:
            raise StockError("COUNT_NOT_FOUND")
        if doc["status"] == "confirmed":
            return {**doc["result"], "duplicate": True}
        lines = sorted(doc["lines"].items())
        for pid, ln in lines:
            if ln["actual"] != ln["expected_at_entry"] and not ln["reason"]:
                raise StockError("REASON_REQUIRED", data={"product_id": pid})
        for pid, ln in lines:
            if self.stock[pid] + (ln["actual"] - ln["expected_at_entry"]) < 0:
                raise StockError("COUNT_CONFLICT", data={"product_id": pid})
        diffs, adjusted = {}, 0
        for pid, ln in lines:
            delta = ln["actual"] - ln["expected_at_entry"]
            if delta != 0:
                self._post(pid, delta, "count", count_id)
                adjusted += 1
            diffs[pid] = delta
        doc["status"], doc["result"] = "confirmed", {"duplicate": False, "diffs": diffs, "adjusted": adjusted}
        return dict(doc["result"])

    def confirm_count(self, count_id, lines):
        """Совместимость с векторами версии 1: открыть документ, ввести все строки и сразу подтвердить (между вводом и подтверждением движений нет)."""
        existing = self.counts.get(count_id)
        if existing is not None and existing["status"] == "confirmed":
            return {**existing["result"], "duplicate": True}
        for ln in lines:
            if Decimal(str(ln["actual"])) < 0:
                raise StockError("NEGATIVE_ACTUAL")
        created = existing is None
        self.count_open(count_id)
        try:
            for ln in lines:
                self.count_set(count_id, ln["product_id"], ln["actual"], ln.get("reason"))
            return self.count_confirm(count_id)
        except StockError:
            if created:
                del self.counts[count_id]       # неудачный разовый вызов не оставляет черновика
            raise
