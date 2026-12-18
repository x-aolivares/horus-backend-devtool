"""Execute SQL/DDL against an environment's database (Region Sync "compile" tool).

On Aurora/MySQL "compiling" a stored procedure means running its DDL: the
server (re)compiles it as part of ``CREATE [OR REPLACE] PROCEDURE``. This module
splits pasted code into statements and runs them one by one with autocommit on.

The splitter understands ``BEGIN ... END`` bodies (so internal ``;`` do not cut
a procedure), quoted strings, backtick identifiers, comments and ``DELIMITER``
directives — both plain SQL and mysql-client copies work.
"""

from __future__ import annotations

import logging
import re
import time
from dataclasses import dataclass
from typing import Iterator

from horus_library.adapters.database.connection import SyncError, connect
from horus_library.config import Config

logger = logging.getLogger(__name__)


def split_statements(code: str) -> list[str]:
    """Split SQL text into executable statements.

    Handles ``;`` boundaries outside ``BEGIN ... END`` bodies, quoted strings,
    backticks, ``--``/``#``/``/* */`` comments and ``DELIMITER`` directives.

    Two ``END``s are not the same thing, and mistaking one for the other is what
    used to break routine compilation:

    - the ``END`` that closes a ``BEGIN ... END`` block, which is what keeps the
      ``;`` inside a routine body from splitting it;
    - the ``END`` that closes a ``CASE ... END`` **expression**, which is part of
      a statement and must not close any block.

    They are told apart by counting ``CASE`` separately. A compound
    ``CASE ... END CASE`` statement is what ``END CASE`` closes, and it is counted
    in the same place, so both shapes balance out.
    """
    stmts: list[str] = []
    buf: list[str] = []
    i, n = 0, len(code)
    delimiter = ";"
    custom_active = False
    quote = None
    escaped = False
    depth = 0
    case_depth = 0
    line_start = True

    def flush() -> None:
        text = "".join(buf).strip()
        if text:
            stmts.append(text)
        buf.clear()

    def _next_word(pos: int) -> str:
        """The word after ``pos``, spaces skipped and lowercased ("" if none)."""
        k = pos
        while k < n and code[k].isspace():
            k += 1
        p = k
        while p < n and (code[p].isalnum() or code[p] == "_"):
            p += 1
        return code[k:p].lower()

    def _next_char(pos: int) -> str:
        """The next non-space character at or after ``pos`` ("" at EOF)."""
        k = pos
        while k < n and code[k].isspace():
            k += 1
        return code[k] if k < n else ""

    _CLOSERS = {"if", "loop", "while", "repeat", "case"}

    while i < n:
        c = code[i]

        if quote is not None:
            buf.append(c)
            if escaped:
                escaped = False
            elif c == quote:
                if i + 1 < n and code[i + 1] == quote:
                    buf.append(code[i + 1])
                    i += 2
                    continue
                quote = None
            elif c == "\\":
                escaped = True
            i += 1
            continue

        if c == "\n":
            buf.append(c)
            line_start = True
            i += 1
            continue

        if c == "#" or (
            c == "-"
            and i + 1 < n
            and code[i + 1] == "-"
            and (i + 2 >= n or code[i + 2].isspace())
        ):
            while i < n and code[i] != "\n":
                i += 1
            continue

        if c == "/" and i + 1 < n and code[i + 1] == "*":
            while i < n:
                if code[i] == "*" and i + 1 < n and code[i + 1] == "/":
                    i += 2
                    break
                i += 1
            continue

        if c in ("'", '"', "`"):
            quote = c
            escaped = False
            buf.append(c)
            line_start = False
            i += 1
            continue

        if c.isalpha():
            j = i
            while j < n and (code[j].isalnum() or code[j] == "_"):
                j += 1
            word = code[i:j]
            prev_ok = not (
                i > 0 and (code[i - 1].isalnum() or code[i - 1] == "_")
            )
            next_ok = not (
                j < n and (code[j].isalnum() or code[j] == "_")
            )
            if prev_ok and next_ok:
                low = word.lower()
                if low == "begin":
                    # A bare `BEGIN;` opens a transaction, not a block: nothing
                    # ever closes it, and counting it would swallow every
                    # statement after it into the first one.
                    if _next_char(j) != ";":
                        depth += 1
                elif low == "case":
                    case_depth += 1
                elif low == "end":
                    w = _next_word(j)
                    if w in _CLOSERS:
                        # END IF / END LOOP / END WHILE / END REPEAT close their
                        # own block, which was never counted in `depth`.
                        # END CASE closes the CASE statement counted above.
                        if w == "case" and case_depth > 0:
                            case_depth -= 1
                    elif case_depth > 0:
                        case_depth -= 1  # END of a CASE expression: not a block
                    elif depth > 0:
                        depth -= 1
                elif low == "delimiter" and line_start:
                    k = j
                    while k < n and code[k].isspace():
                        k += 1
                    m = k
                    while m < n and not code[m].isspace():
                        m += 1
                    delimiter = code[k:m]
                    custom_active = delimiter != ";"
                    while i < n and code[i] != "\n":
                        i += 1
                    buf.clear()
                    line_start = True
                    continue
            buf.append(word)
            line_start = False
            i = j
            continue

        if custom_active:
            if code.startswith(delimiter, i):
                flush()
                i += len(delimiter)
                continue
        elif not depth and c == ";":
            flush()
            i += 1
            continue

        buf.append(c)
        if not c.isspace():
            line_start = False
        i += 1

    flush()
    return stmts


