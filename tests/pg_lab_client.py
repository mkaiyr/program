"""Адаптер «клиент Supabase» для сквозных проверок слоя `db.py` на ЛОКАЛЬНОЙ одноразовой базе PostgreSQL (не на Supabase и не на Production).

`client.rpc(имя, параметры).execute()` выполняется через `psql` как у PostgREST: в одной транзакции задаются `request.jwt.claims` и роль `authenticated`,
именованные параметры приводятся к типам аргументов функции (по `pg_proc`), результат функции возвращается как JSON, а ошибка PostgreSQL превращается
в `postgrest.exceptions.APIError` с теми же полями (message, code = SQLSTATE, details, hint). Нет подходящей функции — код `PGRST202`.

Используется только тестами, которые включаются переменными окружения (см. tests/test_warehouse_pg_integration.py). Ни сети, ни Supabase.
"""

import json
import re
import subprocess
from types import SimpleNamespace

from postgrest.exceptions import APIError


class LabPg:
    def __init__(self, psql, sock, port, user, dbname):
        self.psql, self.sock, self.port, self.user, self.dbname = psql, sock, str(port), user, dbname
        self._funcs = None

    # ---------- выполнение SQL ----------
    def sql(self, text, check=True):
        """SQL от имени владельца базы (подготовка данных тестов). Возвращает stdout."""
        p = subprocess.run([self.psql, "-h", self.sock, "-p", self.port, "-U", self.user, "-d", self.dbname, "-X", "-q", "-At", "-v", "ON_ERROR_STOP=1", "-f", "-"],
                           input=text, capture_output=True, text=True, timeout=120)
        if check and p.returncode != 0:
            raise RuntimeError(p.stderr.strip()[:500])
        return p.stdout.strip()

    def _call(self, text):
        return subprocess.run([self.psql, "-h", self.sock, "-p", self.port, "-U", self.user, "-d", self.dbname, "-X", "-q", "-At", "-v", "ON_ERROR_STOP=1",
                               "-v", "VERBOSITY=verbose", "-f", "-"], input=text, capture_output=True, text=True, timeout=120)

    # ---------- описание функций ----------
    def functions(self):
        if self._funcs is None:
            out = self.sql("""select coalesce(jsonb_agg(jsonb_build_object('name', p.proname, 'args', to_jsonb(coalesce(p.proargnames, '{}'::text[])),
                       'types', (select coalesce(jsonb_agg(format_type(t, null) order by o), '[]'::jsonb) from unnest(p.proargtypes) with ordinality as u(t, o)),
                       'ndef', p.pronargdefaults)), '[]'::jsonb)
                       from pg_proc p where p.pronamespace = 'public'::regnamespace""")
            self._funcs = json.loads(out)
        return self._funcs

    def _pick(self, name, params):
        for f in self.functions():
            if f["name"] != name:
                continue
            args = f["args"][:len(f["types"])]
            required = len(args) - f["ndef"]
            if set(params) <= set(args) and all(a in params for a in args[:required]):
                return f
        return None

    # ---------- RPC ----------
    def rpc(self, name, params, uid, role="authenticated"):
        f = self._pick(name, params or {})
        if f is None:
            raise APIError({"message": f"Could not find the function public.{name}", "code": "PGRST202", "details": "", "hint": ""})
        blob = json.dumps(params or {}, ensure_ascii=False)
        q = lambda s: "'" + s.replace("'", "''") + "'"           # noqa: E731
        parts = []
        for arg, typ in zip(f["args"], f["types"]):
            if arg not in (params or {}):
                continue
            if typ in ("jsonb", "json"):
                parts.append(f"{arg} => ({q(blob)}::jsonb -> {q(arg)})::{typ}")
            else:
                parts.append(f"{arg} => ({q(blob)}::jsonb ->> {q(arg)})::{typ}")
        claims = json.dumps({"sub": uid, "role": role})
        sql = (f"begin;\ndo $$ begin perform set_config('request.jwt.claims', {q(claims)}, true); end $$;\nset local role {role};\n"
               f"select (public.{name}({', '.join(parts)}))::text;\ncommit;\n")
        p = self._call(sql)
        if p.returncode != 0:
            m = re.search(r"ERROR:\s+([0-9A-Z]{5}): (.*)", p.stderr)
            d = re.search(r"^DETAIL:\s+(.*)$", p.stderr, re.M)
            h = re.search(r"^HINT:\s+(.*)$", p.stderr, re.M)
            raise APIError({"message": m.group(2).strip() if m else p.stderr.strip()[:300], "code": m.group(1) if m else "", "details": d.group(1).strip() if d else "",
                            "hint": h.group(1).strip() if h else ""})
        out = p.stdout.strip()
        return json.loads(out) if out else None


class _Table:
    """Минимум для диагностики приложения: `table(имя).select(столбцы).limit(n).execute()` под ролью authenticated (RLS действует)."""

    def __init__(self, client, name):
        self.client, self.name, self._cols, self._limit = client, name, "*", None

    def select(self, cols="*"):
        self._cols = cols
        return self

    def limit(self, n):
        self._limit = int(n)
        return self

    def execute(self):
        if not re.fullmatch(r"[a-z_0-9]+", self.name) or not re.fullmatch(r"[a-z_0-9*, ]+", self._cols):
            raise ValueError("неподдерживаемый запрос")
        pg, c = self.client.pg, self.client
        sql = (f"begin;\ndo $$ begin perform set_config('request.jwt.claims', '{json.dumps({'sub': c.uid, 'role': c.role})}', true); end $$;\nset local role {c.role};\n"
               f"select coalesce(jsonb_agg(t), '[]'::jsonb)::text from (select {self._cols} from public.{self.name}{'' if self._limit is None else f' limit {self._limit}'}) t;\ncommit;\n")
        p = pg._call(sql)
        if p.returncode != 0:
            m = re.search(r"ERROR:\s+([0-9A-Z]{5}): (.*)", p.stderr)
            raise APIError({"message": m.group(2).strip() if m else p.stderr.strip()[:300], "code": m.group(1) if m else "", "details": "", "hint": ""})
        return SimpleNamespace(data=json.loads(p.stdout.strip() or "[]"))


class LabClient:
    """Имитация supabase.Client для Database: `rpc(...).execute().data` и минимальный `table(...).select(...).limit(...)`."""

    def table(self, name):
        return _Table(self, name)

    def __init__(self, pg, uid, role="authenticated"):
        self.pg, self.uid, self.role = pg, uid, role

    def rpc(self, name, params=None):
        client = self

        class _Call:
            def execute(self_inner):
                return SimpleNamespace(data=client.pg.rpc(name, params or {}, client.uid, client.role))

        return _Call()
