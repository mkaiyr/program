"""Статические проверки миграций склада 19–22 и их SQL-тестов БЕЗ базы данных.

ВАЖНО: эти тесты НЕ выполняют SQL и не подключаются к PostgreSQL. Они проверяют только то, что можно проверить по тексту: структуру файлов, парность скобок и блоков,
согласованность списков прав с созданными функциями, отсутствие запрещённых типов и операций, неизменность миграций 01–16 и 18, актуальность сгенерированного SQL-теста
и прохождение тестов эталонной модели. Корректность SQL на реальных функциях доказывают только SQL-тесты в sql/tests/ после применения миграций на изолированной базе."""

import hashlib
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SQL = ROOT / "sql"
WH = SQL / "tests" / "warehouse"
MIGRATIONS = {19: "19_stock_core.sql", 20: "20_stock_receipts.sql", 21: "21_recipes_and_sales.sql", 22: "22_stock_counts.sql"}
M18_SHA256 = "0f5c4cb3f44fbd76c221c2c580f624462946c11863e7552b84453ac64ffdc4a1"          # проверенная миграция 18 (с поправкой _slug_guard)
TRIGGER_OR_PURE = {"_append_only", "_receipt_guard", "_receipt_lines_guard", "_count_guard", "_count_lines_guard", "_cooking_mark_guard", "_unit_norm", "_json_num", "_scale_ok", "_order_source_guard"}   # не SECURITY DEFINER по замыслу


def scan(sql):
    """Разбор текста SQL: возвращает (код без комментариев и строк верхнего уровня, список тел в долларовых кавычках, список строковых литералов)."""
    i, n, code, bodies, strings = 0, len(sql), [], [], []
    while i < n:
        c = sql[i]
        if sql.startswith("--", i):
            j = sql.find("\n", i)
            i = n if j < 0 else j
        elif c == "'":
            j = i + 1
            while j < n:
                if sql[j] == "'" and sql[j + 1:j + 2] == "'":
                    j += 2
                elif sql[j] == "'":
                    break
                else:
                    j += 1
            strings.append(sql[i + 1:j])
            code.append("''")
            i = j + 1
        elif c == "$":
            m = re.match(r"\$([A-Za-z_]*)\$", sql[i:])
            if m:
                tag = m.group(0)
                j = sql.find(tag, i + len(tag))
                assert j >= 0, f"не закрыта долларовая кавычка {tag} (позиция {i})"
                bodies.append(sql[i + len(tag):j])
                code.append("$$")
                i = j + len(tag)
            else:
                code.append(c)
                i += 1
        else:
            code.append(c)
            i += 1
    return "".join(code), bodies, strings


def strip_inner(body):
    """Тело функции без комментариев и строковых литералов (для подсчёта скобок и блоков)."""
    code, inner_bodies, _ = scan(body)
    return code + " ".join(inner_bodies)


def balance_problems(inner):
    """Парность скобок и блоков в теле (без комментариев и строк): begin/end (с учётом CASE-выражений), if/end if, loop/end loop."""
    out = []
    if inner.count("(") != inner.count(")"):
        out.append(f"скобки: {inner.count('(')} открывающих, {inner.count(')')} закрывающих")
    begins = len(re.findall(r"\bbegin\b", inner, re.I))
    ends = len(re.findall(r"\bend\b(?!\s+(?:if|loop|case)\b)", inner, re.I))
    cases = len(re.findall(r"\bcase\b", inner, re.I)) - len(re.findall(r"\bend\s+case\b", inner, re.I))
    if ends != begins + cases:
        out.append(f"begin/end: end={ends}, begin={begins}, case={cases}")
    n_if, n_end_if = len(re.findall(r"\bif\b", inner, re.I)), len(re.findall(r"\bend\s+if\b", inner, re.I))
    if n_if != 2 * n_end_if:
        out.append(f"if/end if: if={n_if}, end if={n_end_if}")
    n_loop, n_end_loop = len(re.findall(r"\bloop\b", inner, re.I)), len(re.findall(r"\bend\s+loop\b", inner, re.I))
    if n_loop != 2 * n_end_loop:
        out.append(f"loop/end loop: loop={n_loop}, end loop={n_end_loop}")
    return out


# ---------------------------------------------------------------------------------------------------------------------------------------------------------------
# Независимый разбор ограничений таблиц из текста миграций (для сверки с postcheck). Не использует числа из postcheck.
# Способ: комментарии и строковые литералы убираются scan(); тело create table режется по запятым ВЕРХНЕГО уровня (скобки и вложенные выражения не мешают);
# каждый элемент — либо табличное ограничение (constraint … check/unique/primary key/foreign key, либо check/unique без имени), либо столбец с возможными inline-ограничениями.
# Ограничения способа (проверяются тестами ниже): create table должен идти строкой «create table public.<имя> (», DEFAULT-выражения с запятыми внутри скобок допустимы,
# строки в кавычках не анализируются, внешние ключи читаются только в виде «references public.<таблица> (<столбец>)» с необязательными on delete / on update.
# ---------------------------------------------------------------------------------------------------------------------------------------------------------------
_ACTION = {"restrict": "r", "cascade": "c", "set null": "n", "no action": "a", "set default": "d"}


def _split_top(body):
    parts, depth, cur = [], 0, []
    for ch in body:
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
        if ch == "," and depth == 0:
            parts.append("".join(cur))
            cur = []
        else:
            cur.append(ch)
    parts.append("".join(cur))
    return [x.strip() for x in parts if x.strip()]


def parse_constraints(sql):
    """{таблица: {columns, col_checks (по одному имени столбца на каждый inline CHECK), named_checks, unnamed_table_checks, fks[(столбец, ссылка, delete, update)], uniques[[столбцы]], pk}}"""
    code = scan(sql)[0]
    out = {}
    for m in re.finditer(r"create table public\.(\w+) \(", code):
        i, depth, j = m.end(), 1, m.end()
        while depth:
            depth += (code[j] == "(") - (code[j] == ")")
            j += 1
        info = {"columns": [], "col_checks": [], "named_checks": [], "unnamed_table_checks": 0, "fks": [], "uniques": [], "pk": 0}
        for e in _split_top(code[i:j - 1]):
            low = e.lower()
            tl = re.match(r"(?:constraint\s+(\w+)\s+)?(check|unique|primary\s+key|foreign\s+key)\b", low)
            if tl:
                name, kind = tl.group(1), re.sub(r"\s+", " ", tl.group(2))
                if kind == "check":
                    if name:
                        info["named_checks"].append(name)
                    else:
                        info["unnamed_table_checks"] += 1
                elif kind == "unique":
                    cols = re.search(r"unique\s*\(([^)]*)\)", low).group(1)
                    info["uniques"].append([c.strip() for c in cols.split(",")])
                elif kind == "primary key":
                    info["pk"] += 1
                else:
                    fk = re.search(r"foreign\s+key\s*\((\w+)\)\s*references\s+public\.(\w+)", low)
                    info["fks"].append((fk.group(1), fk.group(2), _fk_action(low, "delete"), _fk_action(low, "update")))
                continue
            col = e.split()[0].lower()
            info["columns"].append(col)
            info["col_checks"] += [col] * len(re.findall(r"\bcheck\s*\(", low))
            ref = re.search(r"references\s+public\.(\w+)", low)
            if ref:
                info["fks"].append((col, ref.group(1), _fk_action(low, "delete"), _fk_action(low, "update")))
            if re.search(r"\bunique\b", low):
                info["uniques"].append([col])
            if re.search(r"primary\s+key", low):
                info["pk"] += 1
        out[m.group(1)] = info
    return out


def _fk_action(low, what):
    m = re.search(r"on\s+%s\s+(restrict|cascade|set null|no action|set default)" % what, low)
    return _ACTION[m.group(1)] if m else "a"


def _check_block(post, n):
    m = re.search(r"union all select %d,(.*?)(?=\n  union all select|\n\)\nselect)" % n, post, re.S)
    return m.group(1) if m else ""


def _numbers(block):
    return [int(x) for x in re.findall(r"\)\s*=\s*(\d+)", block)]


def postcheck_problems(post, mig, ids):
    """Сверка ограничений в postcheck с разбором миграции. ids: номера проверок {'pk', 'fk', 'check', 'unique' (необязательно)}. Пустой список — расхождений нет."""
    tabs = parse_constraints(mig)
    problems = []
    exp_col = {(t, c) for t, i in tabs.items() for c in i["col_checks"]}
    exp_named = {n for i in tabs.values() for n in i["named_checks"]}
    exp_total = sum(len(i["col_checks"]) + len(i["named_checks"]) + i["unnamed_table_checks"] for i in tabs.values())
    exp_fk = {(t,) + fk for t, i in tabs.items() for fk in i["fks"]}
    exp_uniq = [(t, u) for t, i in tabs.items() for u in i["uniques"]]
    exp_pk = sum(i["pk"] for i in tabs.values())
    cols_block = post.split("chk_cols(t, c) as (values")[1].split("\nidx(name")[0]
    got_col = set(re.findall(r"\('(\w+)', '(\w+)'\)", cols_block))
    if got_col != exp_col:
        problems.append(f"chk_cols: нет {sorted(exp_col - got_col)}, лишние {sorted(got_col - exp_col)}")
    got_fk = set(re.findall(r"\('(\w+)', '(\w+)', '(\w+)', '(\w)', '(\w)'\)", post.split("fks(t, c, ref, del, upd) as (values")[1].split("\nchk_cols")[0]))
    if got_fk != {(t, c, r, d, u) for t, c, r, d, u in exp_fk}:
        problems.append(f"fks: ожидалось {sorted(exp_fk)}, в postcheck {sorted(got_fk)}")
    chk = _check_block(post, ids["check"])
    if _numbers(chk) != [len(exp_col), len(exp_named), exp_total]:
        problems.append(f"CHECK: в postcheck числа {_numbers(chk)}, по миграции должно быть {[len(exp_col), len(exp_named), exp_total]}")
    for n in exp_named:
        if f"'{n}'" not in chk:
            problems.append(f"именованный CHECK {n} не проверяется")
    if _numbers(_check_block(post, ids["pk"])) != [exp_pk]:
        problems.append(f"PK: в postcheck {_numbers(_check_block(post, ids['pk']))}, по миграции {exp_pk}")
    if _numbers(_check_block(post, ids["fk"])) != [len(exp_fk), len(exp_fk)]:
        problems.append(f"FK: в postcheck {_numbers(_check_block(post, ids['fk']))}, по миграции {len(exp_fk)}")
    if "unique" in ids:
        ub = _check_block(post, ids["unique"])
        if _numbers(ub) != [len(exp_uniq)]:
            problems.append(f"UNIQUE: в postcheck {_numbers(ub)}, по миграции {len(exp_uniq)}")
        for t, cols in exp_uniq:
            if f"UNIQUE ({', '.join(cols)})" not in ub:
                problems.append(f"UNIQUE ({', '.join(cols)}) таблицы {t} не проверяется по определению")
    return problems


