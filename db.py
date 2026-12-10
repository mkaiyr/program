"""Работа с Supabase: подключение, вход сотрудника, меню и заказы."""

import logging
import re
import threading
from datetime import datetime, timedelta
from decimal import Decimal

import httpx
from supabase import AuthApiError, AuthError, PostgrestAPIError, create_client

ALLOWED_ROLES = ("cashier", "admin", "kitchen", "bar")
CENT = Decimal("0.01")
MAX_PRICE = Decimal("99999999.99")  # предел numeric(10, 2)
PRICE_RE = re.compile(r"\d+([.,]\d{1,2})?")
EMPLOYEE_CODE_RE = re.compile(r"[0-9]{4,6}")  # совпадает с profiles_employee_code_format
MENU_CODE_RE = re.compile(r"[0-9]{1,8}")      # совпадает с menu_items_code_check (1..99999999)
BAD_LOGIN = "Неверный код сотрудника или пароль."
NO_NETWORK = "Нет связи с сервером. Проверьте интернет."
SIGN_OUT_WAIT = 15  # с: сколько новый вход ждёт отзыва прежней сессии на сервере (таймауты HTTP — 5 с)

# Статусы заказа и допустимые переходы (совпадают с sql/05_kitchen_status.sql)
ORDER_STATUSES = {"accepted": "Принят", "preparing": "Готовится", "ready": "Готов", "completed": "Выдан"}
NEXT_STATUS = {"accepted": "preparing", "preparing": "ready", "ready": "completed"}
# Какие переходы показывать каждой роли (окончательно права проверяет сервер).
# Кухня и бар двигают только свою часть заказа (set_station_status, sql/08_bar_stations.sql);
# общий статус «Готовится»/«Готов» сервер вычисляет из станций, поэтому set_order_status
# допускает только выдачу (ready -> completed). Администратор может явно отметить заказ
# готовым целиком — force_order_ready, отдельной кнопкой с подтверждением.
STATION_TRANSITIONS = {"accepted": "preparing", "preparing": "ready"}
ROLE_TRANSITIONS = {
    "admin": {"ready": "completed"},
    "kitchen": STATION_TRANSITIONS,
    "bar": STATION_TRANSITIONS,
    "cashier": {"ready": "completed"},
}
STATIONS = {"kitchen": "Кухня", "bar": "Бар"}
STATION_ORDERS_RPC = {"kitchen": "kitchen_orders", "bar": "bar_orders"}
# Состояния позиции меню (sql/09_station_menu.sql, функция _menu_item_status)
MENU_STATUSES = {"on_sale": "В продаже", "out_of_stock": "Нет в наличии",
                 "pending": "Ждёт решения", "rejected": "Отклонена"}
MAX_REJECT_REASON = 200  # совпадает с проверкой в admin_reject_menu_item
ORDERS_LIMIT = 100  # сколько последних заказов показывать

