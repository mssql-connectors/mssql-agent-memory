from __future__ import annotations

import re
from collections.abc import Callable, Mapping, Sequence
from importlib.resources import files
from pathlib import Path
from typing import Any, Protocol

from .models import Scope

Row = dict[str, Any]


class Executor(Protocol):
    def execute(self, scope: Scope, procedure: str, parameters: Mapping[str, object]) -> list[Row]: ...


class SqlExecutor:
    """One connection per operation; never shares a DB-API connection across threads."""

    def __init__(self, connection_factory: Callable[[], Any]) -> None:
        self._factory = connection_factory

    @classmethod
    def from_connection_string(cls, connection_string: str) -> SqlExecutor:
        import mssql_python

        return cls(lambda: mssql_python.connect(connection_string, autocommit=False))

    @staticmethod
    def _scope(cursor: Any, scope: Scope) -> None:
        cursor.execute(
            "EXEC sys.sp_set_session_context @key=N'agent_memory_tenant', @value=?;"
            "EXEC sys.sp_set_session_context @key=N'agent_memory_user', @value=?;",
            (scope.tenant_id, scope.user_id),
        )
        while cursor.nextset():
            pass

    def execute(self, scope: Scope, procedure: str, parameters: Mapping[str, object]) -> list[Row]:
        if not re.fullmatch(r"[a-z_]+", procedure) or any(
            not re.fullmatch(r"[a-z_]+", name) for name in parameters
        ):
            raise ValueError("Invalid SQL procedure or parameter identifier")
        connection = self._factory()
        try:
            cursor = connection.cursor()
            try:
                self._scope(cursor, scope)
                assignments = ", ".join(f"@{name}=?" for name in parameters)
                cursor.execute(f"EXEC agent_memory.{procedure} {assignments}", tuple(parameters.values()))
                while cursor.description is None and cursor.nextset():
                    pass
                rows = (
                    [dict(zip((col[0] for col in cursor.description), row)) for row in cursor.fetchall()]
                    if cursor.description is not None else []
                )
                connection.commit()
                return rows
            except BaseException:
                connection.rollback()
                raise
            finally:
                cursor.close()
        finally:
            connection.close()

    def install(self, scope: Scope, *, diskann: bool = False, schema_directory: Path | None = None) -> None:
        root = schema_directory or files("azure_sql_agent_memory").joinpath("sql")
        names: Sequence[str] = ("003_diskann.sql",) if diskann else ("001_schema.sql", "002_operations.sql")
        connection = self._factory()
        try:
            # Full-text DDL cannot run inside a user transaction.
            connection.autocommit = True
            cursor = connection.cursor()
            try:
                self._scope(cursor, scope)
                for name in names:
                    script = root.joinpath(name).read_text(encoding="utf-8")
                    for batch in re.split(r"(?im)^\s*GO\s*$", script):
                        if batch.strip():
                            cursor.execute(batch)
                            while cursor.nextset():
                                pass
            finally:
                cursor.close()
        finally:
            connection.close()