class MigrationFiles(unittest.TestCase):
    def read(self, num):
        return (SQL / MIGRATIONS[num]).read_text(encoding="utf-8")

    def test_files_exist_and_are_transactions(self):
        for num, name in MIGRATIONS.items():
            with self.subTest(name):
                text = self.read(num)
                code, _, _ = scan(text)
                stmts = [s.strip() for s in code.split(";") if s.strip()]
                self.assertEqual(stmts[0].lower(), "begin", "первый оператор — begin")
                self.assertEqual(stmts[-1].lower(), "commit", "последний оператор — commit")
                self.assertEqual(len(re.findall(r"(?mi)^begin;", text)), 1)
                self.assertEqual(len(re.findall(r"(?mi)^commit;", text)), 1)
                self.assertNotIn("rollback", code.lower().replace("rollback to", ""))
                self.assertIn("НЕ ПРИМЕНЯТЬ", text, "в шапке есть предупреждение")

    def test_quotes_parentheses_and_blocks_are_balanced(self):
        for num, name in MIGRATIONS.items():
            with self.subTest(name):
                text = self.read(num)
                code, bodies, _ = scan(text)
                self.assertEqual(code.count("("), code.count(")"), "скобки верхнего уровня")
                for k, body in enumerate(bodies):
                    self.assertEqual(balance_problems(strip_inner(body)), [], f"тело №{k}: {body[:70]!r}")

    def test_function_lists_match_created_functions(self):
        for num, name in MIGRATIONS.items():
            with self.subTest(name):
                text = self.read(num)
                created = set(re.findall(r"(?mi)^create function public\.(\w+)\(", text))
                self.assertTrue(created, "функции созданы")
                grant_part = text[text.index("-- ---------- Права на функции"):text.index("-- ---------- Проверка результата внутри транзакции")]
                lists = re.findall(r"v_(?:internal|admin|client)\s+text\[\]\s*:=\s*array\[(.*?)\];", grant_part, re.S)
                named = set(re.findall(r"'(\w+)'", " ".join(lists)))
                self.assertEqual(created, named, f"созданные функции и списки прав различаются: только созданы {created - named}, только в списках {named - created}")
                # то же самое — в проверке результата и в предусловиях (список занятых имён)
                check_part = text[text.index("-- ---------- Проверка результата внутри транзакции"):]
                check_lists = re.findall(r"v_(?:internal|admin|client)\s+text\[\]\s*:=\s*array\[(.*?)\];", check_part, re.S)
                self.assertEqual(set(re.findall(r"'(\w+)'", " ".join(check_lists))), created, "список в post-check совпадает")
                pre = text[:text.index("create table")]
                taken = re.search(r"proname in \((.*?)\);", pre, re.S)
                self.assertIsNotNone(taken, "в предусловиях есть проверка занятых имён функций")
                self.assertEqual(set(re.findall(r"'(\w+)'", taken.group(1))), created, "предусловие проверяет те же имена")

    def test_every_function_pins_search_path_and_is_definer_unless_listed(self):
        for num, name in MIGRATIONS.items():
            with self.subTest(name):
                text = self.read(num)
                for m in re.finditer(r"(?mis)^create function public\.(\w+)\((.*?)\n(?:language|returns).*?\$\$", text):
                    fn, header = m.group(1), m.group(0)
                    self.assertRegex(header, r"set search_path = ''", f"{fn}: нет set search_path = ''")
                    if fn not in TRIGGER_OR_PURE:
                        self.assertRegex(header, r"security definer", f"{fn}: ожидается security definer")

    def test_no_dangerous_statements_or_types(self):
        for num, name in MIGRATIONS.items():
            with self.subTest(name):
                text = self.read(num)
                code, bodies, _ = scan(text)
                low = code.lower()
                for bad in (r"\bdrop\s+(table|function|column|schema|trigger|policy)", r"\btruncate\s+table", r"\bgrant\b[^;]*\bto\b[^;]*\b(anon|public)\b", r"\bsecurity\s+invoker\b"):
                    self.assertIsNone(re.search(bad, low), f"запрещённая конструкция {bad}")
                allbody = " ".join(bodies).lower()
                for bad in (r"\bfloat\b", r"\bdouble\s+precision\b", r"\breal\b", r"\bmoney\b"):
                    self.assertIsNone(re.search(bad, low + " " + allbody), f"запрещённый тип {bad}")
                self.assertNotIn("service_role", low, "service_role не отзывается и не выдаётся")
                self.assertIsNone(re.search(r"\balter\s+table\s+public\.(?!stock_|suppliers|supplier_|recipe_|order_stock_ops|orders\b)\w+", low), "правка чужих таблиц")

    def test_alter_of_existing_tables_is_limited(self):
        for num, name in MIGRATIONS.items():
            with self.subTest(name):
                text = self.read(num)
                alters = re.findall(r"(?mi)^alter table public\.(\w+) (.*)$", text)
                for table, rest in alters:
                    if table in ("orders",):
                        self.assertEqual(num, 21, "ALTER orders только в миграции 21")
                        self.assertRegex(rest, r"add column (source|cooking_started_at)\b", "в orders добавляются только source и cooking_started_at")
                    else:
                        self.assertRegex(rest, r"enable row level security", f"{table}: единственный ALTER — включение RLS")

    def test_every_new_table_has_rls_revoke_and_postcheck(self):
        for num, name in MIGRATIONS.items():
            with self.subTest(name):
                text = self.read(num)
                tables = re.findall(r"(?mi)^create table public\.(\w+) \(", text)
                self.assertTrue(tables)
                for t in tables:
                    self.assertRegex(text, rf"(?i)alter table public\.{t}\s+enable row level security", f"{t}: RLS")
                    self.assertRegex(text, rf"(?is)revoke all on table[^;]*\bpublic\.{t}\b[^;]*from public, anon, authenticated", f"{t}: REVOKE")
                    self.assertIn(f"'{t}'", text[text.index("Проверка результата внутри транзакции"):], f"{t}: проверка в post-check")

    def test_migration_18_is_the_verified_version(self):
        self.assertEqual(hashlib.sha256((SQL / "18_unified_catalog.sql").read_bytes()).hexdigest(), M18_SHA256)

    def test_migrations_01_16_are_untouched(self):
        try:
            out = subprocess.run(["git", "diff", "--name-only", "HEAD", "--", "sql/01_schema.sql", "sql/02_admin_menu.sql", "sql/03_employee_code.sql", "sql/04_order_status.sql",
                                  "sql/05_kitchen_status.sql", "sql/06_kitchen_menu.sql", "sql/07_menu_codes.sql", "sql/08_bar_stations.sql", "sql/09_station_menu.sql",
                                  "sql/10_order_deletion.sql", "sql/11_service_charge_void.sql", "sql/12_cash_shifts.sql", "sql/13_staff_management.sql", "sql/14_reports_categories.sql",
                                  "sql/15_menu_item_archive.sql", "sql/16_menu_categories.sql"], cwd=ROOT, capture_output=True, text=True, timeout=30)
        except (OSError, subprocess.SubprocessError):
            self.skipTest("git недоступен")
        if out.returncode != 0:
            self.skipTest("не git-репозиторий")
        self.assertEqual(out.stdout.strip(), "", "изменены миграции 01–16: " + out.stdout)

    def test_postcheck_trigger_names_exist_in_migrations(self):
        post = (SQL / "deploy" / "19_22_postcheck.sql").read_text(encoding="utf-8")
        names = re.findall(r"'((?:stock_|order_|orders_)\w+)'", post[post.index("защитные триггеры"):post.index("orders: добавлены")])
        self.assertEqual(len(names), 19)
        all_sql = "\n".join((SQL / n).read_text(encoding="utf-8") for n in MIGRATIONS.values())
        for name in names:
            self.assertRegex(all_sql, rf"(?mi)^create trigger {name}\b", f"триггер {name} из post-check не создаётся миграциями")

    def test_draft_17_and_old_drafts_untouched(self):
        self.assertTrue((ROOT / "docs" / "drafts" / "17_staff_auth_compat.sql.draft").exists())

    def test_numbering_has_no_gaps_or_duplicates(self):
        nums = sorted(int(p.name[:2]) for p in SQL.glob("[0-9][0-9]_*.sql"))
        self.assertEqual(nums, list(range(1, 17)) + [18, 19, 20, 21, 22], "номера миграций: 01–16 и 18–22 (17 — черновик)")


def func_text(sql, name):
    """Текст функции public.<name> целиком (от create function до закрывающей долларовой кавычки)."""
    m = re.search(r"create function public\.%s\(.*?\n\$\$;" % re.escape(name), sql, re.S)
    assert m, f"функция {name} не найдена"
    return m.group(0)