def _preview(sql: str, limit: int = 120) -> str:
    first = next(
        (line.strip() for line in sql.splitlines() if line.strip()),
        sql.strip() or "",
    )
    if len(first) > limit:
        return first[:limit] + "…"
    return first


def _line_context(sql: str, error: str, window: int = 4) -> str:
    """Contexto alrededor de la línea que MySQL reporta en el error.

    MySQL reporta "at line N" relativo al statement enviado. Esto muestra
    esa línea y unas vecinas para poder ver el SQL real que falló (útil
    cuando el error llega truncado/ambiguo en la UI).
    """
    m = re.search(r"at line (\d+)", str(error))
    if not m:
        return ""
    line_no = int(m.group(1))
    lines = sql.splitlines()
    if line_no < 1 or line_no > len(lines):
        return ""
    start = max(1, line_no - window)
    end = min(len(lines), line_no + window)
    out: list[str] = []
    for i in range(start, end + 1):
        marker = ">>" if i == line_no else "  "
        out.append(f"{marker} {i:>5} | {lines[i - 1]}")
    return "\n".join(out)


_ROUTINE_RE = re.compile(
    r"(?is)^\s*(DROP|CREATE)\s+(PROCEDURE|FUNCTION)\s+"
    r"(?:IF\s+EXISTS\s+)?"
    r"(`[^`]+`(?:\.`[^`]+`)?|[A-Za-z0-9_$.]+)"
)
_TABLE_DROP_RE = re.compile(
    r"(?is)^\s*DROP\s+TABLE\s+IF\s+EXISTS\s+(`[^`]+`(?:\.`[^`]+`)?|[A-Za-z0-9_$.]+)"
)
_TABLE_CREATE_RE = re.compile(
    r"(?is)^\s*CREATE\s+TABLE\s+(`[^`]+`(?:\.`[^`]+`)?|[A-Za-z0-9_$.]+)"
)


def _routine_ident(sql: str) -> tuple[str, str] | None:
    """(KIND, normalized_name) para DROP/CREATE PROCEDURE|FUNCTION, o None."""
    m = _ROUTINE_RE.match(sql.strip())
    if not m:
        return None
    kind = m.group(2).upper()
    name = m.group(3).strip().lower().replace("`", "")
    return (kind, name)


def _table_ident(sql: str, *, drop: bool) -> str | None:
    m = (_TABLE_DROP_RE if drop else _TABLE_CREATE_RE).match(sql.strip())
    if not m:
        return None
    return m.group(1).strip().lower().replace("`", "")


def _group_statements(statements: list[str]) -> list[list[str]]:
    """Agrupa DROP+CREATE del mismo routine como una unidad.

    Cada grupo se ejecuta en orden; si una sentencia falla, se saltan las
    restantes del mismo grupo (ej. DROP falló => no intentar CREATE del
    mismo SP). Los grupos siguientes siguen ejecutándose.
    """
    groups: list[list[str]] = []
    i = 0
    while i < len(statements):
        stmt = statements[i]
        ident = _routine_ident(stmt)
        if ident and i + 1 < len(statements):
            next_ident = _routine_ident(statements[i + 1])
            # Par DROP+CREATE del mismo routine => misma unidad.
            if (
                next_ident == ident
                and stmt.lstrip().upper().startswith("DROP")
                and statements[i + 1].lstrip().upper().startswith("CREATE")
            ):
                groups.append([stmt, statements[i + 1]])
                i += 2
                continue
        groups.append([stmt])
        i += 1
    return groups