# Ошибки серверной функции create_order (поле message) -> (код для UI, текст)
RPC_ERRORS = {
    "MENU_CHANGED": ("menu_changed", "Меню изменилось: {details}. Меню обновлено, проверьте заказ."),
    "NOT_AUTHENTICATED": ("auth", "Сессия истекла. Войдите снова."),
    # Вызывают и касса, и кухня с баром: учётную запись деактивировали или сменили роль
    "NOT_ALLOWED": ("auth", "У этой учётной записи больше нет доступа к этому действию. Войдите снова."),
    "INVALID_REQUEST": ("invalid", "Некорректный запрос."),
    "INVALID_ITEMS": ("invalid", "Некорректный состав заказа."),
    "DUPLICATE_ITEM": ("invalid", "Позиция повторяется в заказе."),
    "REQUEST_ID_CONFLICT": ("invalid", "Конфликт идентификатора запроса. Попробуйте ещё раз."),
    # Функции управления меню (sql/02_admin_menu.sql)
    "ADMIN_REQUIRED": ("forbidden", "Это действие доступно только администратору."),
    "INVALID_NAME": ("invalid", "Название должно содержать от 1 до 100 символов."),
    "INVALID_CATEGORY": ("invalid", "Категория должна содержать от 1 до 50 символов."),
    "INVALID_PRICE": ("invalid", "Цена должна быть больше нуля, не более двух знаков после запятой."),
    "NAME_TAKEN": ("invalid", "Позиция с таким названием уже есть в меню."),
    "NOT_FOUND": ("invalid", "Позиция или категория не найдена. Обновите список."),
    # Коды позиций меню (sql/07_menu_codes.sql)
    "CODE_TAKEN": ("invalid", "Этот код уже занят другой позицией. Укажите другой или оставьте поле пустым."),
    "INVALID_CODE": ("invalid", "Код — целое число от 1 до 99999999."),
    "CODE_IMMUTABLE": ("invalid", "Код позиции изменить нельзя."),
    # Статусы заказов (sql/04_order_status.sql)
    "INVALID_STATUS": ("invalid", "Недопустимый статус заказа."),
    "ORDER_NOT_FOUND": ("order_changed", "Заказ не найден или недоступен. Список обновлён."),
    "INVALID_TRANSITION": ("order_changed", "Статус заказа уже изменён. Список обновлён."),
    "TRANSITION_NOT_ALLOWED": ("forbidden", "Этот переход статуса недоступен для вашей роли."),
    # Станции (sql/08_bar_stations.sql)
    "STATION_NOT_ALLOWED": ("forbidden", "Эта часть заказа готовится на другой станции."),
    "INVALID_STATION": ("invalid", "Неизвестная станция приготовления."),
    # Меню станций и решения администратора (sql/09_station_menu.sql)
    "ITEM_REJECTED": ("invalid", "Позиция отклонена администратором — изменить её нельзя. Обновите список."),
    "NOT_APPROVED": ("invalid", "Позиция ещё ждёт решения администратора. Обновите список."),
    "ALREADY_APPROVED": ("invalid", "Решение по позиции уже принято. Обновите список."),
    # Удаление заказов (sql/10_order_deletion.sql)
    "ORDER_NOT_COMPLETED": ("order_changed", "Удалить можно только выданный заказ. Список обновлён."),
    "ORDER_NOT_DELETED": ("order_changed", "Навсегда можно удалить только заказ из «Удалённых заказов». "
                                           "Список обновлён."),
    "PURGE_FAILED": (None, "Заказ не удалён: сервер отменил операцию, данные не изменены. Попробуйте ещё раз."),
    # Надбавка и аннулирование (sql/11_service_charge_void.sql)
    "TOTAL_MISMATCH": ("invalid", "Итоговая сумма на сервере отличается от показанной ({details}). "
                                  "Заказ не сохранён — обновите меню и проверьте заказ."),
    "INVALID_REASON": ("invalid", "Причина аннулирования — от 3 до 200 символов."),
    # Кассовые смены (sql/12_cash_shifts.sql)
    "SHIFT_ALREADY_OPEN": ("invalid", "Смена уже открыта."),
    "NO_OPEN_SHIFT": ("invalid", "Нет открытой смены. Откройте смену."),
    "INVALID_AMOUNT": ("invalid", "Сумма — число не меньше нуля, не более двух знаков после запятой."),
    "INVALID_KIND": ("invalid", "Неизвестный вид операции."),
    "INVALID_NOTE": ("invalid", "Комментарий — не длиннее 200 символов."),
    "INSUFFICIENT_CASH": ("invalid", "В кассе недостаточно наличных для изъятия (ожидается {details} ₸)."),
    # Сотрудники (sql/13_staff_management.sql)
    "INVALID_ROLE": ("invalid", "Неизвестная роль."),
    "INVALID_EMPLOYEE_CODE": ("invalid", "Код сотрудника — от 4 до 6 цифр."),
    "EMPLOYEE_CODE_TAKEN": ("invalid", "Этот код сотрудника уже занят."),
    "WEAK_PASSWORD": ("invalid", "Пароль — от 8 до 72 символов."),
    "STAFF_NOT_FOUND": ("invalid", "Сотрудник не найден. Обновите список."),
    "SELF_LOCKOUT": ("invalid", "Нельзя отключить или понизить собственную учётную запись."),
    "LAST_ADMIN": ("invalid", "Нельзя оставить систему без активного администратора."),
    # Архив блюд (sql/15_menu_item_archive.sql); NOT_FOUND, NOT_APPROVED, ITEM_REJECTED, ADMIN_REQUIRED — выше
    "NOT_ARCHIVED": ("invalid", "Удалить навсегда можно только блюдо из архива. Обновите список."),
    # Справочник категорий (sql/16_menu_categories.sql); CATEGORY_NOT_EMPTY разбирает _api_error (в details — счётчики)
    "CATEGORY_EXISTS": ("invalid", "Категория с таким названием уже есть."),
    # Тот же message выдают категории меню (16) и категории склада (19), поэтому текст нейтральный
    "CATEGORY_NOT_FOUND": ("invalid", "Категория не найдена. Обновите список."),
    # Отчёты (sql/14_reports_categories.sql)
    "INVALID_PERIOD": ("invalid", "Некорректный период (не больше 366 дней)."),
    # Склад (sql/19_stock_core.sql, 20_stock_receipts.sql, 21_recipes_and_sales.sql). Тексты без SQLSTATE и внутренних кодов;
    # ORDER_NOT_FOUND, ADMIN_REQUIRED, NOT_ALLOWED, NOT_AUTHENTICATED описаны выше. Коды инвентаризации (миграция 22) — вместе с её вкладкой.
    # INSUFFICIENT_STOCK — единый текст; если сервер передал названия недостающих товаров (details), _api_error дописывает «Не хватает: ….»;
    # при отказе оформления заказа create_order добавляет «Заказ не сохранён.»
    "INSUFFICIENT_STOCK": ("stock", "Операция не выполнена: недостаточно продуктов на складе."),
    "ORDER_NOT_SELLABLE": ("order_changed", "Операция недоступна для этого заказа. Обновите список."),
    "ORDER_ITEMS_LOCKED": ("order_changed", "Операция недоступна для этого заказа. Обновите список."),
    "WEB_ORDER_NOT_ACCEPTED": ("order_changed", "Операция недоступна для этого заказа. Обновите список."),
    "ORDER_SOURCE_IMMUTABLE": ("order_changed", "Операция недоступна для этого заказа. Обновите список."),
    "COOKING_MARK_IMMUTABLE": ("order_changed", "Операция недоступна для этого заказа. Обновите список."),
    "PRODUCT_NOT_FOUND": ("invalid", "Товар не найден. Обновите список."),
    "SUPPLIER_NOT_FOUND": ("invalid", "Поставщик не найден. Обновите список."),
    "CONTACT_NOT_FOUND": ("invalid", "Контакт не найден. Обновите список."),
    "RECEIPT_NOT_FOUND": ("invalid", "Накладная не найдена. Обновите список."),
    "ITEM_NOT_FOUND": ("invalid", "Блюдо не найдено. Обновите список."),
    "INGREDIENT_NOT_FOUND": ("invalid", "Ингредиент каталога не найден. Обновите список."),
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
    "UNIT_LOCKED": ("invalid", "Единицу товара нельзя менять: есть движения, рецепты, черновики, цена или минимальный остаток."),
    "UNIT_IN_USE": ("invalid", "Единицу товара нельзя менять: есть движения, рецепты, черновики, цена или минимальный остаток."),
    "RECEIPT_NOT_DRAFT": ("invalid", "Накладная уже проведена или отменена — изменить её нельзя."),
    "RECEIPT_IS_FROZEN": ("invalid", "Накладная уже проведена или отменена — изменить её нельзя."),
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

# Ошибки PostgreSQL без своего кода в message (например, нарушение ограничения таблицы).
# Текст сервера сотруднику не показывается: в нём имена таблиц и ограничений.
PG_ERRORS = {
    "23514": ("invalid", "Изменение противоречит правилам базы данных. Обновите список и попробуйте снова."),
    "42501": ("forbidden", "Недостаточно прав для этого действия."),
    "22P02": ("invalid", "Некорректные данные в запросе."),
    "57014": (None, "Сервер не успел ответить. Попробуйте ещё раз."),
}
UNEXPECTED_ERROR = "Непредвиденная ошибка. Попробуйте ещё раз; если повторится — обратитесь к администратору."

ORDER_NOT_SAVED = "Заказ не сохранён."  # добавляется к отказу по нехватке продуктов при оформлении заказа

log = logging.getLogger(__name__)


class AppError(Exception):
    """Ошибка с текстом, который можно показать пользователю."""

    def __init__(self, message, code=None):
        super().__init__(message)
        self.code = code  # "network", "auth", "forbidden", "menu_changed", "invalid" или None


def to_money(value):
    """Число из JSON -> Decimal с двумя знаками (без ошибок float)."""
    return Decimal(str(value)).quantize(CENT)


def parse_price(text):
    """Цена из поля ввода -> Decimal. Допускает запятую и пробелы между разрядами."""
    text = text.replace(" ", "").replace("\u00a0", "").strip()
    if not text:
        raise AppError("Введите цену.", "invalid")
    if not PRICE_RE.fullmatch(text):
        raise AppError("Цена — положительное число, не более двух знаков после запятой. "
                       "Пример: 450 или 450.50", "invalid")
    price = Decimal(text.replace(",", "."))
    if price <= 0:
        raise AppError("Цена должна быть больше нуля.", "invalid")
    if price > MAX_PRICE:
        raise AppError("Слишком большая цена.", "invalid")
    return price.quantize(CENT)


def parse_amount(text, allow_zero=False):
    """Денежная сумма кассы из поля ввода (наличные): >= 0, до двух знаков, пробелы и запятая допустимы."""
    text = (text or "").replace(" ", "").replace("\u00a0", "").strip()
    if not text:
        raise AppError("Введите сумму.", "invalid")
    if not PRICE_RE.fullmatch(text):
        raise AppError("Сумма — число, не более двух знаков после запятой. Пример: 20000 или 150.50", "invalid")
    amount = Decimal(text.replace(",", "."))
    if amount == 0 and not allow_zero:
        raise AppError("Сумма должна быть больше нуля.", "invalid")
    if amount > Decimal("9999999999.99"):
        raise AppError("Слишком большая сумма.", "invalid")
    return amount.quantize(CENT)


def check_staff(full_name, role, code):
    """Поля сотрудника: (имя, роль, код) после проверки."""
    full_name, code = (full_name or "").strip(), (code or "").strip()
    if not full_name:
        raise AppError("Введите имя сотрудника.", "invalid")
    if len(full_name) > 100:
        raise AppError("Имя не длиннее 100 символов.", "invalid")
    if role not in ALLOWED_ROLES:
        raise AppError("Выберите роль.", "invalid")
    if not EMPLOYEE_CODE_RE.fullmatch(code):
        raise AppError("Код сотрудника — от 4 до 6 цифр.", "invalid")
    return full_name, role, code


def check_password(password):
    if not password or len(password) < 8:
        raise AppError("Пароль — не менее 8 символов.", "invalid")
    if len(password) > 72:
        raise AppError("Пароль — не более 72 символов.", "invalid")


def check_menu_item(name, category, price_text):
    """Проверка полей позиции меню. Возвращает (name, category, price: Decimal)."""
    name, category = name.strip(), category.strip()
    if not name:
        raise AppError("Введите название.", "invalid")
    if len(name) > 100:
        raise AppError("Название не длиннее 100 символов.", "invalid")
    if not category:
        raise AppError("Введите категорию.", "invalid")
    if len(category) > 50:
        raise AppError("Категория не длиннее 50 символов.", "invalid")
    return name, category, parse_price(price_text)


def to_local_time(value, fmt="%d.%m.%Y %H:%M"):
    """Время из Supabase (ISO, UTC) -> строка в местном времени."""
    try:
        return datetime.fromisoformat(value).astimezone().strftime(fmt)
    except (TypeError, ValueError):
        return str(value or "")


def parse_menu_code(text):
    """Код позиции из поля ввода: None — назначить автоматически."""
    text = text.strip()
    if not text:
        return None
    if not MENU_CODE_RE.fullmatch(text) or int(text) == 0:
        raise AppError("Код — целое число от 1 до 99999999 (или оставьте поле пустым).", "invalid")
    return int(text)


def _check_station(station):
    if station not in STATIONS:
        raise AppError("Неизвестная станция приготовления.", "invalid")
    return station


def menu_status(item):
    """Состояние позиции. До миграции 09 сервер его не присылает — тогда по наличию."""
    status = item.get("status")
    if status in MENU_STATUSES:
        return status
    return "on_sale" if item.get("is_available") else "out_of_stock"


def _check_menu_rows(rows):
    """Позиции меню из ответа сервера: экраны берут эти поля без проверок."""
    if not isinstance(rows, list) or not all(
            isinstance(row, dict) and type(row.get("id")) is int and isinstance(row.get("name"), str)
            and isinstance(row.get("category"), str) and isinstance(row.get("is_available"), bool)
            and row.get("status", "on_sale") in MENU_STATUSES
            and (row.get("archived_at") is None or isinstance(row.get("archived_at"), str))
            for row in rows):
        raise AppError("Сервер вернул неожиданный ответ. Обновите список.")
    return rows


def menu_archived(item):
    """Блюдо в архиве? До миграции 15 сервер archived_at не присылает — тогда все блюда активные."""
    return bool(item.get("archived_at"))


def _menu_rows_with_prices(rows):
    """Строки меню администратора: цена -> Decimal, флаг archived (до миграции 15 всегда False)."""
    return [{**row, "price": to_money(row["price"]), "archived": menu_archived(row)} for row in rows]


def _check_items(items, keys=()):
    """Позиции заказа из ответа сервера: список объектов с названием и количеством (и полями keys).

    Экраны берут item_name и quantity без проверок, поэтому ответ другой формы —
    «неожиданный ответ», а не KeyError при отрисовке.
    """
    if items is None:
        return []
    if not isinstance(items, list) or not all(
            isinstance(item, dict) and isinstance(item.get("item_name"), str)
            and type(item.get("quantity")) is int and all(key in item for key in keys)
            for item in items):
        raise AppError("Сервер вернул неожиданный ответ. Обновите список.")
    return items


def sort_categories(names):
    """Категории по алфавиту без учёта регистра (Ё и Е сортируются как в словаре Python)."""
    return sorted({n for n in names if n}, key=lambda n: (n.casefold(), n))


def category_not_empty_text(details):
    """Текст отказа в удалении категории с блюдами; details сервера — «всего;в архиве»."""
    try:
        total, archived = (int(x) for x in str(details).split(";"))
    except ValueError:
        total = archived = None
    what = "В категории есть блюда"
    if total is not None:
        what = f"В категории {total} блюд" + (f" (из них в архиве — {archived})" if archived else "")
    return (f"{what}: удалить её нельзя. Сначала перенесите блюда в другую категорию (измените категорию блюда "
            "в «Управлении меню» или объедините категории переименованием); архивные блюда удалите навсегда.")


def _api_error(e, default_text):
    """PostgrestAPIError -> AppError."""
    if e.code in ("PGRST301", "PGRST303") or "JWT" in (e.message or ""):
        return AppError("Сессия истекла. Войдите снова.", "auth")
    if e.code == "42703":  # нет новой колонки: миграция ещё не выполнена
        return AppError("База данных ещё не обновлена (не выполнена SQL-миграция). Обратитесь к администратору.")
    if e.message == "CATEGORY_NOT_EMPTY":
        return AppError(category_not_empty_text(e.details), "invalid")
    if e.message in RPC_ERRORS:
        code, text = RPC_ERRORS[e.message]
        text = text.format(details=e.details or "")
        if e.message == "INSUFFICIENT_STOCK" and (e.details or "").strip():
            text += f" Не хватает: {e.details.strip()}."       # сервер называет товары (при списании потерь — ещё и количества)
        return AppError(text, code)
    if e.code == "23503" and "menu_items_category_fkey" in (e.message or ""):
        # Категорию удалили, пока блюдо сохранялось (гонка двух администраторов): сырую ошибку ключа не показываем
        return AppError("Категория блюда была удалена или изменена. Обновите список и выберите категорию снова.", "invalid")
    if e.code == "23514" and "menu_items_archived_state" in (e.message or ""):
        # Включить наличие архивного блюда нельзя (ограничение миграции 15): сначала восстановить
        return AppError("Блюдо в архиве — сначала восстановите его. Список обновлён.", "invalid")
    # Подробности — в журнал для разработчика, сотруднику — понятный текст и код ошибки
    log.warning("Ошибка сервера %s: %s", e.code, e.message)
    if e.code in PG_ERRORS:
        code, text = PG_ERRORS[e.code]
        return AppError(text, code)
    return AppError(f"{default_text}. Код ошибки: {e.code}." if e.code else f"{default_text}.")


def unexpected_error(e):
    """Непредвиденное исключение в фоновом запросе -> AppError без технических подробностей."""
    log.exception("Непредвиденная ошибка в фоновом запросе", exc_info=e)
    return AppError(UNEXPECTED_ERROR)


def _probe_exists(call):
    """Диагностика: True, если вызов не привёл к ответу «нет такой функции, таблицы или столбца» (PGRST202, PGRST205, 42703, 42P01).

    Любая другая ошибка сервера (нет прав, неверные данные) означает «объект есть». Это подсказка, а не доказательство применения миграции.
    Нет связи — AppError с кодом network.
    """
    try:
        call()
    except PostgrestAPIError as e:
        if e.code in ("PGRST202", "PGRST205", "42703", "42P01"):
            return False
    except httpx.HTTPError as e:
        raise AppError(NO_NETWORK, "network") from e
    return True


# ---------- Склад: ввод, числа и проверка ответов (этап B; серверные правила — sql/19_stock_core.sql, 20_stock_receipts.sql) ----------
# Единый текст для отсутствующих или недоступных складских функций (его же показывает панель «Склад»)
WAREHOUSE_MISSING = "Склад ещё не развёрнут на сервере или доступен не полностью. Обратитесь к администратору."
MAX_PRODUCT_NAME = 100       # _json_text(p_data, 'name', 100) в admin_save_stock_product
MAX_PRODUCT_NOTE = 300       # _json_text(p_data, 'note', 300)
MAX_CATEGORY_NAME = 50       # _json_text(p_data, 'name', 50) в admin_save_stock_category
MAX_PRICE_REASON = 300       # причина в admin_set_purchase_price: 3–300 символов
STOCK_QTY_PLACES = 6         # _scale_ok(min_stock, 6)
STOCK_PRICE_PLACES = 8       # _scale_ok(price, 8)
STOCK_LIMIT = Decimal("1000000000")   # значения строго меньше
PRICE_HISTORY_LIMIT = 200    # p_limit для stock_price_history_list
STOCK_NUMBER_RE = re.compile(r"(\d+)(?:[.,](\d+))?")


def _parse_stock_decimal(text, places, empty_is_zero, label, noun):
    """Число из поля ввода: от 0 и меньше 1 000 000 000, не более `places` знаков после запятой; пробелы и запятая допустимы."""
    text = (text or "").replace(" ", "").replace("\u00a0", "").strip()
    if not text:
        if empty_is_zero:
            return Decimal(0)
        raise AppError(f"Введите {noun}.", "invalid")
    match = STOCK_NUMBER_RE.fullmatch(text)
    if not match or len(match.group(2) or "") > places:
        raise AppError(f"{label} — число от 0, не более {places} знаков после запятой. Пример: 2,5", "invalid")
    value = Decimal(f"{match.group(1)}.{match.group(2) or '0'}")
    if value >= STOCK_LIMIT:
        raise AppError(f"{label}: слишком большое значение (меньше 1 000 000 000).", "invalid")
    return value


def parse_min_stock(text):
    """Минимальный остаток: пустое поле означает 0; до 6 знаков после запятой."""
    return _parse_stock_decimal(text, STOCK_QTY_PLACES, True, "Минимальный остаток", "минимальный остаток")


def parse_purchase_price(text):
    """Закупочная цена за единицу хранения: от 0, до 8 знаков после запятой, поле обязательно."""
    return _parse_stock_decimal(text, STOCK_PRICE_PLACES, False, "Цена", "цену")


def json_number(value):
    """Decimal -> int или float для JSON: supabase-py не сериализует Decimal, а сервер принимает в p_data только число.

    Допустимые значения (меньше 10^9, до 6 знаков) безопасны для float; запись числа обязана совпасть со значением (без хвоста вида 0.30000000000000004).
    """
    value = Decimal(value)
    if value == value.to_integral_value():
        return int(value)
    number = float(value)
    if Decimal(repr(number)) != value:
        raise AppError("Число слишком точное для отправки. Уменьшите число знаков после запятой.", "invalid")
    return number


def fmt_decimal(value):
    """Число для показа: без экспоненты и без хвостовых нулей (80.00000000 -> 80, 0.00008 -> 0.00008)."""
    text = format(Decimal(value), "f")
    if "." in text:
        text = text.rstrip("0").rstrip(".")
    return text or "0"


def fmt_price(value):
    """Закупочная цена для показа: до 8 знаков без хвостовых нулей; нет цены — «—»."""
    return "—" if value is None else fmt_decimal(value)


def check_stock_product(name, note):
    """Название и примечание складского товара после проверки: (имя, примечание)."""
    name, note = (name or "").strip(), (note or "").strip()
    if not name:
        raise AppError("Введите название товара.", "invalid")
    if len(name) > MAX_PRODUCT_NAME:
        raise AppError(f"Название не длиннее {MAX_PRODUCT_NAME} символов.", "invalid")
    if len(note) > MAX_PRODUCT_NOTE:
        raise AppError(f"Примечание не длиннее {MAX_PRODUCT_NOTE} символов.", "invalid")
    return name, note


def check_stock_category_name(name):
    name = (name or "").strip()
    if not name:
        raise AppError("Введите название категории.", "invalid")
    if len(name) > MAX_CATEGORY_NAME:
        raise AppError(f"Название категории не длиннее {MAX_CATEGORY_NAME} символов.", "invalid")
    return name


def check_price_reason(reason):
    reason = (reason or "").strip()
    if not 3 <= len(reason) <= MAX_PRICE_REASON:
        raise AppError(f"Причина — от 3 до {MAX_PRICE_REASON} символов.", "invalid")
    return reason


def _is_number(value):
    return type(value) in (int, float) and value == value and value not in (float("inf"), float("-inf"))


def _stock_decimal(value):
    return Decimal(str(value))


def _unexpected_stock_answer():
    return AppError("Сервер вернул неожиданный ответ. Обновите список.")


def _check_stock_products(rows):
    """Товары из stock_products_list: числа -> Decimal; неверная форма ответа — «неожиданный ответ»."""
    if not isinstance(rows, list):
        raise _unexpected_stock_answer()
    result = []
    for row in rows:
        if not (isinstance(row, dict) and type(row.get("id")) is int and isinstance(row.get("name"), str)
                and isinstance(row.get("unit"), str)
                and (row.get("category_id") is None or type(row.get("category_id")) is int)
                and (row.get("category") is None or isinstance(row.get("category"), str))
                and _is_number(row.get("stock")) and _is_number(row.get("min_stock"))
                and (row.get("purchase_price") is None or _is_number(row.get("purchase_price")))
                and type(row.get("active")) is bool and type(row.get("low")) is bool
                and (row.get("note") is None or isinstance(row.get("note"), str))):
            raise _unexpected_stock_answer()
        result.append({**row, "stock": _stock_decimal(row["stock"]), "min_stock": _stock_decimal(row["min_stock"]),
                       "purchase_price": None if row["purchase_price"] is None else _stock_decimal(row["purchase_price"]),
                       "note": row.get("note") or ""})
    return result


def _check_stock_units(rows):
    if not isinstance(rows, list) or not all(isinstance(r, dict) and isinstance(r.get("code"), str) and r["code"]
                                             and isinstance(r.get("dimension"), str) for r in rows):
        raise _unexpected_stock_answer()
    return rows


def _check_stock_categories(rows):
    """Категории склада; число товаров (`products`) необязательно: колонку с ним интерфейс показывает, только если оно пришло."""
    if not isinstance(rows, list) or not all(
            isinstance(r, dict) and type(r.get("id")) is int and isinstance(r.get("name"), str) and type(r.get("active")) is bool
            and (r.get("products") is None or type(r.get("products")) is int) for r in rows):
        raise _unexpected_stock_answer()
    return rows


def _check_price_history(rows):
    if not isinstance(rows, list):
        raise _unexpected_stock_answer()
    result = []
    for row in rows:
        if not (isinstance(row, dict) and type(row.get("id")) is int and isinstance(row.get("source"), str)
                and (row.get("price") is None or _is_number(row.get("price")))
                and (row.get("receipt_id") is None or type(row.get("receipt_id")) is int)
                and (row.get("reason") is None or isinstance(row.get("reason"), str))
                and isinstance(row.get("set_at"), str)
                and (row.get("set_by_name") is None or isinstance(row.get("set_by_name"), str))):
            raise _unexpected_stock_answer()
        result.append({**row, "price": None if row["price"] is None else _stock_decimal(row["price"])})
    return result


# ---------- Склад: поставщики и поступления (этап C; серверные правила — sql/19_stock_core.sql и 20_stock_receipts.sql) ----------
RECEIPT_LIST_LIMIT = 100       # p_limit для admin_receipts_list (сервер допускает до 500)
MAX_DOC_NUMBER = 40            # stock_receipts.doc_number
MAX_RECEIPT_COMMENT = 500      # stock_receipts.comment
MAX_RECEIPT_LINES = 100        # _receipt_norm_lines: от 1 до 100 строк
MAX_UNIT_CODE = 10             # _json_text(e, 'unit', 10)
RECEIPT_QTY_PLACES = 6         # количество строки — до 6 знаков
RECEIPT_PRICE_PLACES = 4       # цена за единицу документа — до 4 знаков
MAX_SUPPLIER_NAME = 100
MAX_SUPPLIER_COMMENT = 500
MAX_CONTACT_VALUE = 200
MAX_CONTACT_NOTE = 200
RECEIPT_STATUSES = ("draft", "confirmed", "cancelled")
CONTACT_KINDS = ("person", "phone", "email", "address", "other")


def parse_receipt_qty(text):
    """Количество строки накладной: больше 0, до 6 знаков после запятой, меньше 1 000 000 000."""
    value = _parse_stock_decimal(text, RECEIPT_QTY_PLACES, False, "Количество", "количество")
    if value <= 0:
        raise AppError("Количество должно быть больше нуля.", "invalid")
    return value


def parse_unit_price(text):
    """Цена за единицу документа: от 0, до 4 знаков после запятой, меньше 1 000 000 000."""
    return _parse_stock_decimal(text, RECEIPT_PRICE_PLACES, False, "Цена", "цену")


def parse_doc_date(text):
    """Дата документа: «ДД.ММ.ГГГГ» или «ГГГГ-ММ-ДД»; пустое поле — None (допустимый диапазон проверяет сервер, INVALID_DOC_DATE)."""
    text = (text or "").strip()
    if not text:
        return None
    for fmt in ("%d.%m.%Y", "%Y-%m-%d"):
        try:
            return datetime.strptime(text, fmt).date()
        except ValueError:
            pass
    raise AppError("Дата — в формате ДД.ММ.ГГГГ, например 05.11.2026.", "invalid")


def fmt_doc_date(value):
    """Дата документа из ответа сервера (ГГГГ-ММ-ДД) -> «ДД.ММ.ГГГГ»."""
    try:
        return datetime.strptime(str(value), "%Y-%m-%d").strftime("%d.%m.%Y")
    except ValueError:
        return str(value or "")


def check_receipt_header(supplier_id, doc_number, comment):
    """Реквизиты накладной: (поставщик, номер или None, комментарий)."""
    if type(supplier_id) is not int:
        raise AppError("Выберите поставщика.", "invalid")
    doc_number, comment = (doc_number or "").strip(), (comment or "").strip()
    if len(doc_number) > MAX_DOC_NUMBER:
        raise AppError(f"Номер документа не длиннее {MAX_DOC_NUMBER} символов.", "invalid")
    if len(comment) > MAX_RECEIPT_COMMENT:
        raise AppError(f"Комментарий не длиннее {MAX_RECEIPT_COMMENT} символов.", "invalid")
    return supplier_id, doc_number or None, comment


def check_supplier(name, comment):
    name, comment = (name or "").strip(), (comment or "").strip()
    if not name:
        raise AppError("Введите название поставщика.", "invalid")
    if len(name) > MAX_SUPPLIER_NAME:
        raise AppError(f"Название не длиннее {MAX_SUPPLIER_NAME} символов.", "invalid")
    if len(comment) > MAX_SUPPLIER_COMMENT:
        raise AppError(f"Комментарий не длиннее {MAX_SUPPLIER_COMMENT} символов.", "invalid")
    return name, comment


def check_supplier_contact(kind, value, note):
    value, note = (value or "").strip(), (note or "").strip()
    if kind not in CONTACT_KINDS:
        raise AppError("Выберите вид контакта.", "invalid")
    if not value:
        raise AppError("Введите значение контакта.", "invalid")
    if len(value) > MAX_CONTACT_VALUE:
        raise AppError(f"Значение контакта не длиннее {MAX_CONTACT_VALUE} символов.", "invalid")
    if len(note) > MAX_CONTACT_NOTE:
        raise AppError(f"Примечание не длиннее {MAX_CONTACT_NOTE} символов.", "invalid")
    return kind, value, note


def _line_number(value, places, positive, label):
    """Число строки накладной (Decimal): знаки, знак числа и верхняя граница; иначе AppError до запроса."""
    if isinstance(value, bool) or not isinstance(value, (Decimal, int, str)):
        raise AppError(f"{label}: некорректное значение.", "invalid")
    try:
        number = Decimal(str(value).replace(",", "."))
    except ArithmeticError:
        raise AppError(f"{label}: некорректное значение.", "invalid") from None
    exponent = number.normalize().as_tuple().exponent
    if not number.is_finite() or (positive and number <= 0) or number < 0 or number >= STOCK_LIMIT or (isinstance(exponent, int) and -exponent > places):
        raise AppError(f"{label}: число {'больше нуля' if positive else 'не меньше нуля'}, не более {places} знаков после запятой.", "invalid")
    return number


def receipt_lines_payload(lines):
    """Строки накладной -> p_lines: [{product_id, qty, unit, unit_price}] (числа — JSON-числа). Проверка до запроса."""
    if not isinstance(lines, (list, tuple)) or not 1 <= len(lines) <= MAX_RECEIPT_LINES:
        raise AppError(f"В накладной должно быть от 1 до {MAX_RECEIPT_LINES} строк.", "invalid")
    seen, payload = set(), []
    for line in lines:
        product_id, unit = line.get("product_id"), str(line.get("unit") or "").strip()
        if type(product_id) is not int or not unit or len(unit) > MAX_UNIT_CODE:
            raise AppError("Некорректная строка накладной: проверьте товар и единицу.", "invalid")
        if product_id in seen:
            raise AppError("Товар в накладной повторяется: один товар — одна строка.", "invalid")
        seen.add(product_id)
        qty = _line_number(line.get("qty"), RECEIPT_QTY_PLACES, True, "Количество")
        price = _line_number(line.get("unit_price"), RECEIPT_PRICE_PLACES, False, "Цена")
        payload.append({"product_id": product_id, "qty": json_number(qty), "unit": unit, "unit_price": json_number(price)})
    return payload


def _is_text_or_none(value):
    return value is None or isinstance(value, str)


def _check_suppliers(rows):
    if not isinstance(rows, list):
        raise _unexpected_stock_answer()
    for row in rows:
        if not (isinstance(row, dict) and type(row.get("id")) is int and isinstance(row.get("name"), str) and _is_text_or_none(row.get("comment"))
                and type(row.get("active")) is bool and isinstance(row.get("contacts"), list)
                and all(isinstance(c, dict) and type(c.get("id")) is int and isinstance(c.get("kind"), str) and isinstance(c.get("value"), str)
                        and _is_text_or_none(c.get("note")) for c in row["contacts"])):
            raise _unexpected_stock_answer()
    return [{**row, "comment": row.get("comment") or "", "contacts": [{**c, "note": c.get("note") or ""} for c in row["contacts"]]} for row in rows]


def _check_receipts(rows):
    if not isinstance(rows, list):
        raise _unexpected_stock_answer()
    result = []
    for row in rows:
        if not (isinstance(row, dict) and type(row.get("id")) is int and type(row.get("supplier_id")) is int and isinstance(row.get("supplier"), str)
                and _is_text_or_none(row.get("doc_number")) and isinstance(row.get("doc_date"), str) and row.get("status") in RECEIPT_STATUSES
                and _is_number(row.get("total")) and isinstance(row.get("created_at"), str) and _is_text_or_none(row.get("confirmed_at"))):
            raise _unexpected_stock_answer()
        result.append({**row, "total": _stock_decimal(row["total"])})
    return result


def _check_receipt(data):
    if not (isinstance(data, dict) and type(data.get("id")) is int and type(data.get("supplier_id")) is int and isinstance(data.get("supplier"), str)
            and _is_text_or_none(data.get("doc_number")) and isinstance(data.get("doc_date"), str) and _is_text_or_none(data.get("comment"))
            and data.get("status") in RECEIPT_STATUSES and _is_number(data.get("total")) and _is_text_or_none(data.get("cancel_reason"))
            and isinstance(data.get("lines"), list)):
        raise _unexpected_stock_answer()
    lines = []
    for line in data["lines"]:
        if not (isinstance(line, dict) and type(line.get("product_id")) is int and isinstance(line.get("product"), str)
                and isinstance(line.get("unit"), str) and isinstance(line.get("storage_unit"), str)
                and all(_is_number(line.get(k)) for k in ("qty", "unit_price", "line_total", "qty_storage", "price_storage"))):
            raise _unexpected_stock_answer()
        lines.append({**line, **{k: _stock_decimal(line[k]) for k in ("qty", "unit_price", "line_total", "qty_storage", "price_storage")}})
    return {**data, "total": _stock_decimal(data["total"]), "doc_number": data.get("doc_number") or "", "comment": data.get("comment") or "",
            "cancel_reason": data.get("cancel_reason") or "", "lines": lines}


def _check_supplier_summary(data):
    if not (isinstance(data, dict) and _is_number(data.get("purchases_total")) and isinstance(data.get("receipts"), list)
            and all(isinstance(r, dict) and type(r.get("id")) is int and r.get("status") in RECEIPT_STATUSES and _is_number(r.get("total"))
                    for r in data["receipts"])):
        raise _unexpected_stock_answer()
    return {**data, "purchases_total": _stock_decimal(data["purchases_total"]),
            "receipts": [{**r, "total": _stock_decimal(r["total"])} for r in data["receipts"]]}


def _check_receipt_answer(data, *keys, status=None):
    """Ответ создания, изменения, проведения и отмены накладной: номер, статус и (если есть в keys) итог и признак повтора."""
    if not (isinstance(data, dict) and type(data.get("receipt_id")) is int and data.get("status") in RECEIPT_STATUSES
            and ("total" not in keys or _is_number(data.get("total"))) and ("duplicate" not in keys or type(data.get("duplicate")) is bool)
            and (status is None or data.get("status") == status)):
        raise _unexpected_stock_answer()
    return {**data, **({"total": _stock_decimal(data["total"])} if "total" in keys else {})}


# ---------- Склад: технологические карты (этап D; серверные правила — sql/21_recipes_and_sales.sql) ----------
MAX_RECIPE_LINES = 40           # admin_set_recipe: до 40 строк; пустой список очищает рецепт
RECIPE_STATES = ("none", "invalid", "ok")


def parse_recipe_qty(text):
    """Количество ингредиента: больше 0, до 6 знаков после запятой (те же правила, что у строки накладной)."""
    return parse_receipt_qty(text)


def recipe_lines_payload(lines):
    """Строки рецепта -> p_lines: [{product_id, qty, unit}]; пустой список допустим (рецепт очищается). Проверка до запроса."""
    if not isinstance(lines, (list, tuple)) or len(lines) > MAX_RECIPE_LINES:
        raise AppError(f"В рецепте не больше {MAX_RECIPE_LINES} строк.", "invalid")
    seen, payload = set(), []
    for line in lines:
        product_id, unit = line.get("product_id"), str(line.get("unit") or "").strip()
        if type(product_id) is not int or not unit or len(unit) > MAX_UNIT_CODE:
            raise AppError("Некорректная строка рецепта: проверьте товар и единицу.", "invalid")
        if product_id in seen:
            raise AppError("Товар в рецепте повторяется: один товар — одна строка.", "invalid")
        seen.add(product_id)
        payload.append({"product_id": product_id, "qty": json_number(_line_number(line.get("qty"), RECEIPT_QTY_PLACES, True, "Количество")), "unit": unit})
    return payload


def _check_recipe(data):
    """Рецепт блюда из admin_get_recipe: числа -> Decimal; `qty_storage` пуст, если единицы несовместимы."""
    if not (isinstance(data, dict) and type(data.get("item_id")) is int and data.get("state") in RECIPE_STATES and isinstance(data.get("lines"), list)):
        raise _unexpected_stock_answer()
    lines = []
    for line in data["lines"]:
        if not (isinstance(line, dict) and type(line.get("product_id")) is int and isinstance(line.get("product"), str) and _is_number(line.get("qty"))
                and isinstance(line.get("unit"), str) and isinstance(line.get("storage_unit"), str)
                and (line.get("qty_storage") is None or _is_number(line.get("qty_storage")))):
            raise _unexpected_stock_answer()
        lines.append({**line, "qty": _stock_decimal(line["qty"]), "qty_storage": None if line["qty_storage"] is None else _stock_decimal(line["qty_storage"])})
    return {**data, "lines": lines}


def _check_recipe_cost(data):
    """Оценка стоимости порции из admin_recipe_cost: cost пуст, если рецепта нет или он некорректен; complete = False — цена задана не у всех товаров."""
    if not (isinstance(data, dict) and type(data.get("item_id")) is int and data.get("state") in RECIPE_STATES and type(data.get("complete")) is bool
            and (data.get("cost") is None or _is_number(data.get("cost"))) and isinstance(data.get("lines"), list)):
        raise _unexpected_stock_answer()
    for line in data["lines"]:
        if not (isinstance(line, dict) and type(line.get("product_id")) is int and isinstance(line.get("product"), str) and _is_number(line.get("qty_storage"))
                and isinstance(line.get("storage_unit"), str) and (line.get("purchase_price") is None or _is_number(line.get("purchase_price")))
                and (line.get("cost") is None or _is_number(line.get("cost")))):
            raise _unexpected_stock_answer()
    return {**data, "cost": None if data["cost"] is None else _stock_decimal(data["cost"])}


# ---------- Склад: движения (этап E; серверные правила — sql/19_stock_core.sql и 21_recipes_and_sales.sql) ----------
MOVEMENT_LIMIT = 200           # p_limit для stock_product_history (сервер допускает до 1000)
MOVEMENT_KINDS = ("receipt", "receipt_cancel", "sale", "cancel", "return", "loss", "count", "adjust")   # CHECK stock_movements.kind


def check_write_off_reason(reason):
    reason = (reason or "").strip()
    if not 3 <= len(reason) <= 300:
        raise AppError("Причина — от 3 до 300 символов.", "invalid")
    return reason


def _check_movements(rows):
    """История движений товара: числа -> Decimal; неизвестный вид движения — неожиданный ответ (подпись показывать нечем)."""
    if not isinstance(rows, list):
        raise _unexpected_stock_answer()
    result = []
    for row in rows:
        if not (isinstance(row, dict) and type(row.get("id")) is int and isinstance(row.get("created_at"), str) and _is_number(row.get("delta"))
                and _is_number(row.get("balance_after")) and row.get("kind") in MOVEMENT_KINDS
                and (row.get("order_id") is None or type(row.get("order_id")) is int) and (row.get("ref_id") is None or type(row.get("ref_id")) is int)
                and (row.get("reason") is None or isinstance(row.get("reason"), str)) and (row.get("unit_cost") is None or _is_number(row.get("unit_cost")))
                and (row.get("actor_name") is None or isinstance(row.get("actor_name"), str)) and row.get("actor_kind") in ("user", "system")):
            raise _unexpected_stock_answer()
        cost = row["unit_cost"]
        result.append({**row, "delta": _stock_decimal(row["delta"]), "balance_after": _stock_decimal(row["balance_after"]),
                       "unit_cost": None if cost is None else _stock_decimal(cost)})
    return result


def _check_ledger(rows):
    """Расхождения журнала и остатков (пустой список — всё сходится)."""
    if not isinstance(rows, list):
        raise _unexpected_stock_answer()
    result = []
    for row in rows:
        if not (isinstance(row, dict) and type(row.get("product_id")) is int and isinstance(row.get("name"), str) and _is_number(row.get("stock"))
                and _is_number(row.get("ledger")) and (row.get("last_balance") is None or _is_number(row.get("last_balance")))):
            raise _unexpected_stock_answer()
        last = row["last_balance"]
        result.append({**row, "stock": _stock_decimal(row["stock"]), "ledger": _stock_decimal(row["ledger"]),
                       "last_balance": None if last is None else _stock_decimal(last)})
    return result


class Database:
    profile = None         # профиль вошедшего сотрудника (sign_in), None — никто не вошёл
    _access_token = None   # токен текущей сессии (из событий Auth): отзыв при выходе без get_session()
    _revoke_thread = None  # фоновый отзыв прежней сессии на сервере (выход без ожидания)

    def __init__(self, url, key):
        self.client = create_client(url, key)
        self.profile = None
        self.client.auth.on_auth_state_change(self._on_auth_event)

    def _on_auth_event(self, _event, session):
        # SIGNED_IN, TOKEN_REFRESHED — новая сессия; SIGNED_OUT — None
        self._access_token = session.access_token if session else None

    def _login_email(self, code):
        """Email учётной записи Supabase Auth по коду сотрудника (RPC employee_login_email)."""
        try:
            result = self.client.rpc("employee_login_email", {"p_code": code}).execute()
        except PostgrestAPIError as e:
            if e.code == "PGRST202":  # функции нет: не выполнена миграция
                raise AppError("Вход по коду не настроен на сервере. Обратитесь к администратору.") from e
            raise AppError("Ошибка сервера при входе. Попробуйте ещё раз.") from e
        except httpx.HTTPError as e:
            raise AppError(NO_NETWORK) from e
        return result.data if isinstance(result.data, str) and result.data else None

    def sign_in(self, code, password):
        """Вход по коду сотрудника и паролю. Возвращает профиль сотрудника.

        Код только находит учётную запись; пароль проверяет Supabase Auth,
        роль и статус читаются из profiles после входа.
        """
        code = code.strip()
        if not code or not password:
            raise AppError("Введите код сотрудника и пароль.")
        if not EMPLOYEE_CODE_RE.fullmatch(code):
            raise AppError("Код сотрудника — от 4 до 6 цифр.")

        pending = self._revoke_thread
        if pending is not None:
            # Прежняя сессия ещё отзывается на сервере (выход того же сотрудника со scope=global
            # отозвал бы и новую): вход продолжается после отзыва или по таймауту
            pending.join(SIGN_OUT_WAIT)

        email = self._login_email(code)
        if email is None:  # неизвестный код или неактивный сотрудник — ответ одинаковый
            raise AppError(BAD_LOGIN)

        try:
            response = self.client.auth.sign_in_with_password(
                {"email": email, "password": password}
            )
        except AuthApiError as e:
            if e.code == "invalid_credentials" or e.status == 400:
                raise AppError(BAD_LOGIN) from e
            if e.status == 429:
                raise AppError("Слишком много попыток входа. Подождите и попробуйте снова.") from e
            raise AppError("Ошибка входа. Попробуйте ещё раз.") from e
        except (AuthError, httpx.HTTPError) as e:
            raise AppError(NO_NETWORK) from e

        try:
            result = (
                self.client.table("profiles")
                .select("id, full_name, role, is_active, employee_code")
                .eq("id", response.user.id)
                .limit(1)
                .execute()
            )
        except (PostgrestAPIError, httpx.HTTPError) as e:
            self.sign_out()
            raise AppError("Не удалось загрузить профиль сотрудника.") from e

        profile = result.data[0] if result.data else None
        if not profile or not profile["is_active"] or profile["role"] not in ALLOWED_ROLES:
            self.sign_out()
            raise AppError("У этой учётной записи нет доступа к кассе.")
        if profile["employee_code"] != code:  # код переназначили между запросами
            self.sign_out()
            raise AppError(BAD_LOGIN)

        self.profile = profile
        return profile

    def _check_still_allowed(self):
        """Сотрудника могли деактивировать или сменить ему роль во время смены.

        Тогда RLS молча скрывает меню и заказы (касса показала бы пустое меню без объяснений),
        поэтому профиль перечитывается: такая сессия — ошибка «auth», экран входа.
        Свой профиль виден всегда (политика profiles_select_own).
        """
        if self.profile is None:
            return
        result = (
            self.client.table("profiles")
            .select("is_active, role")
            .eq("id", self.profile["id"])
            .limit(1)
            .execute()
        )
        row = result.data[0] if result.data else None
        if not row or not row.get("is_active") or row.get("role") != self.profile["role"]:
            raise AppError("Доступ этой учётной записи изменён администратором. Войдите снова.", "auth")

    def load_menu(self):
        """Доступные позиции меню: [{id, code, name, category, price: Decimal}]."""
        try:
            self._check_still_allowed()
            result = (
                self.client.table("menu_items")
                .select("id, code, name, category, price")
                .eq("is_available", True)
                .order("category")
                .order("name")
                .execute()
            )
        except PostgrestAPIError as e:
            raise _api_error(e, "Не удалось загрузить меню") from e
        except httpx.HTTPError as e:
            raise AppError("Нет связи с сервером. Проверьте интернет.", "network") from e
        return [{**row, "price": to_money(row["price"])} for row in result.data]

    def create_order(self, request_id, items, expected_total=None):
        """Атомарное оформление заказа через RPC place_order (sql/11_service_charge_void.sql).

        items: [(menu_item_id, quantity, expected_price: Decimal)]
        expected_total: итог с надбавкой, который видит кассир; при расхождении сервер откажет.
        Возвращает {order_id, subtotal, service_percent, service_amount, total: Decimal, created_at, duplicate}.
        """
        payload = [
            {"menu_item_id": item_id, "quantity": qty, "expected_price": str(price)}
            for item_id, qty, price in items
        ]
        params = {"p_client_request_id": str(request_id), "p_items": payload}
        if expected_total is not None:
            params["p_expected_total"] = str(expected_total)
        try:
            result = self.client.rpc("place_order", params).execute()
        except PostgrestAPIError as e:
            if e.code == "PGRST202":  # функции нет: миграция 11 не выполнена, надбавку считать негде
                raise AppError("Надбавка 10% не настроена на сервере (не выполнена миграция 11). "
                               "Обратитесь к администратору.") from e
            error = _api_error(e, "Заказ не сохранён")
            if error.code == "stock":  # единый текст склада + уточнение: при отказе заказ не создаётся целиком
                error = AppError(f"{error} {ORDER_NOT_SAVED}", "stock")
            raise error from e
        except httpx.HTTPError as e:
            # Ответ не получен: заказ мог сохраниться. Повтор с тем же request_id безопасен.
            raise AppError("Нет связи с сервером. Заказ не подтверждён — нажмите «Оформить» ещё раз.",
                           "network") from e

        data = result.data
        if (not isinstance(data, dict) or "order_id" not in data
                or any(k not in data for k in ("subtotal", "service_amount", "total"))):
            raise AppError("Сервер вернул неожиданный ответ. Заказ не подтверждён.")
        return {**data, "subtotal": to_money(data["subtotal"]),
                "service_amount": to_money(data["service_amount"]), "total": to_money(data["total"])}

    # ---------- Управление меню (только администратор) ----------
    # Права проверяются на сервере: RLS для чтения и функции admin_* для записи.

    def load_all_menu(self):
        """Все позиции меню для администратора: [{id, code, name, category, price, is_available,
        station, status, reject_reason, archived}] — активные и архивные вместе, различает `archived`.

        После миграции 09 — RPC station_menu (со статусами «ждёт решения» и «отклонена»; после 15 — с
        archived_at), до неё — чтение таблицы, статус по наличию (menu_status). До миграции 15 все
        блюда имеют archived = False.
        """
        try:
            result = self.client.rpc("station_menu", {}).execute()
        except PostgrestAPIError as e:
            if e.code != "PGRST202":  # PGRST202 — функции нет: миграция 09 ещё не выполнена
                raise _api_error(e, "Не удалось загрузить меню") from e
            return self._load_menu_table()
        except httpx.HTTPError as e:
            raise AppError(NO_NETWORK, "network") from e
        return _menu_rows_with_prices(_check_menu_rows(result.data))

    def _load_menu_table(self):
        """Все позиции меню до миграции 09 (RLS: администратор видит и недоступные)."""
        try:
            result = (
                self.client.table("menu_items")
                .select("id, code, name, category, price, is_available, station")
                .order("category")
                .order("name")
                .execute()
            )
        except PostgrestAPIError as e:
            raise _api_error(e, "Не удалось загрузить меню") from e
        except httpx.HTTPError as e:
            raise AppError("Нет связи с сервером. Проверьте интернет.", "network") from e
        return _menu_rows_with_prices(result.data)

    def _admin_rpc(self, name, params, default_text):
        try:
            result = self.client.rpc(name, params).execute()
        except PostgrestAPIError as e:
            raise _api_error(e, default_text) from e
        except httpx.HTTPError as e:
            raise AppError("Нет связи с сервером. Изменение не подтверждено — обновите список.",
                           "network") from e
        data = result.data
        if not isinstance(data, dict) or "id" not in data:
            raise AppError("Сервер вернул неожиданный ответ. Обновите список.")
        return {**data, "price": to_money(data["price"])}

    def add_menu_item(self, name, category, price_text, code_text="", station="kitchen"):
        """Новая позиция; пустой code_text — код назначит сервер (виден в ответе)."""
        name, category, price = check_menu_item(name, category, price_text)
        params = {"p_name": name, "p_category": category, "p_price": str(price)}
        code = parse_menu_code(code_text)
        if code is not None:
            params["p_code"] = code
        if _check_station(station) != "kitchen":  # 'kitchen' — значение по умолчанию на сервере
            params["p_station"] = station
        return self._admin_rpc("admin_add_menu_item", params, "Позиция не добавлена")

    def update_menu_item(self, item_id, name, category, price_text, station=None):
        """station=None — не менять станцию; новая станция действует для новых заказов."""
        name, category, price = check_menu_item(name, category, price_text)
        params = {"p_id": item_id, "p_name": name, "p_category": category, "p_price": str(price)}
        if station is not None:
            params["p_station"] = _check_station(station)
        return self._admin_rpc("admin_update_menu_item", params, "Изменения не сохранены")

    def set_menu_item_available(self, item_id, available):
        return self._admin_rpc(
            "admin_set_menu_item_available",
            {"p_id": item_id, "p_available": bool(available)},
            "Доступность не изменена",
        )

    # ---------- Архив блюд (миграция 15) ----------
    # Только администратор; права проверяет сервер. Блюдо физически не удаляется, пока оно не в архиве;
    # «удалить навсегда» не меняет заказы (названия, цены и суммы хранятся в самих заказах).

    ARCHIVE_MISSING = ("Архив блюд не настроен на сервере (не выполнена миграция 15). "
                       "Обратитесь к администратору.")

    def _archive_rpc(self, name, item_id, default_text, expected):
        """RPC архива: проверка номера до запроса и формы ответа; expected — {поле: значение} ответа."""
        if type(item_id) is not int:
            raise AppError("Не выбрано блюдо.", "invalid")
        data = self._rpc(name, {"p_id": item_id}, default_text, self.ARCHIVE_MISSING)
        if (not isinstance(data, dict) or data.get("id") != item_id or not isinstance(data.get("name"), str)
                or any(data.get(key) is not value for key, value in expected.items())):
            raise AppError("Сервер вернул неожиданный ответ. Обновите список.")
        return data

    def archive_menu_item(self, item_id):
        """В архив (блюдо снимается с продажи). {id, name, archived: True, changed}; changed = False — уже в архиве."""
        data = self._archive_rpc("admin_archive_menu_item", item_id, "Блюдо не архивировано", {"archived": True})
        if type(data.get("changed")) is not bool:
            raise AppError("Сервер вернул неожиданный ответ. Обновите список.")
        return data

    def restore_menu_item(self, item_id):
        """Из архива обратно в продажу. {id, name, archived: False, changed}; changed = False — и не было в архиве."""
        data = self._archive_rpc("admin_restore_menu_item", item_id, "Блюдо не восстановлено", {"archived": False})
        if type(data.get("changed")) is not bool:
            raise AppError("Сервер вернул неожиданный ответ. Обновите список.")
        return data

    def purge_menu_item(self, item_id):
        """Удалить навсегда блюдо из архива. {id, name, purged: True, orders_count} — сколько заказов его содержали
        (в них название, цена и категория сохраняются). Необратимо."""
        data = self._archive_rpc("admin_purge_menu_item", item_id, "Блюдо не удалено", {"purged": True})
        if type(data.get("orders_count")) is not int or data["orders_count"] < 0:
            raise AppError("Сервер вернул неожиданный ответ. Обновите список.")
        return data

    def count_menu_item_orders(self, item_id):
        """Сколько заказов содержат блюдо — для подтверждения «Удалить навсегда» (только чтение, RLS администратора).

        В позиции заказа блюдо встречается один раз (unique order_id + menu_item_id), поэтому число строк —
        число заказов. Заказы, отправленные в «Удалённые заказы», RLS скрывает: число может быть меньше
        итогового `orders_count`, который вернёт сервер при удалении. Только для показа, решает сервер.
        """
        if type(item_id) is not int:
            raise AppError("Не выбрано блюдо.", "invalid")
        try:
            result = (self.client.table("order_items").select("order_id", count="exact")
                      .eq("menu_item_id", item_id).limit(1).execute())
        except PostgrestAPIError as e:
            raise _api_error(e, "Не удалось определить число заказов") from e
        except httpx.HTTPError as e:
            raise AppError(NO_NETWORK, "network") from e
        if type(result.count) is not int or result.count < 0:
            raise AppError("Сервер вернул неожиданный ответ. Обновите список.")
        return result.count

    # ---------- Решения по позициям станций (миграция 09) ----------

    def approve_menu_item(self, item_id, available):
        """Подтвердить ожидающую позицию: available — сразу в продажу или пока «нет в наличии»."""
        return self._admin_rpc("admin_approve_menu_item", {"p_id": item_id, "p_available": bool(available)},
                               "Позиция не подтверждена")

    def reject_menu_item(self, item_id, reason=""):
        """Отклонить ожидающую позицию. Причина необязательна, до 200 символов."""
        reason = (reason or "").strip()
        if len(reason) > MAX_REJECT_REASON:
            raise AppError(f"Причина — не длиннее {MAX_REJECT_REASON} символов.", "invalid")
        params = {"p_id": item_id}
        if reason:
            params["p_reason"] = reason
        return self._admin_rpc("admin_reject_menu_item", params, "Позиция не отклонена")

    # ---------- Меню станции: кухня и бар (миграция 09) ----------

    def load_station_menu(self, station):
        """Меню своей станции: {"items": [...], "can_propose": bool, "available": bool}.

        items — [{id, code, name, category, is_available, status, reject_reason}]; станцию сервер
        определяет по роли. До миграции 09 (нет station_menu) кухня получает прежний kitchen_menu
        без предложений, а у бара меню нет (available = False): kitchen_menu бару не разрешён.
        """
        try:
            result = self.client.rpc("station_menu", {}).execute()
        except PostgrestAPIError as e:
            if e.code != "PGRST202":
                raise _api_error(e, "Не удалось загрузить меню") from e
            if _check_station(station) == "bar":
                return {"items": [], "can_propose": False, "available": False}
            return {"items": self.load_kitchen_menu(), "can_propose": False, "available": True}
        except httpx.HTTPError as e:
            raise AppError(NO_NETWORK, "network") from e
        return {"items": _check_menu_rows(result.data), "can_propose": True, "available": True}

    def propose_menu_item(self, name, category, price_text, code_text=""):
        """Кухня или бар предлагает позицию своей станции: она ждёт решения администратора."""
        name, category, price = check_menu_item(name, category, price_text)
        params = {"p_name": name, "p_category": category, "p_price": str(price)}
        code = parse_menu_code(code_text)
        if code is not None:
            params["p_code"] = code
        return self._admin_rpc("station_add_menu_item", params, "Позиция не предложена")

    def station_set_available(self, station, item_id, available):
        """Наличие подтверждённой позиции своей станции.

        Кухня — kitchen_set_menu_item_available (есть и до 09; после 09 проверяет станцию
        и подтверждение), бар — station_set_menu_item_available (только после 09).
        """
        if _check_station(station) == "kitchen":
            return self.kitchen_set_available(item_id, available)
        try:
            result = self.client.rpc(
                "station_set_menu_item_available", {"p_id": item_id, "p_available": bool(available)}
            ).execute()
        except PostgrestAPIError as e:
            if e.code == "PGRST202":
                raise AppError("Меню бара не настроено на сервере. Обратитесь к администратору.") from e
            raise _api_error(e, "Наличие не изменено") from e
        except httpx.HTTPError as e:
            raise AppError("Нет связи с сервером. Изменение не подтверждено — обновите список.",
                           "network") from e
        data = result.data
        if not isinstance(data, dict) or data.get("is_available") is not bool(available):
            raise AppError("Сервер вернул неожиданный ответ. Обновите список.")
        return data

    # ---------- Заказы ----------
    # Видимость задаёт RLS: кассир видит свои заказы, администратор — все.

    ORDER_COLUMNS_OLD = ("id, created_at, total, status, cashier:profiles!orders_cashier_id_fkey(full_name), "
                         "order_items(id, item_name, unit_price, quantity, line_total)")
    ORDER_COLUMNS = ("id, created_at, total, status, subtotal, service_percent, service_amount, "
                     "voided_at, void_reason, cashier:profiles!orders_cashier_id_fkey(full_name), "
                     "voider:profiles!orders_voided_by_fkey(full_name), "
                     "order_items(id, item_name, unit_price, quantity, line_total)")

    def load_orders(self, order_id=None, date_from=None, date_to=None, status=None, voided=None,
                    limit=ORDERS_LIMIT):
        """Заказы с позициями, новые сначала. Фильтры выполняет сервер:
        order_id — номер; date_from/date_to — datetime (включительно / не включая конец);
        status — статус заказа; voided: True — только аннулированные, False — без них, None — все.

        [{id, created_at, cashier_name, subtotal, service_percent, service_amount, total, status,
          voided, void_reason, voided_by_name, items}]. До миграции 11 подытог равен итогу, надбавки нет.
        """
        def query(columns, new_schema):
            q = self.client.table("orders").select(columns)
            if order_id is not None:
                q = q.eq("id", order_id)
            if date_from is not None:
                q = q.gte("created_at", date_from.astimezone().isoformat())
            if date_to is not None:
                q = q.lt("created_at", date_to.astimezone().isoformat())
            if status:
                q = q.eq("status", status)
            if new_schema and voided is True:
                q = q.not_.is_("voided_at", "null")
            elif new_schema and voided is False:
                q = q.is_("voided_at", "null")
            return q.order("created_at", desc=True).order("id", desc=True).limit(limit).execute()

        new_schema = True
        try:
            try:
                result = query(self.ORDER_COLUMNS, True)
            except PostgrestAPIError as e:
                if e.code != "42703":
                    raise
                new_schema = False  # нет колонок миграции 11 — прежний набор
                result = query(self.ORDER_COLUMNS_OLD, False)
        except PostgrestAPIError as e:
            if e.code == "42703":  # нет колонки status: не выполнена миграция 04
                raise AppError("Раздел «Заказы» не настроен на сервере. Обратитесь к администратору.") from e
            raise _api_error(e, "Не удалось загрузить заказы") from e
        except httpx.HTTPError as e:
            raise AppError(NO_NETWORK, "network") from e
        if not isinstance(result.data, list):
            raise AppError("Сервер вернул неожиданный ответ. Обновите список.")

        orders = []
        for row in result.data:
            items = sorted(_check_items(row.get("order_items"), ("id", "unit_price", "line_total")),
                           key=lambda i: i["id"])
            total = to_money(row["total"])
            orders.append({
                "id": row["id"],
                "created_at": to_local_time(row["created_at"]),
                "created_raw": row["created_at"],
                "cashier_name": (row.get("cashier") or {}).get("full_name") or "—",
                "subtotal": to_money(row["subtotal"]) if new_schema and row.get("subtotal") is not None else total,
                "service_percent": to_money(row.get("service_percent") or 0),
                "service_amount": to_money(row.get("service_amount") or 0),
                "total": total,
                "status": row["status"],
                "voided": bool(row.get("voided_at")),
                "voided_at": to_local_time(row["voided_at"]) if row.get("voided_at") else "",
                "void_reason": row.get("void_reason") or "",
                "voided_by_name": (row.get("voider") or {}).get("full_name") or "—",
                "items": [{**i, "unit_price": to_money(i["unit_price"]),
                           "line_total": to_money(i["line_total"])} for i in items],
            })
        return orders

    # ---------- Общий вызов RPC для новых функций (миграции 11–14) ----------

    def _rpc(self, name, params, default_text, missing_text):
        """RPC без повторов: нет функции (PGRST202) — missing_text, нет связи — понятная ошибка."""
        try:
            return self.client.rpc(name, params).execute().data
        except PostgrestAPIError as e:
            if e.code == "PGRST202":
                raise AppError(missing_text) from e
            raise _api_error(e, default_text) from e
        except httpx.HTTPError as e:
            raise AppError("Нет связи с сервером. Действие не подтверждено — обновите данные.",
                           "network") from e

    # ---------- Аннулирование заказов (миграция 11) ----------

    def void_order(self, order_id, reason):
        """Аннулировать заказ с причиной (3–200 символов). changed = False — уже был аннулирован."""
        reason = (reason or "").strip()
        if not 3 <= len(reason) <= 200:
            raise AppError("Причина аннулирования — от 3 до 200 символов.", "invalid")
        data = self._rpc("void_order", {"p_order_id": order_id, "p_reason": reason}, "Заказ не аннулирован",
                         "Аннулирование не настроено на сервере (миграция 11). Обратитесь к администратору.")
        if (not isinstance(data, dict) or data.get("order_id") != order_id or data.get("voided") is not True
                or type(data.get("changed")) is not bool):
            raise AppError("Сервер вернул неожиданный ответ. Обновите список.")
        return data

    # ---------- Склад и заказы (этап F; только вызовы существующих RPC миграции 21) ----------

    def load_order_stock_info(self, order_id):
        """Что склад сделал по заказу (order_stock_info; доступна кассиру по своему заказу и администратору): признаки списания, автовозврата,
        начала приготовления и «нужен ручной возврат». Решает сервер, интерфейс ничего не вычисляет."""
        data = self._rpc("order_stock_info", {"p_order_id": order_id}, "Не удалось получить сведения склада по заказу", WAREHOUSE_MISSING)
        flags = ("deducted", "auto_cancelled", "voided", "cooking_started", "manual_required")
        if (not isinstance(data, dict) or data.get("order_id") != order_id or any(type(data.get(k)) is not bool for k in flags)
                or not (data.get("warning") is None or isinstance(data.get("warning"), dict))):
            raise _unexpected_stock_answer()
        return data

    def return_stock(self, op_key, order_id, product_id, qty_text, reason):
        """Возврат продуктов по заказу (stock_return_selected, только администратор): одна строка {product_id, qty}, количество — в единице хранения
        товара, до 6 знаков; причина 3–300. op_key (uuid): тот же ключ и то же содержимое дают duplicate = True. Допустимое количество решает сервер."""
        qty, reason = parse_receipt_qty(qty_text), check_write_off_reason(reason)
        params = {"p_order_id": order_id, "p_op_key": str(op_key), "p_lines": [{"product_id": product_id, "qty": json_number(qty)}], "p_reason": reason}
        data = self._rpc("stock_return_selected", params, "Возврат не выполнен", WAREHOUSE_MISSING)
        if not (isinstance(data, dict) and data.get("order_id") == order_id and type(data.get("duplicate")) is bool):
            raise _unexpected_stock_answer()
        return {"order_id": order_id, "duplicate": data["duplicate"]}

    # ---------- Кассовые смены (миграция 12) ----------

    SHIFT_MISSING = "Кассовые смены не настроены на сервере (миграция 12). Обратитесь к администратору."

    @staticmethod
    def _shift(data):
        """Смена из ответа сервера: суммы -> Decimal, время -> местное."""
        if (not isinstance(data, dict) or type(data.get("id")) is not int
                or any(data.get(k) is None for k in ("opening_cash", "sales_total", "expected_cash"))):
            raise AppError("Сервер вернул неожиданный ответ. Обновите данные.")
        out = dict(data)
        for key in ("opening_cash", "actual_cash", "sales_total", "deposits_total", "withdrawals_total",
                    "expected_cash", "difference"):
            out[key] = to_money(data[key]) if data.get(key) is not None else None
        out["opened_local"] = to_local_time(data.get("opened_at"))
        out["closed_local"] = to_local_time(data["closed_at"]) if data.get("closed_at") else ""
        out["cashier_name"] = data.get("cashier_name") or "—"
        out["orders_count"] = int(data.get("orders_count") or 0)
        out["movements"] = [{**m, "amount": to_money(m["amount"]), "time": to_local_time(m.get("created_at"), "%H:%M")}
                            for m in data.get("movements") or []]
        return out

    def current_shift(self):
        """Открытая смена сотрудника или None."""
        data = self._rpc("shift_current", {}, "Не удалось загрузить смену", self.SHIFT_MISSING)
        return None if data is None else self._shift(data)

    def open_shift(self, opening_text):
        amount = parse_amount(opening_text, allow_zero=True)
        return self._shift(self._rpc("shift_open", {"p_opening_cash": str(amount)}, "Смена не открыта",
                                     self.SHIFT_MISSING))

    def cash_move(self, kind, amount_text, note=""):
        """kind: 'deposit' (внесение) или 'withdrawal' (изъятие)."""
        if kind not in ("deposit", "withdrawal"):
            raise AppError("Неизвестный вид операции.", "invalid")
        amount = parse_amount(amount_text)
        note = (note or "").strip()
        if len(note) > 200:
            raise AppError("Комментарий — не длиннее 200 символов.", "invalid")
        params = {"p_kind": kind, "p_amount": str(amount)}
        if note:
            params["p_note"] = note
        return self._shift(self._rpc("shift_cash_move", params, "Операция не проведена", self.SHIFT_MISSING))

    def close_shift(self, actual_text):
        amount = parse_amount(actual_text, allow_zero=True)
        data = self._shift(self._rpc("shift_close", {"p_actual_cash": str(amount)}, "Смена не закрыта",
                                     self.SHIFT_MISSING))
        if data["difference"] is None:
            raise AppError("Сервер вернул неожиданный ответ. Обновите данные.")
        return data

    def shift_history(self, limit=100):
        data = self._rpc("shift_history", {"p_limit": limit}, "Не удалось загрузить смены", self.SHIFT_MISSING)
        if not isinstance(data, list):
            raise AppError("Сервер вернул неожиданный ответ. Обновите данные.")
        return [self._shift(row) for row in data]

    # ---------- Сотрудники (миграция 13) ----------

    STAFF_MISSING = "Управление сотрудниками не настроено на сервере (миграция 13). Обратитесь к администратору."

    @staticmethod
    def _staff_row(row):
        if (not isinstance(row, dict) or not isinstance(row.get("id"), str)
                or row.get("role") not in ALLOWED_ROLES or not isinstance(row.get("full_name"), str)
                or type(row.get("is_active")) is not bool):
            raise AppError("Сервер вернул неожиданный ответ. Обновите список.")
        return {**row, "employee_code": row.get("employee_code") or ""}

    def load_staff(self):
        data = self._rpc("admin_staff_list", {}, "Не удалось загрузить сотрудников", self.STAFF_MISSING)
        if not isinstance(data, list):
            raise AppError("Сервер вернул неожиданный ответ. Обновите список.")
        return [self._staff_row(row) for row in data]

    def create_staff(self, full_name, role, code, password):
        full_name, role, code = check_staff(full_name, role, code)
        check_password(password)
        return self._staff_row(self._rpc(
            "admin_create_staff", {"p_full_name": full_name, "p_role": role, "p_code": code, "p_password": password},
            "Сотрудник не создан", self.STAFF_MISSING))

    def update_staff(self, staff_id, full_name, role, code, is_active):
        full_name, role, code = check_staff(full_name, role, code)
        return self._staff_row(self._rpc(
            "admin_update_staff", {"p_id": staff_id, "p_full_name": full_name, "p_role": role, "p_code": code,
                                   "p_is_active": bool(is_active)}, "Изменения не сохранены", self.STAFF_MISSING))

    def set_staff_password(self, staff_id, password):
        check_password(password)
        data = self._rpc("admin_set_staff_password", {"p_id": staff_id, "p_password": password},
                         "Пароль не изменён", self.STAFF_MISSING)
        if not isinstance(data, dict) or data.get("password_changed") is not True:
            raise AppError("Сервер вернул неожиданный ответ. Обновите список.")
        return data

    # ---------- Отчёты и категории (миграция 14) ----------

    def load_report(self, date_from, date_to):
        """Сводка за период [date_from, date_to) — datetime. Суммы -> Decimal."""
        data = self._rpc("admin_report", {"p_from": date_from.astimezone().isoformat(),
                                          "p_to": date_to.astimezone().isoformat()},
                         "Не удалось загрузить отчёт",
                         "Отчёты не настроены на сервере (миграция 14). Обратитесь к администратору.")
        if (not isinstance(data, dict) or type(data.get("orders_count")) is not int
                or any(not isinstance(data.get(k), list) for k in ("top_items", "categories", "cashiers", "daily"))):
            raise AppError("Сервер вернул неожиданный ответ. Обновите отчёт.")
        money = lambda v: to_money(v if v is not None else 0)  # noqa: E731
        return {
            **data,
            "subtotal_total": money(data.get("subtotal_total")), "service_total": money(data.get("service_total")),
            "revenue": money(data.get("revenue")), "average_check": money(data.get("average_check")),
            "voided_total": money(data.get("voided_total")), "voided_count": int(data.get("voided_count") or 0),
            "top_items": [{**r, "revenue": money(r.get("revenue"))} for r in data["top_items"]],
            "categories": [{**r, "revenue": money(r.get("revenue"))} for r in data["categories"]],
            "cashiers": [{**r, "revenue": money(r.get("revenue")), "service": money(r.get("service"))}
                         for r in data["cashiers"]],
            "daily": [{**r, "revenue": money(r.get("revenue"))} for r in data["daily"]],
        }

    def probe_features(self):
        """Какие миграции применены на сервере: {название: True/False}. Только чтение, без побочных действий."""
        exists = _probe_exists
        now = datetime.now().astimezone()
        rpc = lambda name, params: (lambda: self.client.rpc(name, params).execute())  # noqa: E731
        return {
            "10 Удаление заказов": exists(rpc("admin_purge_log", {})),
            "11 Надбавка 10% и аннулирование": exists(
                lambda: self.client.table("orders").select("subtotal, voided_at").limit(1).execute()),
            "12 Кассовые смены": exists(rpc("shift_current", {})),
            "13 Управление сотрудниками": exists(rpc("admin_staff_list", {})),
            "14 Отчёты и категории": exists(rpc("admin_report", {
                "p_from": (now - timedelta(hours=1)).isoformat(), "p_to": now.isoformat()})),
            "16 Категории меню": exists(lambda: self.client.table("menu_categories").select("name").limit(1).execute()),
        }

    def probe_warehouse(self):
        """Диагностика склада: {"19": bool, "20": bool, "21": bool}. Только чтение, без побочных действий.

        Это подсказка, а не доказательство применения миграций: найденная функция не говорит о версии файла, триггерах и правах
        (достоверная проверка — sql/deploy/21_postcheck.sql на стороне владельца базы). Каждый вызов передаёт полный набор параметров:
        без обязательного параметра сервер отвечает «функции нет». Для 21 нужны оба признака — функция и столбцы orders.
        """
        rpc = lambda name, params: (lambda: self.client.rpc(name, params).execute())  # noqa: E731
        core = _probe_exists(rpc("admin_list_units", {}))
        receipts = _probe_exists(rpc("admin_receipts_list", {}))
        recipes = _probe_exists(rpc("admin_get_recipe", {"p_item_id": 0}))
        order_columns = _probe_exists(lambda: self.client.table("orders").select("source, cooking_started_at").limit(1).execute())
        return {"19": core, "20": receipts, "21": recipes and order_columns}

    # ---------- Склад: товары, единицы, категории, цены (этап B; только вызовы существующих RPC миграций 19 и 20) ----------

    def load_stock_units(self):
        """Единицы измерения [{code, dimension, to_base}] (admin_list_units)."""
        return _check_stock_units(self._rpc("admin_list_units", {}, "Не удалось загрузить единицы измерения", WAREHOUSE_MISSING))

    def load_stock_categories(self):
        """Категории склада [{id, name, sort, active, products?}] (admin_list_stock_categories); `products` — число товаров, если сервер его передал."""
        return _check_stock_categories(
            self._rpc("admin_list_stock_categories", {}, "Не удалось загрузить категории", WAREHOUSE_MISSING))

    def load_stock_products(self):
        """Все складские товары (stock_products_list без фильтра): остаток, минимум и цена — Decimal; `low` решает сервер."""
        return _check_stock_products(
            self._rpc("stock_products_list", {"p_only_low": False}, "Не удалось загрузить товары", WAREHOUSE_MISSING))

    SAVE_PRODUCT_KEYS = ("name", "unit", "category_id", "min_stock", "note", "active")

    def save_stock_product(self, product_id, data):
        """admin_save_stock_product: product_id None — создание. data — только ключи SAVE_PRODUCT_KEYS; min_stock — Decimal."""
        unknown = set(data) - set(self.SAVE_PRODUCT_KEYS)
        if unknown:
            raise ValueError(f"Неизвестные поля товара: {sorted(unknown)}")
        payload = {key: (json_number(value) if key == "min_stock" else value) for key, value in data.items()}
        answer = self._rpc("admin_save_stock_product", {"p_id": product_id, "p_data": payload},
                           "Товар не сохранён", WAREHOUSE_MISSING)
        if not isinstance(answer, dict) or type(answer.get("product_id")) is not int:
            raise AppError("Сервер вернул неожиданный ответ. Обновите список.")
        return answer["product_id"]

    def add_stock_product(self, name, unit, category_id, min_stock_text, note):
        """Новый товар: в запросе только name, unit, category_id, min_stock, note — остатка и цены нет (остаток нового товара 0)."""
        name, note = check_stock_product(name, note)
        if not (unit or "").strip():
            raise AppError("Выберите единицу измерения.", "invalid")
        return self.save_stock_product(None, {"name": name, "unit": unit.strip(), "category_id": category_id,
                                              "min_stock": parse_min_stock(min_stock_text), "note": note})

    def update_stock_product(self, product_id, name, category_id, min_stock_text, note):
        """Изменение товара: name, category_id, min_stock, note (единица, активность и привязка к каталогу не отправляются)."""
        name, note = check_stock_product(name, note)
        return self.save_stock_product(product_id, {"name": name, "category_id": category_id,
                                                    "min_stock": parse_min_stock(min_stock_text), "note": note})

    def set_stock_product_active(self, product_id, active):
        return self.save_stock_product(product_id, {"active": bool(active)})

    def set_purchase_price(self, product_id, price_text, reason):
        """Ручная закупочная цена (за единицу хранения). Возвращает {product_id, price, effective_price}: действующая цена может отличаться от введённой."""
        price, reason = parse_purchase_price(price_text), check_price_reason(reason)
        answer = self._rpc("admin_set_purchase_price", {"p_product_id": product_id, "p_price": fmt_decimal(price), "p_reason": reason},
                           "Цена не сохранена", WAREHOUSE_MISSING)
        if (not isinstance(answer, dict) or type(answer.get("product_id")) is not int or not _is_number(answer.get("price"))
                or not (answer.get("effective_price") is None or _is_number(answer.get("effective_price")))):
            raise AppError("Сервер вернул неожиданный ответ. Обновите список.")
        effective = answer["effective_price"]
        return {"product_id": answer["product_id"], "price": _stock_decimal(answer["price"]),
                "effective_price": None if effective is None else _stock_decimal(effective)}

    def load_price_history(self, product_id):
        """История цен товара (stock_price_history_list): новые первыми, не больше PRICE_HISTORY_LIMIT записей."""
        return _check_price_history(self._rpc("stock_price_history_list", {"p_product_id": product_id, "p_limit": PRICE_HISTORY_LIMIT},
                                              "Не удалось загрузить историю цен", WAREHOUSE_MISSING))

    def save_stock_category(self, category_id, name):
        """Создание (category_id None) и переименование категории склада: в данных только name (active и sort не отправляются). Удаления нет."""
        name = check_stock_category_name(name)
        answer = self._rpc("admin_save_stock_category", {"p_id": category_id, "p_data": {"name": name}},
                           "Категория не сохранена", WAREHOUSE_MISSING)
        if not isinstance(answer, dict) or type(answer.get("category_id")) is not int:
            raise AppError("Сервер вернул неожиданный ответ. Обновите список.")
        return answer["category_id"]

    # ---------- Склад: поставщики и поступления (этап C; только вызовы существующих RPC миграций 19 и 20) ----------

    def load_suppliers(self):
        """Поставщики [{id, name, comment, active, contacts[{id, kind, value, note}]}] (admin_list_suppliers)."""
        return _check_suppliers(self._rpc("admin_list_suppliers", {}, "Не удалось загрузить поставщиков", WAREHOUSE_MISSING))

    def _save_supplier(self, supplier_id, payload):
        answer = self._rpc("admin_save_supplier", {"p_id": supplier_id, "p_data": payload}, "Поставщик не сохранён", WAREHOUSE_MISSING)
        if not isinstance(answer, dict) or type(answer.get("supplier_id")) is not int:
            raise _unexpected_stock_answer()
        return answer["supplier_id"]

    def save_supplier(self, supplier_id, name, comment):
        """Создание (supplier_id None) и изменение поставщика: в данных только name и comment."""
        name, comment = check_supplier(name, comment)
        return self._save_supplier(supplier_id, {"name": name, "comment": comment})

    def set_supplier_active(self, supplier_id, active):
        """Отключение и включение поставщика (удаления поставщиков нет): в данных только active."""
        return self._save_supplier(supplier_id, {"active": bool(active)})

    def save_supplier_contact(self, supplier_id, contact_id, kind, value, note):
        """Контакт поставщика: создание (contact_id None) или изменение; в данных kind, value, note."""
        kind, value, note = check_supplier_contact(kind, value, note)
        answer = self._rpc("admin_save_supplier_contact", {"p_supplier_id": supplier_id, "p_id": contact_id,
                                                           "p_data": {"kind": kind, "value": value, "note": note}},
                           "Контакт не сохранён", WAREHOUSE_MISSING)
        if not isinstance(answer, dict) or type(answer.get("contact_id")) is not int:
            raise _unexpected_stock_answer()
        return answer["contact_id"]

    def delete_supplier_contact(self, contact_id):
        """Удаление контакта (единственное удаление в складском интерфейсе; интерфейс требует подтверждения)."""
        answer = self._rpc("admin_delete_supplier_contact", {"p_id": contact_id}, "Контакт не удалён", WAREHOUSE_MISSING)
        if not isinstance(answer, dict) or answer.get("deleted") is not True:
            raise _unexpected_stock_answer()
        return True

    def load_supplier_summary(self, supplier_id):
        """Итог закупок поставщика: {purchases_total: Decimal, receipts[...]} (только проведённые и отменённые накладные)."""
        return _check_supplier_summary(self._rpc("supplier_summary", {"p_supplier_id": supplier_id}, "Не удалось загрузить итог закупок", WAREHOUSE_MISSING))

    def load_receipts(self, supplier_id=None, status=None, date_from=None, date_to=None):
        """Накладные (admin_receipts_list), новые первыми, не больше RECEIPT_LIST_LIMIT. Фильтры — None или значение; даты — date."""
        if status is not None and status not in RECEIPT_STATUSES:
            raise AppError("Неизвестный статус накладной.", "invalid")
        if date_from is not None and date_to is not None and date_from > date_to:
            raise AppError("Начало периода позже его конца.", "invalid")
        params = {"p_supplier_id": supplier_id, "p_status": status, "p_from": date_from.isoformat() if date_from else None,
                  "p_to": date_to.isoformat() if date_to else None, "p_limit": RECEIPT_LIST_LIMIT}
        return _check_receipts(self._rpc("admin_receipts_list", params, "Не удалось загрузить накладные", WAREHOUSE_MISSING))

    def load_receipt(self, receipt_id):
        """Накладная со строками (admin_receipt_get); суммы и пересчёт в единицу хранения — как вернул сервер."""
        return _check_receipt(self._rpc("admin_receipt_get", {"p_receipt_id": receipt_id}, "Не удалось загрузить накладную", WAREHOUSE_MISSING))

    def _receipt_fields(self, supplier_id, doc_number, doc_date_text, comment, lines):
        supplier_id, doc_number, comment = check_receipt_header(supplier_id, doc_number, comment)
        doc_date = parse_doc_date(doc_date_text)
        return {"p_supplier_id": supplier_id, "p_doc_number": doc_number, "p_doc_date": doc_date.isoformat() if doc_date else None,
                "p_comment": comment, "p_lines": receipt_lines_payload(lines)}

    def create_receipt(self, request_id, supplier_id, doc_number, doc_date_text, comment, lines):
        """Новая накладная-черновик. request_id (uuid) защищает от повторной отправки: тот же ключ и то же содержимое — duplicate = True."""
        params = {"p_request_id": str(request_id), **self._receipt_fields(supplier_id, doc_number, doc_date_text, comment, lines)}
        return _check_receipt_answer(self._rpc("admin_create_receipt", params, "Накладная не сохранена", WAREHOUSE_MISSING), "total", "duplicate", status="draft")

    def update_receipt_draft(self, receipt_id, supplier_id, doc_number, doc_date_text, comment, lines):
        """Изменение черновика (ключ не нужен: строки заменяются целиком)."""
        params = {"p_receipt_id": receipt_id, **self._receipt_fields(supplier_id, doc_number, doc_date_text, comment, lines)}
        return _check_receipt_answer(self._rpc("admin_update_receipt_draft", params, "Накладная не сохранена", WAREHOUSE_MISSING), "total", status="draft")

    def confirm_receipt(self, receipt_id):
        """Проведение накладной; повтор безопасен (duplicate = True)."""
        return _check_receipt_answer(self._rpc("admin_confirm_receipt", {"p_receipt_id": receipt_id}, "Накладная не проведена", WAREHOUSE_MISSING),
                                     "total", "duplicate", status="confirmed")

    def cancel_receipt(self, receipt_id, reason):
        """Отмена накладной с причиной (3–300 символов); повтор безопасен. Проведённая накладная откатывается, если товар не израсходован."""
        reason = check_price_reason(reason)
        return _check_receipt_answer(self._rpc("admin_cancel_receipt", {"p_receipt_id": receipt_id, "p_reason": reason},
                                               "Накладная не отменена", WAREHOUSE_MISSING), "duplicate", status="cancelled")

    # ---------- Склад: технологические карты (этап D; только вызовы существующих RPC миграции 21) ----------

    def load_recipe(self, item_id):
        """Рецепт блюда (admin_get_recipe): {item_id, state, lines[{product_id, product, qty, unit, storage_unit, qty_storage}]}."""
        return _check_recipe(self._rpc("admin_get_recipe", {"p_item_id": item_id}, "Не удалось загрузить рецепт", WAREHOUSE_MISSING))

    def set_recipe(self, item_id, lines):
        """Заменить рецепт блюда целиком (admin_set_recipe); пустой список очищает рецепт. Повтор безопасен: ключ не нужен."""
        answer = self._rpc("admin_set_recipe", {"p_item_id": item_id, "p_lines": recipe_lines_payload(lines)}, "Рецепт не сохранён", WAREHOUSE_MISSING)
        if not isinstance(answer, dict) or type(answer.get("item_id")) is not int or type(answer.get("lines")) is not int:
            raise _unexpected_stock_answer()
        return {"item_id": answer["item_id"], "lines": answer["lines"]}

    def load_recipe_cost(self, item_id):
        """Оценка стоимости порции по текущим закупочным ценам (admin_recipe_cost); это оценка, фактическая себестоимость продаж хранится в движениях."""
        return _check_recipe_cost(self._rpc("admin_recipe_cost", {"p_item_id": item_id}, "Не удалось загрузить стоимость порции", WAREHOUSE_MISSING))

    # ---------- Склад: движения (этап E; только вызовы существующих RPC миграций 19 и 21) ----------

    def load_stock_movements(self, product_id):
        """История движений товара (stock_product_history): новые первыми, не больше MOVEMENT_LIMIT записей. Других фильтров у сервера нет."""
        return _check_movements(self._rpc("stock_product_history", {"p_product": product_id, "p_limit": MOVEMENT_LIMIT},
                                          "Не удалось загрузить движения", WAREHOUSE_MISSING))

    def check_stock_ledger(self):
        """Сверка журнала и остатков (stock_ledger_check): только расхождения; пустой список — всё сходится."""
        return _check_ledger(self._rpc("stock_ledger_check", {}, "Не удалось выполнить сверку", WAREHOUSE_MISSING))

    def write_off_stock(self, op_key, product_id, qty_text, reason):
        """Списание потерь (stock_write_off): op_key (uuid) защищает от повтора — тот же ключ и то же содержимое дают duplicate = True.
        Количество — в единице хранения товара, до 6 знаков; причина 3–300 символов. Заказ не указывается."""
        qty, reason = parse_receipt_qty(qty_text), check_write_off_reason(reason)
        answer = self._rpc("stock_write_off", {"p_op_key": str(op_key), "p_product_id": product_id, "p_qty": json_number(qty), "p_reason": reason},
                           "Списание не выполнено", WAREHOUSE_MISSING)
        if not (isinstance(answer, dict) and type(answer.get("duplicate")) is bool and (answer["duplicate"] or _is_number(answer.get("written_off")))):
            raise _unexpected_stock_answer()
        return {"duplicate": answer["duplicate"], "written_off": None if answer["duplicate"] else _stock_decimal(answer["written_off"])}

    CATEGORIES_MISSING = ("Справочник категорий не настроен на сервере (не выполнена миграция 16). "
                          "Обратитесь к администратору.")

    def load_categories(self, lenient=False):
        """Названия категорий из справочника (миграция 16) по алфавиту. До миграции 16 — пустой список:
        вызывающий берёт категории из самих блюд. lenient — подсказки в списках не должны ломать экран:
        любая ошибка, кроме потери сессии, даёт пустой список."""
        try:
            return self._load_categories()
        except AppError as e:
            if lenient and e.code != "auth":
                return []
            raise

    def _load_categories(self):
        try:
            result = self.client.table("menu_categories").select("name").execute()
        except PostgrestAPIError as e:
            if e.code in ("PGRST205", "42P01"):  # таблицы нет: миграция 16 ещё не выполнена
                return []
            raise _api_error(e, "Не удалось загрузить категории") from e
        except httpx.HTTPError as e:
            raise AppError(NO_NETWORK, "network") from e
        return sort_categories(row["name"] for row in result.data if isinstance(row.get("name"), str))

    @staticmethod
    def _check_category_name(name):
        name = (name or "").strip()
        if not name or len(name) > 50:
            raise AppError("Категория должна содержать от 1 до 50 символов.", "invalid")
        return name

    def add_category(self, name):
        name = self._check_category_name(name)
        data = self._rpc("admin_add_category", {"p_name": name}, "Категория не добавлена", self.CATEGORIES_MISSING)
        if not isinstance(data, dict) or not isinstance(data.get("name"), str):
            raise AppError("Сервер вернул неожиданный ответ. Обновите список.")
        return data

    def delete_category(self, name):
        name = self._check_category_name(name)
        data = self._rpc("admin_delete_category", {"p_name": name}, "Категория не удалена", self.CATEGORIES_MISSING)
        if not isinstance(data, dict) or not isinstance(data.get("name"), str):
            raise AppError("Сервер вернул неожиданный ответ. Обновите список.")
        return data

    def rename_category(self, old, new):
        old, new = (old or "").strip(), (new or "").strip()
        if not new or len(new) > 50:
            raise AppError("Категория должна содержать от 1 до 50 символов.", "invalid")
        data = self._rpc("admin_rename_category", {"p_old": old, "p_new": new}, "Категория не изменена",
                         "Переименование категорий не настроено на сервере (миграции 14 и 16).")
        if not isinstance(data, dict) or type(data.get("updated")) is not int:
            raise AppError("Сервер вернул неожиданный ответ. Обновите список.")
        return data

    # ---------- Удаление заказов (миграция 10) ----------
    # Удалённые заказы обычная история не показывает: их скрывает RLS на сервере.
    # Права (кассир — только свои выданные, остальное — администратор) проверяют функции.

    def _order_rpc(self, name, params, default_text):
        try:
            result = self.client.rpc(name, params).execute()
        except PostgrestAPIError as e:
            if e.code == "PGRST202":  # функции нет: миграция 10 ещё не выполнена
                raise AppError("Удаление заказов не настроено на сервере. Обратитесь к администратору.") from e
            raise _api_error(e, default_text) from e
        except httpx.HTTPError as e:
            raise AppError("Нет связи с сервером. Действие не подтверждено — обновите список.", "network") from e
        return result.data

    @staticmethod
    def _check_order_answer(data, order_id, **expected):
        if (not isinstance(data, dict) or data.get("order_id") != order_id
                or type(data.get("changed")) is not bool
                or any(data.get(key) is not value for key, value in expected.items())):
            raise AppError("Сервер вернул неожиданный ответ. Обновите список.")
        return data

    def delete_order(self, order_id):
        """Отправить выданный заказ в «Удалённые заказы». changed = False — уже был там."""
        data = self._order_rpc("delete_order", {"p_order_id": order_id}, "Заказ не удалён")
        return self._check_order_answer(data, order_id, deleted=True)

    def restore_order(self, order_id):
        """Администратор: вернуть заказ в обычную историю. changed = False — он и не был удалён."""
        data = self._order_rpc("admin_restore_order", {"p_order_id": order_id}, "Заказ не восстановлен")
        return self._check_order_answer(data, order_id, deleted=False)

    def purge_order(self, order_id):
        """Администратор: удалить навсегда заказ из «Удалённых заказов» (с позициями).

        changed = False — заказ уже был стёрт раньше (есть в журнале).
        """
        data = self._order_rpc("admin_purge_order", {"p_order_id": order_id}, "Заказ не удалён")
        data = self._check_order_answer(data, order_id, purged=True)
        if type(data.get("items_deleted")) is not int:
            raise AppError("Сервер вернул неожиданный ответ. Обновите список.")
        return data

    def load_deleted_orders(self):
        """Администратор: удалённые заказы [{id, created_at, cashier_name, total, deleted_at,
        deleted_by_name, items}], последние удалённые сначала."""
        data = self._order_rpc("admin_deleted_orders", {}, "Не удалось загрузить удалённые заказы")
        if not isinstance(data, list) or not all(
                isinstance(row, dict) and type(row.get("id")) is int and row.get("total") is not None
                for row in data):
            raise AppError("Сервер вернул неожиданный ответ. Обновите список.")
        return [{
            "id": row["id"],
            "created_at": to_local_time(row.get("created_at")),
            "cashier_name": row.get("cashier_name") or "—",
            "total": to_money(row["total"]),
            "deleted_at": to_local_time(row.get("deleted_at")),
            "deleted_by_name": row.get("deleted_by_name") or "—",
            "items": [{**i, "unit_price": to_money(i["unit_price"]), "line_total": to_money(i["line_total"])}
                      for i in sorted(_check_items(row.get("items"), ("id", "unit_price", "line_total")),
                                      key=lambda i: i["id"])],
        } for row in data]

    def load_purge_log(self):
        """Администратор: журнал окончательных удалений [{order_id, total, cashier_name,
        order_created_at, purged_by_name, purged_at}], новые сначала."""
        data = self._order_rpc("admin_purge_log", {}, "Не удалось загрузить журнал удалений")
        if not isinstance(data, list) or not all(
                isinstance(row, dict) and type(row.get("order_id")) is int and row.get("total") is not None
                for row in data):
            raise AppError("Сервер вернул неожиданный ответ. Обновите список.")
        return [{
            "order_id": row["order_id"],
            "total": to_money(row["total"]),
            "cashier_name": row.get("cashier_name") or "—",
            "order_created_at": to_local_time(row.get("order_created_at")),
            "purged_by_name": row.get("purged_by_name") or "—",
            "purged_at": to_local_time(row.get("purged_at")),
        } for row in data]

    def load_kitchen_orders(self):
        """Активные заказы для кухни — см. load_station_orders."""
        return self.load_station_orders("kitchen")

    def load_station_orders(self, station):
        """Активные заказы станции (RPC kitchen_orders / bar_orders): [{id, time, status, items}].

        status — статус части заказа этой станции; items — только её позиции
        [{code, item_name, quantity}]. Таблицы заказов станции напрямую не читают:
        функции отдают названия, коды и количество, без цен, сумм и кассира.
        """
        try:
            result = self.client.rpc(STATION_ORDERS_RPC[station], {}).execute()
        except PostgrestAPIError as e:
            if e.code == "PGRST202":  # функции нет: не выполнена миграция 05/08
                raise AppError(f"Экран «{STATIONS[station]}» не настроен на сервере. "
                               "Обратитесь к администратору.") from e
            raise _api_error(e, "Не удалось загрузить заказы") from e
        except httpx.HTTPError as e:
            raise AppError(NO_NETWORK, "network") from e
        if not isinstance(result.data, list):
            raise AppError("Сервер вернул неожиданный ответ. Обновите список.")
        return [{
            "id": row["id"],
            "time": to_local_time(row["created_at"], "%H:%M"),
            "created_raw": row["created_at"],  # для времени ожидания на карточке
            "status": row["status"],
            "items": _check_items(row.get("items")),
        } for row in result.data]

    def load_kitchen_menu(self):
        """Меню для кухни (RPC kitchen_menu): [{id, name, category, is_available}] — без цен."""
        try:
            result = self.client.rpc("kitchen_menu", {}).execute()
        except PostgrestAPIError as e:
            if e.code == "PGRST202":  # функции нет: не выполнена миграция 06
                raise AppError("Меню кухни не настроено на сервере. Обратитесь к администратору.") from e
            raise _api_error(e, "Не удалось загрузить меню") from e
        except httpx.HTTPError as e:
            raise AppError(NO_NETWORK, "network") from e
        if not isinstance(result.data, list):
            raise AppError("Сервер вернул неожиданный ответ. Обновите список.")
        return result.data

    def kitchen_set_available(self, item_id, available):
        """Кухня отмечает наличие блюда (RPC kitchen_set_menu_item_available)."""
        try:
            result = self.client.rpc(
                "kitchen_set_menu_item_available", {"p_id": item_id, "p_available": bool(available)}
            ).execute()
        except PostgrestAPIError as e:
            if e.code == "PGRST202":
                raise AppError("Меню кухни не настроено на сервере. Обратитесь к администратору.") from e
            raise _api_error(e, "Наличие не изменено") from e
        except httpx.HTTPError as e:
            raise AppError("Нет связи с сервером. Изменение не подтверждено — обновите список.",
                           "network") from e
        data = result.data
        if not isinstance(data, dict) or data.get("is_available") is not bool(available):
            raise AppError("Сервер вернул неожиданный ответ. Обновите список.")
        return data

    def set_station_status(self, order_id, station, status):
        """Кухня/бар: статус своей части заказа (RPC set_station_status)."""
        try:
            result = self.client.rpc(
                "set_station_status", {"p_order_id": order_id, "p_station": station, "p_status": status}
            ).execute()
        except PostgrestAPIError as e:
            if e.code == "PGRST202":  # функции нет: не выполнена миграция 08
                raise AppError("Смена статуса станции не настроена на сервере. Обратитесь к администратору.") from e
            raise _api_error(e, "Статус не изменён") from e
        except httpx.HTTPError as e:
            raise AppError("Нет связи с сервером. Статус не подтверждён — обновите список.",
                           "network") from e
        data = result.data
        if not isinstance(data, dict) or data.get("status") != status or data.get("station") != station:
            raise AppError("Сервер вернул неожиданный ответ. Обновите список.")
        return data

    def force_order_ready(self, order_id):
        """Администратор: все станции и заказ — «Готов» (RPC admin_force_order_ready)."""
        try:
            result = self.client.rpc("admin_force_order_ready", {"p_order_id": order_id}).execute()
        except PostgrestAPIError as e:
            if e.code == "PGRST202":  # функции нет: не выполнена миграция 08
                raise AppError("Принудительная готовность не настроена на сервере.") from e
            raise _api_error(e, "Статус не изменён") from e
        except httpx.HTTPError as e:
            raise AppError("Нет связи с сервером. Статус не подтверждён — обновите список.",
                           "network") from e
        data = result.data
        if (not isinstance(data, dict) or data.get("status") != "ready" or data.get("forced") is not True
                or type(data.get("stations_forced")) is not int):  # число показывается в окне «Заказы»
            raise AppError("Сервер вернул неожиданный ответ. Обновите список.")
        return data

    def set_order_status(self, order_id, status):
        """Смена статуса через RPC set_order_status (переход проверяет сервер)."""
        try:
            result = self.client.rpc(
                "set_order_status", {"p_order_id": order_id, "p_status": status}
            ).execute()
        except PostgrestAPIError as e:
            if e.code == "PGRST202":  # функции нет: не выполнена миграция 04
                raise AppError("Смена статуса не настроена на сервере. Обратитесь к администратору.") from e
            raise _api_error(e, "Статус не изменён") from e
        except httpx.HTTPError as e:
            raise AppError("Нет связи с сервером. Статус не подтверждён — обновите список.",
                           "network") from e
        data = result.data
        if not isinstance(data, dict) or data.get("status") != status:
            raise AppError("Сервер вернул неожиданный ответ. Обновите список.")
        return data

    def sign_out(self, background=False):
        """Выход. Сессия на этом компьютере сбрасывается сразу, без ожидания сервера.

        Сервер отзывает сессию, если доступен: при background=True — в фоновом потоке,
        чтобы окно не зависало до таймаута. Следующий sign_in дождётся отзыва.
        """
        self.profile = None
        auth = self.client.auth
        if not background:
            try:
                auth.sign_out()
            except (AuthError, httpx.HTTPError):
                # supabase-py удаляет локальную сессию только после ответа сервера: без связи или
                # при 5xx токен сотрудника остался бы в клиенте (и в заголовках запросов), а таймер
                # продолжал бы его обновлять — удаляем сами.
                self._drop_local_session()
            return

        # В фоне: сначала локально, затем отзыв сохранённого токена. client.auth.sign_out()
        # в потоке не подходит: его удаление сессии после ответа сервера стёрло бы сессию
        # сотрудника, который успел войти следующим.
        token = self._access_token
        self._drop_local_session()
        if not token:
            return

        def revoke():
            try:
                auth.admin.sign_out(token)  # scope="global", как у client.auth.sign_out()
            except (AuthError, httpx.HTTPError):
                pass  # сервер недоступен или токен уже недействителен: локально сессии уже нет

        # Не daemon: закрытие приложения сразу после выхода не обрывает отзыв (не дольше таймаута)
        self._revoke_thread = threading.Thread(target=revoke)
        self._revoke_thread.start()

    def _drop_local_session(self):
        """Сессия на этом компьютере — без запроса к серверу (supabase-py 2.33, внутренние методы
        клиента): удаление сессии с остановкой таймера обновления и событие SIGNED_OUT, по которому
        клиент возвращает заголовкам запросов публичный ключ. Проверяется tests/test_logout_safety.py."""
        self.client.auth._remove_session()
        self.client.auth._notify_all_subscribers("SIGNED_OUT", None)