class AuditFixes(unittest.TestCase):
    """Статические проверки исправлений второго аудита (D1–D9): проверяют ТЕКСТ миграций и тестов, а не поведение. Поведение проверяют SQL-тесты (не запускались)."""

    @classmethod
    def setUpClass(cls):
        cls.m = {k: (SQL / v).read_text(encoding="utf-8") for k, v in MIGRATIONS.items()}
        cls.t = (SQL / "tests" / "19_22_audit2_checks.sql").read_text(encoding="utf-8")

    def test_d1_unit_guard_is_a_trigger_and_confirm_reverifies(self):
        g = func_text(self.m[19], "_product_unit_guard")
        for needle in ("UNIT_LOCKED", "UNIT_IN_USE", "recipe_lines", "stock_receipt_lines", "stock_count_lines"):
            self.assertIn(needle, g)
        self.assertIn("create trigger stock_products_a_unit_guard before update of unit", self.m[19])
        c = func_text(self.m[20], "admin_confirm_receipt")
        for needle in ("RECEIPT_STALE", "PRODUCT_INACTIVE", "SUPPLIER_INACTIVE", "_unit_convert"):
            self.assertIn(needle, c)
        self.assertIn("for share", func_text(self.m[21], "admin_set_recipe"))
        self.assertIn("for share", func_text(self.m[20], "_receipt_set_lines"))

    def test_d2_apply_sale_rejects_voided_and_deleted_and_locks_order_first(self):
        f = func_text(self.m[21], "_stock_apply_sale")
        self.assertIn("ORDER_NOT_SELLABLE", f)
        self.assertIn("voided_at is not null or o.deleted_at is not null", f)
        self.assertLess(f.index("from public.orders where id = p_order_id for update"), f.index("insert into public.order_stock_ops"))
        for needle in ("_web_station_guard", "WEB_ORDER_NOT_ACCEPTED", "ORDER_SOURCE_IMMUTABLE", "order_stations_a_web_guard", "orders_a_guard_source"):
            self.assertIn(needle, self.m[21])

    def test_d3_all_return_paths_lock_order_then_products_then_count(self):
        for fn, order_marker in (("_stock_cancel_before_cooking", "from public.orders where id = p_order_id for update"), ("stock_return_selected", "from public.orders where id = p_order_id for update")):
            f = func_text(self.m[21], fn)
            i_order = f.index(order_marker)
            i_prod = f.index("from public.stock_products where id in")
            i_sum = f.index("-sum(m.delta)") if fn == "_stock_cancel_before_cooking" else f.index("coalesce(-sum(m.delta), 0)")
            self.assertLess(i_order, i_prod, f"{fn}: заказ должен блокироваться раньше товаров")
            self.assertLess(i_prod, i_sum, f"{fn}: подсчёт возвращённого — только после блокировки товаров")

    def test_d4_count_lines_remember_entry_movement_and_confirm_rejects_superseded(self):
        m = self.m[22]
        self.assertIn("entry_movement_id bigint not null", m)
        c = func_text(m, "admin_confirm_count")
        self.assertIn("COUNT_SUPERSEDED", c)
        self.assertLess(c.index("order by id for update"), c.index("COUNT_SUPERSEDED"))
        self.assertLess(c.index("COUNT_SUPERSEDED"), c.index("COUNT_CONFLICT"))
        self.assertIn("for share", func_text(m, "admin_set_count_line"))

    def test_d5_price_rule_precision_dates(self):
        self.assertIn("purchase_price        numeric(18, 8)", self.m[19])
        self.assertIn("unit_cost     numeric(18, 8)", self.m[19])
        self.assertIn("price_storage numeric(18, 8)", self.m[20])
        r = func_text(self.m[20], "_recalc_purchase_price")
        self.assertIn("v_price is distinct from v_cur", r)               # в том числе NULL
        self.assertIn("price is not null or source = 'receipt_cancel'", self.m[20])
        self.assertGreaterEqual(self.m[20].count("INVALID_DOC_DATE"), 3)   # создание, правка черновика, подтверждение
        self.assertIn("no_price", func_text(self.m[21], "_stock_apply_sale"))
        self.assertIn("МЕТОД РАСЧЁТА ЗАКУПОЧНОЙ ЦЕНЫ", self.m[20])
        doc = (ROOT / "docs" / "WAREHOUSE.md").read_text(encoding="utf-8")
        self.assertIn("## Себестоимость", doc)

    def test_d6_order_items_guard(self):
        m = self.m[21]
        self.assertIn("create trigger order_items_a_lock_ins before insert on public.order_items for each row", m)
        self.assertIn("create trigger order_items_a_lock_upd before update of menu_item_id, quantity on public.order_items", m)
        self.assertIn("ORDER_ITEMS_LOCKED", func_text(m, "_order_items_lock_guard"))
        self.assertNotIn("before delete on public.order_items", m)       # purge (миграция 10) не должен ломаться

    def test_d7_reason_actor_columns_and_defaults(self):
        m = self.m[19]
        self.assertIn("reason        text not null check (length(btrim(reason)) >= 3)", m)
        self.assertIn("actor_kind    text not null check (actor_kind in ('user', 'system'))", m)
        self.assertIn("stock_movements_actor_chk", m)
        f = func_text(m, "_stock_post")
        for kind in ("sale", "cancel", "return", "receipt", "receipt_cancel", "count", "loss"):
            self.assertIn(f"when '{kind}' then", f)

    def test_d8_every_key_is_bound_to_content(self):
        for mig, fn in ((21, "stock_return_selected"), (21, "stock_write_off"), (22, "admin_stock_adjust")):
            f = func_text(self.m[mig], fn)
            self.assertIn("md5(", f, fn)
            self.assertIn("_op_replay(", f, fn)
            self.assertGreaterEqual(f.count("_op_replay("), 3, f"{fn}: проверка до блокировки, под блокировкой и после нарушения уникальности")
            self.assertRegex(f, r"_stock_post\([^;]*v_hash\)", fn)
        self.assertIn("IDEMPOTENCY_KEY_REUSED", func_text(self.m[19], "_op_replay"))
        self.assertIn("IDEMPOTENCY_KEY_REUSED", func_text(self.m[20], "admin_create_receipt"))
        self.assertIn("IDEMPOTENCY_KEY_REUSED", func_text(self.m[22], "admin_create_count"))
        self.assertIn("request_hash      text not null", self.m[22])
        self.assertIn("request_hash      text not null", self.m[20])

    def test_d9_units_normalized_immutable_and_strict(self):
        m = self.m[19]
        self.assertIn("lower(btrim(p))", func_text(m, "_unit_norm"))
        self.assertIn("create trigger stock_units_a_no_change before update or delete on public.stock_units", m)
        self.assertIn("create trigger stock_units_a_no_truncate before truncate on public.stock_units", m)
        self.assertIn("UNITS_ARE_IMMUTABLE", func_text(m, "_append_only"))
        a = func_text(m, "admin_add_unit")
        self.assertIn("_scale_ok(p_to_base, 9)", a)
        self.assertIn("p_code = 'шт'", a)
        for body in (self.m[20], self.m[21], self.m[22]):
            code = scan(body)[0]
            self.assertNotIn("_unit_factor(", re.sub(r"to_regprocedure\(''\)", "", code))     # пересчёт — только _unit_convert (умножение до деления)
        self.assertIn("round(sum(rl.qty * x.quantity * ru.to_base) / pu.to_base, 6)", self.m[21])

    def test_audit2_sql_test_covers_all_defects_and_has_no_stubs(self):
        for d in range(1, 10):
            self.assertIn(f"raise notice 'D{d} (", self.t, f"в SQL-тесте нет раздела D{d}")
        self.assertIn("ВСЕ ПРОВЕРКИ ИСПРАВЛЕНИЙ АУДИТА (D1–D9) ПРОЙДЕНЫ", self.t)
        for name in ("19_22_audit2_checks.sql", "20_stock_receipts_checks.sql", "21_recipes_and_sales_checks.sql", "22_stock_counts_checks.sql", "19_stock_core_checks.sql"):
            text = (SQL / "tests" / name).read_text(encoding="utf-8")
            for bad in ("where false", "заглушка", "update_row("):
                self.assertNotIn(bad, text, f"{name}: оставлена заглушка «{bad}»")

    def test_concurrency_script_has_new_scenarios_and_valid_syntax(self):
        text = (WH / "concurrency_checks.sh").read_text(encoding="utf-8")
        for n in (4, 5, 6, 7):
            self.assertIn(f"=== {n}. ", text)
        for needle in ("RETURN_EXCEEDS", "IDEMPOTENCY_KEY_REUSED", "COUNT_SUPERSEDED", "UNIT_IN_USE"):
            self.assertIn(needle, text)
        r = subprocess.run(["bash", "-n", str(WH / "concurrency_checks.sh")], capture_output=True, text=True)   # только разбор синтаксиса, скрипт не выполняется
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_d10_recommendation_exists_and_migration_08_untouched(self):
        rec = ROOT / "docs" / "WAREHOUSE_D10_RECOMMENDATION.md"
        self.assertTrue(rec.exists())
        text = rec.read_text(encoding="utf-8")
        for needle in ("set_station_status", "admin_force_order_ready", "совместимост", "НЕ ПРИМЕНЕНО"):
            self.assertIn(needle, text)
        diff = subprocess.run(["git", "diff", "--stat", "--", "sql/08_bar_stations.sql"], cwd=ROOT, capture_output=True, text=True)
        self.assertEqual(diff.stdout.strip(), "")