@dataclass
class StatementResult:
    index: int
    sql: str
    ok: bool
    affected: int | None = None
    ms: float = 0.0
    error: str | None = None


def execute_sql(cfg: Config, schema: str, code: str) -> list[StatementResult]:
    """Run pasted SQL/DDL statements against the environment's database.

    Each statement is executed with autocommit on. Statements are grouped so
    that DROP+CREATE of the same routine (procedure/function) is a single
    unit: if the DROP fails, the CREATE of that same routine is skipped.
    Failures never stop the next group (next SP/function/table).
    """
    statements = split_statements(code)
    if not statements:
        raise SyncError(
            "No se encontró SQL para ejecutar "
            "(el código está vacío o solo tiene comentarios)."
        )

    groups = _group_statements(statements)
    results: list[StatementResult] = []
    total = len(statements)

    def _run(conn) -> Iterator[StatementResult]:
        with conn.cursor() as cur:
            if schema:
                cur.execute(
                    "USE `" + schema.replace("`", "``") + "`"
                )
            idx = 0
            failed_table_drops: set[str] = set()
            for group in groups:
                group_failed = False
                for stmt in group:
                    idx += 1
                    if group_failed:
                        msg = "Omitido: falló una sentencia previa del mismo objeto (misma unidad DROP+CREATE)."
                        print(
                            f"[horus][db.execute] SKIP statement {idx}/{total} schema={schema!r}: {msg} | {_preview(stmt, 160)}",
                            flush=True,
                        )
                        yield StatementResult(
                            index=idx,
                            sql=_preview(stmt),
                            ok=False,
                            error=msg,
                        )
                        continue

                    # Si el DROP de esta tabla falló antes, no intentar su CREATE.
                    create_table = _table_ident(stmt, drop=False)
                    if create_table and create_table in failed_table_drops:
                        msg = f"Omitido: el DROP de la tabla {create_table!r} falló antes; no se ejecuta su CREATE."
                        print(
                            f"[horus][db.execute] SKIP statement {idx}/{total} schema={schema!r}: {msg}",
                            flush=True,
                        )
                        yield StatementResult(index=idx, sql=_preview(stmt), ok=False, error=msg)
                        continue

                    start = time.perf_counter()
                    try:
                        cur.execute(stmt)
                        ms = (time.perf_counter() - start) * 1000
                        yield StatementResult(
                            index=idx,
                            sql=_preview(stmt),
                            ok=True,
                            affected=cur.rowcount,
                            ms=round(ms, 1),
                        )
                    except Exception as exc:  # noqa: BLE001 — report per statement
                        ms = (time.perf_counter() - start) * 1000
                        err = str(exc)
                        ctx = _line_context(stmt, err)
                        header = (
                            f"[horus][db.execute] ERROR statement {idx}/{total}"
                            f" schema={schema!r} ({ms:.1f}ms): {err}"
                        )
                        detail = f"SQL preview: {_preview(stmt, 240)}"
                        if ctx:
                            detail += f"\nContext (around MySQL-reported line):\n{ctx}"
                        # print() garantiza visibilidad en la terminal del server
                        # aunque el logging no esté configurado a consola.
                        print(header, flush=True)
                        print(detail, flush=True)
                        logger.error("%s\n%s", header, detail)

                        drop_table = _table_ident(stmt, drop=True)
                        if drop_table:
                            failed_table_drops.add(drop_table)

                        group_failed = True
                        yield StatementResult(
                            index=idx,
                            sql=_preview(stmt),
                            ok=False,
                            ms=round(ms, 1),
                            error=err,
                        )

    with connect(cfg) as conn:
        for res in _run(conn):
            results.append(res)

    ok = sum(1 for r in results if r.ok)
    err_count = total - ok
    if err_count:
        print(
            f"[horus][db.execute] DONE schema={schema!r}: {ok} ok, {err_count} failed (of {total})",
            flush=True,
        )
    return results