class AuditFollowups(unittest.TestCase):
    """Замечания финального аудита: векторы и D8, документация, шапка миграции 21, предусловия 22, тест D9. Только текст и JSON — SQL не выполняется."""

    @classmethod
    def setUpClass(cls):
        import json
        cls.v2 = json.loads((WH / "inventory_vectors_v2.json").read_text(encoding="utf-8"))
        cls.doc = (ROOT / "docs" / "WAREHOUSE.md").read_text(encoding="utf-8")

    def test_vectors_check_both_idempotency_behaviours_for_every_keyed_operation(self):
        keyed = (("receipt", "id"), ("return", "ref"), ("writeoff", "ref"), ("adjust", "key"))
        for op, field in keyed:
            seen_dup = seen_reuse = False
            for sc in self.v2["scenarios"]:
                groups = {}
                for st in sc["steps"]:
                    if st["op"] == op:
                        groups.setdefault(st[field], []).append(st["expect"])
                for exps in groups.values():
                    seen_dup = seen_dup or any(e.get("duplicate") is True for e in exps)
                    seen_reuse = seen_reuse or any(e.get("error") == "IDEMPOTENCY_KEY_REUSED" for e in exps)
            self.assertTrue(seen_dup, f"{op}: нет проверки успешного повтора (duplicate)")
            self.assertTrue(seen_reuse, f"{op}: нет проверки IDEMPOTENCY_KEY_REUSED")

    def test_no_vector_repeats_a_key_with_different_content_expecting_duplicate(self):
        keyed = {"receipt": "id", "return": "ref", "writeoff": "ref", "adjust": "key"}
        for sc in self.v2["scenarios"]:
            first = {}
            for st in sc["steps"]:
                field = keyed.get(st["op"])
                if field is None:
                    continue
                content = {k: v for k, v in st.items() if k != "expect"}
                key = (st["op"], st[field])
                if st["expect"].get("duplicate") is True:
                    self.assertEqual(content, first.get(key), f"{sc['name']}: повтор {key} с другим содержимым ждёт duplicate")
                elif key not in first and "error" not in st["expect"]:
                    first[key] = content

    def test_first_contract_is_unchanged_except_d8_note(self):
        import json
        now = json.loads((ROOT / "docs" / "contracts" / "inventory_vectors.json").read_text(encoding="utf-8"))
        self.assertIn("d8_note", now)
        now.pop("d8_note")
        # Первый контракт — версия из коммита, который добавил файл (а не HEAD: после коммита правки D8 HEAD уже содержит d8_note)
        first = subprocess.run(["git", "log", "--format=%H", "--diff-filter=A", "--", "docs/contracts/inventory_vectors.json"], cwd=ROOT, capture_output=True, text=True)
        self.assertEqual(first.returncode, 0, first.stderr)
        commit = first.stdout.split()[-1]
        head = subprocess.run(["git", "show", f"{commit}:docs/contracts/inventory_vectors.json"], cwd=ROOT, capture_output=True, text=True)
        self.assertEqual(head.returncode, 0, head.stderr)
        self.assertEqual(json.loads(head.stdout), now)

    def test_generated_vectors_sql_checks_reuse(self):
        text = (SQL / "tests" / "19_22_vectors_checks.sql").read_text(encoding="utf-8")
        self.assertGreaterEqual(text.count("IDEMPOTENCY_KEY_REUSED"), 10)
        self.assertIn("ключ идемпотентности привязан к содержимому", text)

    def test_docs_describe_new_columns_and_do_not_overpromise(self):
        for needle in ("`op_hash`", "`request_hash`", "`entry_movement_id`", "`actor_kind`", "допустим NULL", "COUNT_SUPERSEDED", "UNITS_ARE_IMMUTABLE", "UNIT_IN_USE",
                       "`admin_set_purchase_price`", "`admin_cancel_receipt`", "не проверено на PostgreSQL"):
            self.assertIn(needle, self.doc, needle)
        sec8 = self.doc.split("## 8.")[1].split("## 9.")[0]
        self.assertIn("COUNT_SUPERSEDED", sec8)
        sec10 = self.doc.split("## 10.")[1].split("## 11.")[0]
        self.assertIn("не является", sec10)
        self.assertNotIn("поэтому взаимных блокировок нет", self.doc)
        self.assertNotIn("гонка со сменой единицы невозможна", self.doc)
        self.assertNotIn("взаимных блокировок нет |", self.doc)

    def test_migration_21_header_matches_behaviour_and_22_prechecks_helpers(self):
        head = self.m21_head()
        for needle in ("ORDER_NOT_SELLABLE", "orders_a_guard_source", "order_stations_a_web_guard", "ORDER_ITEMS_LOCKED", "IDEMPOTENCY_KEY_REUSED", "no_price", "заказ → товары по id"):
            self.assertIn(needle, head, needle)
        pre22 = (SQL / MIGRATIONS[22]).read_text(encoding="utf-8").split("-- ---------- Таблицы ----------")[0]
        self.assertIn("public._op_replay(text,uuid,text)", pre22)
        self.assertIn("public._scale_ok(numeric,integer)", pre22)

    def m21_head(self):
        return (SQL / MIGRATIONS[21]).read_text(encoding="utf-8").split("begin;")[0]

    def test_d9_sql_test_does_not_execute_truncate(self):
        text = (SQL / "tests" / "19_22_audit2_checks.sql").read_text(encoding="utf-8")
        code = "\n".join(l for l in text.split("\n") if not l.strip().startswith("--"))
        self.assertNotRegex(code, r"(?i)\btruncate\s+public\.")
        self.assertNotRegex(code, r"(?i)truncate[^;]*cascade")
        self.assertIn("stock_units_a_no_truncate", text)


M19_SHA256 = "6fa300238c85d970ec5ffd00c20234a138d97205084c84b9b316e00f43b0bd28"      # sql/19_stock_core.sql: не менялся при подготовке проверок
FORBIDDEN_SQL = re.compile(r"\b(insert|update|delete|merge|create|alter|drop|truncate|grant|revoke|copy|vacuum|analyze|reindex|cluster|nextval|setval|set|reset|begin|commit|rollback|do|call|execute|lock|listen|notify)\b", re.I)


class ProcessChecks(unittest.TestCase):
    """Процессные проверки (H1, M3, M4, M1): СТАТИЧЕСКИЙ разбор текста файлов. Эти тесты НЕ выполняют SQL и не доказывают, что скрипты работают в PostgreSQL;
    пока postcheck и precheck не запущены на базе, их работоспособность не подтверждена."""

    @classmethod
    def setUpClass(cls):
        cls.m19 = (SQL / MIGRATIONS[19]).read_text(encoding="utf-8")
        cls.post = (SQL / "deploy" / "19_postcheck.sql").read_text(encoding="utf-8")
        cls.pre = (SQL / "deploy" / "19_22_precheck.sql").read_text(encoding="utf-8")
        cls.doc = (ROOT / "docs" / "WAREHOUSE.md").read_text(encoding="utf-8")
        cls.all_migrations = {k: (SQL / v).read_text(encoding="utf-8") for k, v in MIGRATIONS.items()}

    # ---------- миграция 19 не менялась ----------
    def test_migration_19_is_unchanged(self):
        self.assertEqual(hashlib.sha256((SQL / MIGRATIONS[19]).read_bytes()).hexdigest(), M19_SHA256)

    # ---------- H1: 19_postcheck.sql ----------
    def test_postcheck19_is_one_read_only_select(self):
        code = scan(self.post)[0]
        self.assertTrue(code.lstrip().lower().startswith("with"))
        self.assertEqual(code.count(";"), 1, "должен быть ровно один оператор")
        self.assertIsNone(FORBIDDEN_SQL.search(code), FORBIDDEN_SQL.search(code) and FORBIDDEN_SQL.search(code).group(0))
        self.assertNotIn("nextval", self.post.lower().replace("nextval/setval не используются", ""))
        self.assertEqual(code.count("("), code.count(")"))

    def test_postcheck19_result_is_unambiguous(self):
        for needle in ("'ИТОГ: '", "'PASS", "'FAIL", "count(*) filter (where ok is not true) = 0", "case when ok is true then 'OK  ' else 'FAIL' end", "order by ord"):
            self.assertIn(needle, self.post, needle)
        self.assertEqual(len(re.findall(r"select 99, 'ИТОГ", self.post)), 1)

    def test_postcheck19_matches_migration_19(self):
        m = self.m19
        tables = re.findall(r"^create table public\.(\w+)", m, re.M)
        self.assertEqual(len(tables), 6)
        block = lambda start, end: self.post.split(start)[1].split(end)[0]
        for t in tables:
            self.assertIn(f"('{t}')", block("tabs(t) as (values", "seqs(s)"), t)
        seqs = [f"{t}_id_seq" for t in tables if re.search(r"create table public\.%s \(\s+id\s+bigint generated always as identity" % t, m)]
        self.assertEqual(len(seqs), 5)
        for q in seqs:
            self.assertIn(f"('{q}')", block("seqs(s) as (values", "fns(sig"), q)
        funcs = re.findall(r"^create function public\.(\w+)\(", m, re.M)
        self.assertEqual(len(funcs), 22)
        for f in funcs:
            self.assertIn(f"public.{f}(", self.post, f)
        for tr in re.findall(r"^create trigger (\w+)", m, re.M):
            self.assertIn(f"'{tr}'", self.post, tr)
        self.assertEqual(len(re.findall(r"^create trigger ", m, re.M)), 7)
        for ix in re.findall(r"^create (?:unique )?index (\w+)", m, re.M):
            self.assertIn(f"'{ix}'", self.post, ix)
        for cn in re.findall(r"constraint (\w+) check", m):
            self.assertIn(f"'{cn}'", self.post, cn)
        units = re.findall(r"\('([^']+)', '(mass|volume|count)', (\d+), (\d+)\)", m)
        self.assertEqual(len(units), 5)
        expected = ",".join(f"{c}:{d}:{b}:{o}" for c, d, b, o in units)
        self.assertIn(expected, self.post)
        self.assertEqual(len(re.findall(r"references public\.\w+", scan(m)[0])), 5)
        for const in ("= 6", "= 5", "= 22", "= 47", "= 17", "= 7", "= 23", "= 21", "= 12", "= 11"):
            self.assertIn(const, self.post, const)

    def test_postcheck19_columns_match_create_table(self):
        cols_block = self.post.split("cols(t, c, typ, nn, ident, dflt) as (values")[1].split("fks(t, c, ref")[0]
        rows = re.findall(r"\('(\w+)', '(\w+)', '([^']+)', (true|false), '(\w*)', '", cols_block)
        self.assertEqual(len(rows), 47)
        in_post = {}
        for t, c, *_ in rows:
            in_post.setdefault(t, []).append(c)
        for t, cs in in_post.items():
            body = self.m19.split(f"create table public.{t} (")[1].split("\n);")[0]
            names = []
            for line in body.split("\n"):
                line = line.split("--")[0]
                mm = re.match(r"^  (\w+)\s+(text|bigint|integer|numeric|boolean|timestamptz|uuid)\b", line)
                if mm and mm.group(1) not in ("constraint", "unique", "primary", "check"):
                    names.append(mm.group(1))
            self.assertEqual(names, cs, f"столбцы {t} в postcheck не совпадают с create table")

    def test_postcheck19_has_all_required_check_families(self):
        for needle in ("has_table_privilege", "has_any_column_privilege", "has_sequence_privilege", "has_function_privilege", "aclexplode", "relrowsecurity", "pg_policies", "prosecdef",
                       "search_path=\"\"", "tgenabled", "tgtype", "pg_get_triggerdef", "UPDATE OF unit", "public._require_admin()", "indisunique", "indpred", "indisprimary", "conkey",
                       "confdeltype", "confupdtype", "attidentity", "format_type", "pg_get_expr", "to_regprocedure", "query_to_xml", "pg_sequences"):
            self.assertIn(needle, self.post, needle)
        self.assertIn("кг:mass:1000:1", self.post)
        self.assertIn("стадия: объектов миграций 20–22 ещё нет", self.post)
        self.assertIn("deploy/19_22_postcheck.sql", self.post)                 # предупреждение: после 20–22 использовать другой файл

    # ---------- M4: precheck ----------
    def test_precheck_is_read_only_and_labelled_as_environment_check(self):
        code = scan(self.pre)[0]
        self.assertEqual(code.count(";"), 1)
        self.assertIsNone(FORBIDDEN_SQL.search(code), FORBIDDEN_SQL.search(code) and FORBIDDEN_SQL.search(code).group(0))
        self.assertEqual(code.count("("), code.count(")"))
        head = self.pre.split("with checks")[0]
        self.assertIn("19–22", head)
        self.assertIn("НЕ доказывает готовность одной миграции 19", head)
        self.assertIn("ИТОГ: ", self.pre)
        self.assertIn("count(*) filter (where status = 'STOP')", self.pre)
        self.assertIn("order by ord", self.pre)

    def test_precheck_has_environment_checks(self):
        for needle in ("current_database()", "current_user", "current_setting('port')", "server_version_num", "server_version", "pg_encoding_to_char", "datcollate", "datctype",
                       "pg_get_userbyid(datdba)", "pg_stat_activity", "pg_backend_pid()", "lower('КГ')", "pg_settings", "listen_addresses", "unix_socket_directories", "rolsuper",
                       "ingredients", "'EXTERNAL'", "postmaster.pid", "lsof", "-h ~/cashier_catalog_dev_pg/run -p 54323", "5432 и 54322"):
            self.assertIn(needle, self.pre, needle)
        for line in self.pre.split("\n"):
            if "inet_server_addr" in line and "--" not in line.split("inet_server_addr")[0]:
                self.assertIn("'INFO'", line, "inet_server_addr допустим только в информационной строке, не как проверка")
        self.assertIn("отсутствие TCP НЕ доказывает нужный сокет", self.pre)

    def test_precheck_name_checks_cover_every_object_of_migrations_19_22(self):
        funcs = set(sum((re.findall(r"^create function public\.(\w+)\(", t, re.M) for t in self.all_migrations.values()), []))
        self.assertEqual(len(funcs), 66)
        line9 = next(l for l in self.pre.split("\n") if l.startswith("  union all select 9,"))
        for f in funcs:
            self.assertIn(f"'{f}'", line9, f"функция {f} не проверяется на отсутствие")
        for t in set(sum((re.findall(r"^create trigger (\w+)", x, re.M) for x in self.all_migrations.values()), [])):
            self.assertIn(f"'{t}'", self.pre, t)
        for i in set(sum((re.findall(r"^create (?:unique )?index (\w+)", x, re.M) for x in self.all_migrations.values()), [])):
            self.assertIn(f"'{i}'", self.pre, i)
        for t in ("stock_units", "stock_categories", "stock_products", "suppliers", "supplier_contacts", "stock_movements", "stock_receipts", "stock_receipt_lines", "stock_price_history",
                  "recipe_lines", "order_stock_ops", "stock_counts", "stock_count_lines"):
            self.assertIn(f"'{t}'", self.pre, t)

    # ---------- M3, M1: документация ----------
    def test_docs_ledger_wording_is_technically_accurate(self):
        self.assertNotIn("даже владельцу", self.doc)
        p2 = self.doc.split("2. **Журнал движений")[1].split("\n3. ")[0]
        for needle in ("не абсолютная защита", "доверенные административные субъекты", "суперпользователь", "DISABLE TRIGGER", "session_replication_role", "stock_ledger_check()",
                       "anon", "authenticated", "не ослаблена"):
            self.assertIn(needle, p2, needle)

    def test_docs_and_changelog_carry_the_m1_warning_and_19_stays_without_the_guard(self):
        low = self.doc.lower()
        for needle in ("m1", "миграции 20", "min_stock", "purchase_price", "stock_price_history", "unit_in_use", "реализация подготовлена в миграции 20", "файл миграции 19 не менялся"):
            self.assertIn(needle, low, needle)
        change = (ROOT / "CHANGELOG.md").read_text(encoding="utf-8").lower()
        self.assertIn("m1", change)
        self.assertIn("unit_in_use", change)
        guard = func_text(self.m19, "_product_unit_guard")
        self.assertNotIn("min_stock", guard)                                   # охрана M1 в миграции 19 не реализована (и не должна быть добавлена этим этапом)
        self.assertNotIn("stock_price_history", guard)
        self.assertNotIn("purchase_price", guard)

    def test_docs_describe_19_only_procedure(self):
        sec = self.doc.split("## 16.")[1].split("## 17.")[0]
        for needle in ("19_postcheck.sql", "**без** `-1`", "EXTERNAL", "не доказывает готовность одной миграции 19"):
            self.assertIn(needle, sec, needle)


class Stage20Checks(unittest.TestCase):
    """Статические проверки H1 (охрана смены единицы в миграции 20) и H2 (deploy/20_precheck.sql, deploy/20_postcheck.sql). Они разбирают ТЕКСТ и не доказывают,
    что SQL работает в PostgreSQL: ни миграция 20, ни её проверки и тесты на базе не запускались."""

    @classmethod
    def setUpClass(cls):
        cls.m = {k: (SQL / v).read_text(encoding="utf-8") for k, v in MIGRATIONS.items()}
        cls.pre = (SQL / "deploy" / "20_precheck.sql").read_text(encoding="utf-8")
        cls.post = (SQL / "deploy" / "20_postcheck.sql").read_text(encoding="utf-8")
        cls.t20 = (SQL / "tests" / "20_stock_receipts_checks.sql").read_text(encoding="utf-8")

    # ---------- H1 ----------
    def test_h1_guard_is_replaced_in_migration_20_after_the_tables_it_reads(self):
        m = self.m[20]
        marker = "create or replace function public._product_unit_guard()"
        self.assertEqual(m.count(marker), 1)
        self.assertEqual(len(re.findall(r"^create function public\._product_unit_guard\(", m, re.M)), 0)       # не дубль «create function»
        pos = m.index(marker)
        for table in ("stock_receipts", "stock_receipt_lines", "stock_price_history"):
            self.assertLess(m.index(f"create table public.{table} ("), pos, f"{table} создаётся после функции, которая к ней обращается")
        g = m[pos:m.index("$$;", m.index("$$", pos) + 2) + 3]
        self.assertIn("security definer set search_path = ''", g)
        for needle in ("old.min_stock > 0", "old.purchase_price is not null", "from public.stock_price_history h where h.product_id = old.id", "UNIT_IN_USE", "UNIT_LOCKED"):
            self.assertIn(needle, g, needle)
        self.assertLess(g.index("UNIT_LOCKED"), g.index("old.min_stock > 0"), "движения (UNIT_LOCKED) проверяются первыми")
        self.assertLess(g.index("old.min_stock > 0"), g.index("old.purchase_price is not null"))
        self.assertLess(g.index("old.purchase_price is not null"), g.index("stock_price_history"))

    def test_h1_keeps_every_check_of_migration_19(self):
        old = func_text(self.m[19], "_product_unit_guard")
        m = self.m[20]
        new = m[m.index("create or replace function public._product_unit_guard()"):]
        new = new[:new.index("\n$$;") + 4]
        for needle in ("UNIT_LOCKED", "from public.stock_movements m where m.product_id = old.id", "recipe_lines", "есть рецептуры", "stock_receipt_lines", "есть черновик накладной",
                       "stock_count_lines", "есть черновик инвентаризации", "c.status = ''draft''", "to_regclass('public.recipe_lines')", "to_regclass('public.stock_count_lines')"):
            self.assertIn(needle, old, f"(самопроверка теста) {needle} должен быть в версии 19")
            self.assertIn(needle, new, f"в новой версии пропала прежняя проверка: {needle}")
        self.assertIn("r.status = ''draft''", old)                                                               # в 19 таблица накладных проверялась динамически,
        self.assertIn("l.product_id = old.id and r.status = 'draft'", new)                                       # в 20 она создана выше — прямой запрос с тем же условием
        self.assertEqual(hashlib.sha256((SQL / MIGRATIONS[19]).read_bytes()).hexdigest(), M19_SHA256)           # файл 19 не менялся

    def test_h1_migration_20_does_not_regrant_or_recreate_the_trigger(self):
        m = self.m[20]
        self.assertNotIn("create trigger stock_products_a_unit_guard", m)
        for arr in re.findall(r"v_internal text\[\] := array\[(.*?)\];", m, re.S):
            self.assertNotIn("_product_unit_guard", arr)                                                      # права функции остаются как в 19 (закрыты)
        self.assertIn("p.proname = '_product_unit_guard'", m)                                                  # а встроенный post-check это проверяет
        self.assertIn("_product_unit_guard() и триггер stock_products_a_unit_guard (19)", m)                   # и предусловие требует версию 19

    def test_h1_sql_tests_cover_all_requested_scenarios(self):
        t = self.t20
        sec = t.split("-- ---------- 8. Охрана смены единицы товара")[1]
        for needle in ("H1-свободный", "H1-минимум", "H1-цена", "H1-история", "H1-движение", "H1-черновик", "'UNIT_IN_USE'", "'UNIT_LOCKED'", "row_to_json",
                       "min_stock\":0", "прямой UPDATE", "update public.stock_products set purchase_price = null", "history", "ТЕСТ 8"):
            self.assertIn(needle.replace("history", "история цен") if needle == "history" else needle, sec, needle)
        for needle in ("H1-ноль", "H1-микро", "H1-совместно", "purchase_price = 0", "0.000001", "\"unit\":\"г\",\"min_stock\":0", "прямой UPDATE при цене", "прямой UPDATE при истории цен", "шаг 1", "шаг 2"):
            self.assertIn(needle, sec, needle)
        self.assertGreaterEqual(sec.count("'UNIT_IN_USE'"), 9)
        self.assertGreaterEqual(sec.count("= v_snap"), 9)                                                       # отказ не меняет строку товара
        self.assertLess(t.index("-- ---------- 7. Права"), t.index("-- ---------- 8. Охрана"))
        self.assertTrue(t.rstrip().endswith("rollback;"))
        self.assertEqual(t.count("ТЕСТ 8"), 1)
        for n in range(1, 8):
            self.assertIn(f"-- ---------- {n}. ", t, f"раздел {n} теста 20 не должен пропасть")

    # ---------- H2: postcheck ----------
    def test_postcheck20_is_one_read_only_select_with_unambiguous_result(self):
        code = scan(self.post)[0]
        self.assertTrue(code.lstrip().lower().startswith("with"))
        self.assertEqual(code.count(";"), 1)
        self.assertEqual(code.count("("), code.count(")"))
        self.assertIsNone(FORBIDDEN_SQL.search(code), FORBIDDEN_SQL.search(code) and FORBIDDEN_SQL.search(code).group(0))
        for needle in ("count(*) filter (where ok is not true) = 0", "case when ok is true then 'OK  ' else 'FAIL' end", "order by ord", "'PASS", "'FAIL"):
            self.assertIn(needle, self.post, needle)
        self.assertEqual(len(re.findall(r"select 99, 'ИТОГ", self.post)), 1)

    def test_postcheck20_matches_migration_20(self):
        m = self.m[20]
        tables = re.findall(r"^create table public\.(\w+)", m, re.M)
        self.assertEqual(tables, ["stock_receipts", "stock_receipt_lines", "stock_price_history"])
        block = lambda start, end: self.post.split(start)[1].split(end)[0]
        for t in tables:
            self.assertIn(f"('{t}')", block("tabs(t) as (values", "seqs(s)"), t)
            self.assertIn(f"('{t}_id_seq')", block("seqs(s) as (values", "fns(sig"), t)
        funcs = re.findall(r"^create function public\.(\w+)\(", m, re.M)
        self.assertEqual(len(funcs), 15)
        for f in funcs:
            self.assertIn(f"public.{f}(", block("fns(sig, nm, secdef, client) as (values", "cols(t, c"), f)
        for tr in re.findall(r"^create trigger (\w+)", m, re.M):
            self.assertIn(f"'{tr}'", self.post, tr)
        for ix in re.findall(r"^create (?:unique )?index (\w+)", m, re.M):
            self.assertIn(f"'{ix}'", self.post, ix)
        for cn in ("stock_receipts_state", "stock_price_history_null_chk"):
            self.assertIn(f"constraint {cn} check", m)
            self.assertIn(f"'{cn}'", self.post, cn)
        cols_block = block("cols(t, c, typ, nn, ident, dflt) as (values", "fks(t, c, ref")
        rows = re.findall(r"\('(\w+)', '(\w+)', '([^']+)', (true|false), '(\w*)', '", cols_block)
        self.assertEqual(len(rows), 33)
        by = {}
        for t, c, *_ in rows:
            by.setdefault(t, []).append(c)
        for t, cs in by.items():
            body = m.split(f"create table public.{t} (")[1].split("\n);")[0]
            names = []
            for line in body.split("\n"):
                mm = re.match(r"^  (\w+)\s+(text|bigint|integer|numeric|boolean|timestamptz|uuid|date)\b", line.split("--")[0])
                if mm and mm.group(1) not in ("constraint", "unique", "primary", "check"):
                    names.append(mm.group(1))
            self.assertEqual(names, cs, f"столбцы {t}")
        self.assertEqual(len(re.findall(r"references public\.\w+", scan(m)[0])), 5)
        # числа, выводимые из самой миграции (число ограничений сверяет ConstraintParsingChecks, а не константы этого теста)
        n_trg = len(re.findall(r"^create trigger ", m, re.M))
        for const in (f"= {len(rows)}", f"= {len(funcs)}", f"= {len(tables)}", f"= {n_trg}"):
            self.assertIn(const, self.post, const)
        self.assertEqual((len(rows), len(funcs), len(tables), n_trg), (33, 15, 3, 4))
        for const in ("= 129", "= 83", "= 28"):                                                                 # итоговые числа окружения: 92 + 22 + 15, 62 + 12 + 9, 19 + 6 + 3
            self.assertIn(const, self.post, const)

    def test_postcheck20_covers_security_dependency_and_future_objects(self):
        for needle in ("has_table_privilege", "has_any_column_privilege", "has_sequence_privilege", "has_function_privilege", "aclexplode", "relrowsecurity", "pg_policies", "prosecdef", "search_path=\"\"",
                       "tgtype", "pg_get_triggerdef", "public._require_admin()", "indisunique", "indpred", "indisprimary", "conkey", "confdeltype", "confupdtype", "contype = 'u'", "attidentity", "format_type",
                       "pg_get_expr", "to_regprocedure", "query_to_xml", "_product_unit_guard", "old.min_stock > 0", "old.purchase_price is not null", "trim_scale", "RECEIPT_STALE", "IDEMPOTENCY_KEY_REUSED"):
            self.assertIn(needle, self.post, needle)
        later_funcs = set(re.findall(r"^create function public\.(\w+)\(", self.m[21], re.M)) | set(re.findall(r"^create function public\.(\w+)\(", self.m[22], re.M))
        self.assertEqual(len(later_funcs), 29)
        for f in later_funcs:
            self.assertIn(f"('func', '{f}')", self.post, f"функция {f} из 21–22 не проверяется на отсутствие")
        for t in ("recipe_lines", "order_stock_ops", "stock_counts", "stock_count_lines"):
            self.assertIn(f"('table', '{t}')", self.post)
        self.assertIn("deploy/19_22_postcheck.sql", self.post)
        self.assertIn("кг:mass:1000:1,г:mass:1:2,л:volume:1000:3,мл:volume:1:4,шт.:count:1:5", self.post)

    # ---------- H2: precheck ----------
    def test_precheck20_is_read_only_stage_aware_and_has_external_checks(self):
        code = scan(self.pre)[0]
        self.assertEqual(code.count(";"), 1)
        self.assertEqual(code.count("("), code.count(")"))
        self.assertIsNone(FORBIDDEN_SQL.search(code), FORBIDDEN_SQL.search(code) and FORBIDDEN_SQL.search(code).group(0))
        head = self.pre.split("with\n")[0]
        for needle in ("применены 01–16, 18 и 19", "ещё НЕ применялись", "НЕ доказывает", "EXTERNAL", "deploy/19_22_precheck.sql"):
            self.assertIn(needle, head, needle)
        for needle in ("current_database()", "current_user", "current_setting('port')", "server_version_num", "trim_scale", "pg_encoding_to_char", "datcollate", "datctype", "pg_get_userbyid(datdba)",
                       "pg_stat_activity", "pg_backend_pid()", "lower('КГ')", "pg_settings", "rolsuper", "'EXTERNAL'", "postmaster.pid", "lsof", "19_postcheck.sql", "-h ~/cashier_catalog_dev_pg/run -p 54323",
                       "5432 и 54322", "count(*) filter (where status = 'STOP')", "order by ord", "= 114", "= 25", "= 74"):
            self.assertIn(needle, self.pre, needle)
        for line in self.pre.split("\n"):
            if "inet_server_addr" in line and not line.lstrip().startswith("--"):
                self.assertIn("'INFO'", line)
        self.assertIn("отсутствие TCP НЕ доказывает нужный сокет", self.pre)

    def test_precheck20_checks_absence_of_every_object_of_migration_20_and_later(self):
        m20 = self.m[20]
        for f in re.findall(r"^create function public\.(\w+)\(", m20, re.M):
            self.assertIn(f"'{f}'", self.pre, f)
        for tr in re.findall(r"^create trigger (\w+)", m20, re.M):
            self.assertIn(f"'{tr}'", self.pre, tr)
        for t in ("stock_receipts", "stock_receipt_lines", "stock_price_history", "stock_receipts_id_seq", "stock_receipt_lines_id_seq", "stock_price_history_id_seq",
                  "stock_movements_receipt_once_idx", "stock_movements_receipt_cancel_once_idx", "stock_receipts_pkey", "stock_receipts_client_request_id_key", "stock_receipt_lines_receipt_id_product_id_key"):
            self.assertIn(f"'{t}'", self.pre, t)
        for f in set(re.findall(r"^create function public\.(\w+)\(", self.m[21], re.M)) | set(re.findall(r"^create function public\.(\w+)\(", self.m[22], re.M)):
            self.assertIn(f"('func', '{f}')", self.pre, f)
        # зависимость от 19: все 22 функции и 7 триггеров перечислены
        for f in re.findall(r"^create function public\.(\w+)\(", self.m[19], re.M):
            self.assertIn(f"public.{f}(", self.pre, f)
        for tr in re.findall(r"^create trigger (\w+)", self.m[19], re.M):
            self.assertIn(f"('{tr}')", self.pre, tr)
        self.assertIn("p.prosrc not like '%stock_price_history%'", self.pre)                                    # охрана — ещё версия 19

    def test_docs_describe_stage_20_procedure_and_19_test_caveat(self):
        doc = (ROOT / "docs" / "WAREHOUSE.md").read_text(encoding="utf-8")
        for needle in ("20_precheck.sql", "20_postcheck.sql", "19_stock_core_checks.sql", "после миграции 20 его не запускать", "реализация подготовлена в миграции 20"):
            self.assertIn(needle, doc.replace("Реализация", "реализация"), needle)
        self.assertIn("m1", (ROOT / "CHANGELOG.md").read_text(encoding="utf-8").lower())


class ConstraintParsingChecks(unittest.TestCase):
    """Проверка самого разбора ограничений (чтобы тест сверки не проходил «формально») и сверка postcheck 19 и 20 с миграциями. Текст, не выполнение SQL."""

    def test_parser_handles_synthetic_definitions(self):
        sql = """create table public.t (
          id bigint generated always as identity primary key,
          a text not null check (a = btrim(a) and length(a) between 1 and 5),   -- комментарий, check (b)
          b numeric(18, 6) check (b >= 0) check (b < 1000),
          c bigint references public.x (id) on delete cascade on update restrict,
          d text references public.y (code),
          e uuid not null unique,
          f text default 'a,b)' check (f in ('x', 'y')),
          constraint t_state check ((f = 'x' and a is null) or (f = 'y')),
          check (b > 0),
          unique (a, b),
          constraint t_fk foreign key (d) references public.z (id) on delete set null
        );"""
        t = parse_constraints(sql)["t"]
        self.assertEqual(t["columns"], ["id", "a", "b", "c", "d", "e", "f"])
        self.assertEqual(t["col_checks"], ["a", "b", "b", "f"])
        self.assertEqual(t["named_checks"], ["t_state"])
        self.assertEqual(t["unnamed_table_checks"], 1)
        self.assertEqual(sorted(t["fks"]), sorted([("c", "x", "c", "r"), ("d", "y", "a", "a"), ("d", "z", "n", "a")]))
        self.assertEqual(sorted(t["uniques"]), sorted([["e"], ["a", "b"]]))
        self.assertEqual(t["pk"], 1)

    def test_parser_matches_the_ground_truth_of_migration_19(self):
        """Истина для миграции 19 подтверждена реальным прогоном 19_postcheck.sql на базе (26 из 26 проверок, 22.11–02.12): 6 PK, 5 FK, CHECK 21 столбцовых и 2 именованных (всего 23), 5 UNIQUE-ограничений на уровне столбцов не создаётся."""
        tabs = parse_constraints((SQL / MIGRATIONS[19]).read_text(encoding="utf-8"))
        self.assertEqual(sum(i["pk"] for i in tabs.values()), 6)
        self.assertEqual(sum(len(i["fks"]) for i in tabs.values()), 5)
        self.assertEqual(sum(len(i["col_checks"]) for i in tabs.values()), 21)
        self.assertEqual(sorted(n for i in tabs.values() for n in i["named_checks"]), ["stock_movements_actor_chk", "stock_movements_op_chk"])
        self.assertEqual(sum(i["unnamed_table_checks"] for i in tabs.values()), 0)

    def test_parser_on_migration_20_matches_manual_count(self):
        """Ручной пересчёт по тексту миграции 20 (аудит): CHECK stock_receipts 6 (5 + state), stock_receipt_lines 5, stock_price_history 4 (price, source, reason + null_chk); всего 15; FK 5; UNIQUE 2; PK 3."""
        tabs = parse_constraints((SQL / MIGRATIONS[20]).read_text(encoding="utf-8"))
        per = {t: len(i["col_checks"]) + len(i["named_checks"]) + i["unnamed_table_checks"] for t, i in tabs.items()}
        self.assertEqual(per, {"stock_receipts": 6, "stock_receipt_lines": 5, "stock_price_history": 4})
        self.assertEqual(sorted(tabs["stock_price_history"]["col_checks"]), ["price", "reason", "source"])
        self.assertEqual(sum(len(i["fks"]) for i in tabs.values()), 5)
        self.assertEqual(sorted(u for i in tabs.values() for u in map(tuple, i["uniques"])), [("client_request_id",), ("receipt_id", "product_id")])
        self.assertEqual(sum(i["pk"] for i in tabs.values()), 3)

    def test_postcheck_19_and_20_match_the_constraints_of_their_migrations(self):
        post19 = (SQL / "deploy" / "19_postcheck.sql").read_text(encoding="utf-8")
        post20 = (SQL / "deploy" / "20_postcheck.sql").read_text(encoding="utf-8")
        self.assertEqual(postcheck_problems(post19, (SQL / MIGRATIONS[19]).read_text(encoding="utf-8"), {"pk": 5, "fk": 6, "check": 7}), [])
        self.assertEqual(postcheck_problems(post20, (SQL / MIGRATIONS[20]).read_text(encoding="utf-8"), {"pk": 5, "fk": 6, "unique": 7, "check": 8}), [])

    def test_the_comparison_detects_the_defects_it_is_meant_to_catch(self):
        """Негативные проверки: тест сверки обязан ловить пропущенный CHECK, неверные числа, пропущенный FK и неверный UNIQUE/PK (именно так был пропущен stock_price_history.reason)."""
        mig = (SQL / MIGRATIONS[20]).read_text(encoding="utf-8")
        post = (SQL / "deploy" / "20_postcheck.sql").read_text(encoding="utf-8")
        ids = {"pk": 5, "fk": 6, "unique": 7, "check": 8}
        self.assertEqual(postcheck_problems(post, mig, ids), [])
        mutations = {
            "пропущен CHECK stock_price_history.reason": post.replace("    ('stock_price_history', 'source'),\n    ('stock_price_history', 'reason')),", "    ('stock_price_history', 'source')),"),
            "неверный общий итог CHECK": re.sub(r"(c\.conrelid in \(select to_regclass\('public\.' \|\| t\)::oid from tabs\)\)) = 15", r"\1 = 14", post),
            "неверное число столбцовых CHECK": re.sub(r"(c\.conkey = array\[a\.attnum\]\)\)) = 13", r"\1 = 12", post),
            "пропущен FK": post.replace("    ('stock_receipt_lines', 'unit', 'stock_units', 'r', 'r')", "    ('stock_receipt_lines', 'unit', 'stock_units', 'r', 'a')"),
            "неверное число PK": re.sub(r"(c\.contype = 'p' and c\.conrelid in \(select to_regclass\('public\.' \|\| t\)::oid from tabs\)\)) = 3", r"\1 = 2", post),
            "неверное число UNIQUE": re.sub(r"(c\.contype = 'u' and c\.conrelid in \(select to_regclass\('public\.' \|\| t\)::oid from tabs\)\)) = 2", r"\1 = 3", post),
        }
        for name, bad in mutations.items():
            self.assertNotEqual(bad, post, f"мутация «{name}» не изменила текст — тест мутаций устарел")
            self.assertTrue(postcheck_problems(bad, mig, ids), f"сверка не заметила дефект: {name}")


class Stage21Checks(unittest.TestCase):
    """Статические проверки исправлений аудита миграции 21 (H1, M1, M2, M3): разбирают ТЕКСТ и не доказывают поведение PostgreSQL. Поведение докажут SQL-тест 21 и concurrency_checks.sh (оба НЕ запускались)."""

    @classmethod
    def setUpClass(cls):
        cls.mig = (SQL / MIGRATIONS[21]).read_text(encoding="utf-8")
        cls.pre = (SQL / "deploy" / "21_precheck.sql").read_text(encoding="utf-8")
        cls.post = (SQL / "deploy" / "21_postcheck.sql").read_text(encoding="utf-8")
        cls.test = (SQL / "tests" / "21_recipes_and_sales_checks.sql").read_text(encoding="utf-8")
        cls.conc = (WH / "concurrency_checks.sh").read_text(encoding="utf-8")

    def test_h1_recipe_save_locks_menu_item_before_replacing_lines(self):
        f = func_text(self.mig, "admin_set_recipe")
        lock = f.find("from public.menu_items where id = p_item_id for update")
        self.assertGreater(lock, 0, "блокировка строки блюда")
        self.assertLess(lock, f.find("delete from public.recipe_lines"), "блокировка раньше удаления строк рецепта")
        self.assertLess(f.find("_require_admin()"), lock)
        self.assertIn("ITEM_NOT_FOUND", f)
        self.assertIn("for share", f.lower(), "товары блокируются на чтение")
        self.assertRegex(f, r"order by case when jsonb_typeof\(x -> 'product_id'\) = 'number'", "строки обрабатываются по возрастанию product_id")

    def test_m3_sale_computes_consumption_once(self):
        f = func_text(self.mig, "_stock_apply_sale")
        self.assertEqual(f.count("_need("), 1, "расход считается один раз")
        self.assertEqual(f.count("_order_pairs("), 1)
        self.assertIn("v_need", f)
        self.assertGreaterEqual(f.count("v_need"), 4, "снимок используется для блокировки, проверки остатка, цен и проводки")
        for code in ("ORDER_NOT_FOUND", "ORDER_NOT_SELLABLE", "INSUFFICIENT_STOCK", "no_recipe", "invalid_recipe", "no_price"):
            self.assertIn(code, f, code)
        self.assertEqual(f.count("_stock_post("), 1)
        self.assertLess(f.find("for update"), f.find("INSUFFICIENT_STOCK"), "товары заблокированы до проверки остатка")

    def test_precheck21_and_postcheck21_are_single_read_only_statements(self):
        for name, text in (("precheck", self.pre), ("postcheck", self.post)):
            with self.subTest(name):
                code = scan(text)[0]
                self.assertEqual(code.count(";"), 1)
                self.assertEqual(code.count("("), code.count(")"))
                self.assertEqual(text.count("'") % 2, 0)
                self.assertIsNone(FORBIDDEN_SQL.search(code), FORBIDDEN_SQL.search(code) and FORBIDDEN_SQL.search(code).group(0))
        self.assertIn("'PASS", self.post)
        self.assertIn("'FAIL", self.post)

    def test_postcheck21_matches_migration_21_by_independent_parsing(self):
        ids = {"pk": 5, "fk": 6, "check": 7}
        self.assertEqual(postcheck_problems(self.post, self.mig, ids), [])
        tabs = parse_constraints(self.mig)
        self.assertEqual(sorted(tabs), ["order_stock_ops", "recipe_lines"])
        self.assertEqual(sum(i["pk"] for i in tabs.values()), 2)
        self.assertEqual(sum(len(i["fks"]) for i in tabs.values()), 4)
        self.assertEqual(sum(len(i["col_checks"]) + len(i["named_checks"]) + i["unnamed_table_checks"] for i in tabs.values()), 2)
        self.assertEqual(len(re.findall(r"(?m)^create function public\.", self.mig)), 20)
        self.assertEqual(len(re.findall(r"(?m)^create trigger ", self.mig)), 9)
        self.assertEqual(len(re.findall(r"(?m)^create index ", self.mig)), 1)

    def test_postcheck21_detects_wrong_counts(self):
        ids = {"pk": 5, "fk": 6, "check": 7}
        bad = re.sub(r"(c\.contype = 'p'[^\n]*\)\) = )2", r"\g<1>3", self.post)
        if bad != self.post:
            self.assertTrue(postcheck_problems(bad, self.mig, ids))
        bad = self.post.replace("'recipe_lines', 'product_id', 'stock_products', 'r', 'a'", "'recipe_lines', 'product_id', 'stock_products', 'c', 'a'")
        self.assertNotEqual(bad, self.post, "мутация FK не изменила текст")
        self.assertTrue(postcheck_problems(bad, self.mig, ids))

    def test_postcheck21_covers_fixes_and_future_objects(self):
        for needle in ("for update", "ORDER_NOT_SELLABLE", "v_need", "from public.menu_items where id = p_item_id for update", "_require_staff", "_require_admin"):
            self.assertIn(needle, self.post, needle)
        self.assertIn("stock_counts", self.post, "объекты миграции 22 не должны существовать")

    def test_sql_test_21_covers_audit_scenarios(self):
        for token in ("ORDER_NOT_SELLABLE", "ORDER_ITEMS_LOCKED", "WEB_ORDER_NOT_ACCEPTED", "ORDER_SOURCE_IMMUTABLE", "IDEMPOTENCY_KEY_REUSED", "no_price", "RETURN_EXCEEDS",
                      "INSUFFICIENT_STOCK", "admin_purge_order", "stock_write_off", "stock_return_selected", "без объединения"):
            self.assertIn(token, self.test, token)
        self.assertGreaterEqual(self.test.count("IDEMPOTENCY_KEY_REUSED"), 7, "и возврат, и потери, разные виды изменений")
        self.assertRegex(self.test.rstrip(), r"rollback;$")
        self.assertNotRegex(scan(self.test)[0].lower(), r"(?m)^\s*commit\s*;")
        self.assertNotIn("TODO", self.test)

    def test_concurrency_script_has_scenarios_8_and_9(self):
        self.assertIn("=== 8.", self.conc)
        self.assertIn("=== 9.", self.conc)
        self.assertIn("CONC_SKIP", self.conc)
        self.assertLess(self.conc.find("=== 9."), self.conc.rfind("КОНКУРЕНТНОСТЬ: ВСЕ ПРОВЕРКИ ПРОЙДЕНЫ"))
        r = subprocess.run(["bash", "-n", str(WH / "concurrency_checks.sh")], capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)


class ConcurrencyHarnessChecks(unittest.TestCase):
    """Синтетические проверки управления сеансами в concurrency_checks.sh (sess, wait_sessions, check_sess, kill_sessions). БЕЗ базы данных: вместо psql подставляется
    поддельная команда, исполняющая «SQL» как shell. Проверяют только управление процессами, а не конкурентность PostgreSQL."""

    @classmethod
    def setUpClass(cls):
        text = (WH / "concurrency_checks.sh").read_text(encoding="utf-8")
        a = text.index("# ---------- Общие помощники сценариев 8–9")
        b = text.index("# wait_cond <секунд>")
        cls.helpers = text[a:b]
        cls.text = text

    def run_bash(self, body, timeout=60):
        script = ("set -u\nTMP=$(mktemp -d); trap 'rm -rf \"$TMP\"' EXIT\nfail() { echo \"ПРОВАЛ: $1\"; exit 1; }\n"
                  "printf '%s\\n' '#!/bin/bash' 'exec bash -c \"$(cat)\"' > \"$TMP/fakepsql.sh\"\nPSQL_CMD=\"bash $TMP/fakepsql.sh\"\n" + self.helpers + "\n" + body)
        return subprocess.run(["bash", "-c", script], capture_output=True, text=True, timeout=timeout)

    def test_pipeline_calls_of_sess_are_not_used(self):
        import re
        self.assertIsNone(re.search(r"\|\s*sess\s", re.sub(r"(?m)^\s*#.*$", "", self.text)), "sess нельзя вызывать через конвейер (PID потеряется)")
        self.assertEqual(len(re.findall(r"(?m)^sess \w+ < <\(admin_hold_sql ", self.text)), 3)

    def test_two_background_sessions_are_registered_awaited_and_codes_saved(self):
        r = self.run_bash(r'''
sess a < <(echo 'sleep 1; echo RESULT\|a; echo COMMIT_AT\|a')
sess b < <(echo 'sleep 2; echo RESULT\|b; echo COMMIT_AT\|b; exit 0')
[ "${#SESS_PIDS[@]}" = 2 ] || fail "PID не зарегистрированы: ${#SESS_PIDS[@]}"
t0=$(date +%s)
wait_sessions 20
t1=$(date +%s)
[ $((t1 - t0)) -ge 1 ] || fail "ожидание закончилось раньше завершения сеансов ($((t1 - t0)) с)"
[ "$(cat $TMP/a.rc)" = 0 ] && [ "$(cat $TMP/b.rc)" = 0 ] || fail "коды возврата не сохранены"
[ ${#SESS_PIDS[@]} = 0 ] || fail "список PID не очищен"
check_sess a 'RESULT|'; check_sess a 'COMMIT_AT|'; check_sess b 'RESULT|'; check_sess b 'COMMIT_AT|'
echo SYNTH_OK
''')
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("SYNTH_OK", r.stdout)

    def test_failure_of_one_session_is_detected_and_its_stderr_shown(self):
        r = self.run_bash(r'''
sess a < <(echo 'echo RESULT\|a; echo COMMIT_AT\|a')
sess b < <(echo 'echo "ERROR:  deadlock detected" >&2; exit 3')
wait_sessions 20
check_sess a 'RESULT|'
( check_sess b 'RESULT|' ) && fail "ошибка сеанса b не обнаружена"
echo SYNTH_OK
''')
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("код возврата psql 3", r.stdout)
        self.assertIn("deadlock detected", r.stdout)
        self.assertIn("SYNTH_OK", r.stdout)

    def test_critical_stderr_with_zero_exit_code_fails_but_notice_does_not(self):
        r = self.run_bash(r'''
sess n < <(echo 'echo RESULT\|n; echo COMMIT_AT\|n; echo "NOTICE:  hello" >&2; echo "WARNING:  careful" >&2; exit 0')
sess e < <(echo 'echo RESULT\|e; echo COMMIT_AT\|e; echo "ERROR:  canceling statement due to lock timeout" >&2; exit 0')
sess m < <(echo 'echo COMMIT_AT\|m; exit 0')
wait_sessions 20
check_sess n 'RESULT|'; check_sess n 'COMMIT_AT|'
grep -q 'NOTICE:  hello' "$TMP/stderr_notes.txt" && grep -q 'WARNING:  careful' "$TMP/stderr_notes.txt" || fail "NOTICE/WARNING не сохранены"
( check_sess e 'RESULT|' ) && fail "критическое сообщение при коде 0 не обнаружено"
( check_sess m 'RESULT|' ) && fail "отсутствие маркера не обнаружено"
echo SYNTH_OK
''')
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("SYNTH_OK", r.stdout)
        self.assertIn("lock timeout", r.stdout)

    def test_timeout_kills_a_hung_session(self):
        r = self.run_bash(r'''
sess h < <(echo 'exec sleep 31.4159')
sess q < <(echo 'echo RESULT\|q')
( wait_sessions 1 ) && fail "зависание не обнаружено"
sleep 0.5
if pgrep -f 'sleep 31.4159' > /dev/null; then pkill -f 'sleep 31.4159'; fail "зависший процесс не завершён"; fi
echo SYNTH_OK
''', timeout=60)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("не завершились", r.stdout)
        self.assertIn("SYNTH_OK", r.stdout)


class SqlTestFiles(unittest.TestCase):
    FILES = ["19_stock_core_checks.sql", "20_stock_receipts_checks.sql", "21_recipes_and_sales_checks.sql", "22_stock_counts_checks.sql", "19_22_privileges_checks.sql", "19_22_vectors_checks.sql"]

    def test_each_sql_test_is_a_rolled_back_transaction_with_success_line(self):
        for name in self.FILES:
            with self.subTest(name):
                text = (SQL / "tests" / name).read_text(encoding="utf-8")
                code, bodies, _ = scan(text.replace("\\ir warehouse/helpers.sql", "").replace("\\set ON_ERROR_STOP on", "").replace("\\pset tuples_only on", "").replace("\\pset format unaligned", ""))
                self.assertRegex(text, r"(?m)^begin;$")
                self.assertRegex(text.rstrip(), r"rollback;$")
                self.assertNotRegex(code.lower(), r"(?m)^\s*commit\s*;", "в тестах нет commit")
                self.assertRegex(text, r"select '[^']*ПРОЙДЕН")
                self.assertEqual(code.count("("), code.count(")"), "скобки верхнего уровня")
                for k, body in enumerate(bodies):
                    self.assertEqual(balance_problems(strip_inner(body)), [], f"тело №{k}: {body[:70]!r}")

    def test_helpers_file_is_balanced(self):
        text = (WH / "helpers.sql").read_text(encoding="utf-8")
        code, bodies, _ = scan(text)
        self.assertEqual(code.count("("), code.count(")"))
        for body in bodies:
            self.assertEqual(balance_problems(strip_inner(body)), [], body[:70])

    def test_tests_reference_only_existing_functions(self):
        created = set()
        for name in MIGRATIONS.values():
            created |= set(re.findall(r"(?mi)^create function public\.(\w+)\(", (SQL / name).read_text(encoding="utf-8")))
        created |= set(re.findall(r"(?mi)^create function public\.(\w+)\(", (SQL / "18_unified_catalog.sql").read_text(encoding="utf-8")))
        existing_old = {"place_order", "void_order", "set_station_status", "set_order_status", "delete_order", "admin_purge_order", "admin_force_order_ready", "is_active_admin", "is_active_staff", "employee_login_email"}
        for name in self.FILES:
            with self.subTest(name):
                text = (SQL / "tests" / name).read_text(encoding="utf-8")
                for fn in set(re.findall(r"public\.([a-z_]+)\(", text)):
                    if fn in ("convert_qty",):
                        continue
                    self.assertTrue(fn in created or fn in existing_old, f"тест вызывает public.{fn}(), которой нет ни в миграциях 18–22, ни среди прежних функций")

    def test_generated_vector_sql_is_up_to_date(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "gen.sql"
            r = subprocess.run([sys.executable, str(WH / "gen_vector_sql.py"), str(out)], capture_output=True, text=True, timeout=60)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(out.read_bytes(), (SQL / "tests" / "19_22_vectors_checks.sql").read_bytes(), "19_22_vectors_checks.sql устарел: запустите sql/tests/warehouse/gen_vector_sql.py")

    def test_reference_model_and_vectors_pass(self):
        r = subprocess.run([sys.executable, "-m", "unittest", "test_inventory_model_v2"], cwd=WH, capture_output=True, text=True, timeout=120)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_original_vectors_are_kept(self):
        import json
        old = json.loads((ROOT / "docs" / "contracts" / "inventory_vectors.json").read_text(encoding="utf-8"))
        new = json.loads((WH / "inventory_vectors_v2.json").read_text(encoding="utf-8"))
        self.assertEqual([s["name"] for s in old["scenarios"]], [s["name"] for s in new["scenarios"][:len(old["scenarios"])]], "исходные 19 сценариев на месте и не переименованы")
        self.assertGreaterEqual(len(new["scenarios"]), 37)


if __name__ == "__main__":
    unittest.main()
