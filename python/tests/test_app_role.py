"""Opt-in permission regression tests against a preprovisioned disposable store.

Both connections MUST target the same database. Provision the app user as a
member of agent_memory_app only; see validation/QUALITY_HARDENING.md.
"""
import json
import os
from dataclasses import replace
from datetime import datetime, timedelta, timezone
from uuid import UUID, uuid4

import mssql_python
import pytest

from azure_sql_agent_memory import Memory, Scope, SearchOptions, SqlMemoryClient, Turn
from azure_sql_agent_memory.database import SqlExecutor
from test_client import Embeddings
from test_integration import pytestmark as integration_marks

pytestmark = [
    *integration_marks,
    pytest.mark.skipif(
        not os.environ.get("SQL_MEMORY_TEST_APP_CONNECTION_STRING"),
        reason="Requires a separate agent_memory_app principal in the disposable test database",
    ),
]

TABLES = ("turns", "memories", "summaries", "memory_sources", "conflict_links", "tags")


def query(connection_string, statement, parameters=(), scope=None):
    connection = mssql_python.connect(connection_string, autocommit=False)
    try:
        cursor = connection.cursor()
        try:
            if scope is not None:
                SqlExecutor._scope(cursor, scope)
            # Keep a procedure's nested COMMIT inside a rollback-only outer transaction.
            cursor.execute("BEGIN TRANSACTION")
            cursor.execute(statement, parameters)
            while cursor.description is None and cursor.nextset():
                pass
            return [tuple(row) for row in cursor.fetchall()] if cursor.description else []
        finally:
            cursor.close()
    finally:
        try:
            connection.rollback()
        finally:
            connection.close()


@pytest.fixture
def app_store():
    deployment = os.environ["SQL_MEMORY_TEST_CONNECTION_STRING"]
    application = os.environ["SQL_MEMORY_TEST_APP_CONNECTION_STRING"]
    identity = "SELECT CONVERT(nvarchar(128), SERVERPROPERTY('ServerName')), DB_NAME(), USER_NAME()"
    admin_identity = query(deployment, identity)[0]
    app_identity = query(application, identity)[0]
    assert app_identity[:2] == admin_identity[:2], "App and deployment connections must target the same database"
    assert app_identity[2] != admin_identity[2], "Use distinct app and deployment database principals"
    assert query(application, "SELECT IS_MEMBER(N'agent_memory_app'), IS_MEMBER(N'db_owner'), "
                 "HAS_PERMS_BY_NAME(DB_NAME(), N'DATABASE', N'CONTROL')") == [(1, 0, 0)]
    scope = Scope("app-role-test-" + str(uuid4()), "alice")
    client = SqlMemoryClient.connect(application, Embeddings(), embedding_model="integration-test-vector")
    client.validate_topology(scope)
    try:
        yield client, scope, application
    finally:
        connection = mssql_python.connect(deployment, autocommit=False)
        try:
            cursor = connection.cursor()
            try:
                SqlExecutor._scope(cursor, scope)
                for table in ("memory_sources", "tags", "conflict_links", "memories", "summaries", "turns"):
                    cursor.execute(f"DELETE FROM agent_memory.{table} WHERE tenant_id=? AND user_id=?",
                                   (scope.tenant_id, scope.user_id))
                connection.commit()
            finally:
                cursor.close()
        finally:
            try:
                connection.rollback()
            finally:
                connection.close()


def test_app_role_roundtrip_topology_and_linked_cleanup(app_store):
    client, scope, application = app_store
    assert client.validate_topology(scope)["scoped_foreign_keys"] == 6
    turn = Turn("user", "jasmine tea source", turn_id=UUID("abcdefab-cdef-4abc-8def-abcdefabcdef"))
    client.append_turns(scope, "app-role", [turn])
    client.append_turns(scope, "app-role", [turn])
    assert len(client.get_thread(scope, "app-role")) == 1
    memory = Memory("jasmine tea", thread_id="app-role", tags=("before",), source_turn_ids=(turn.turn_id,))
    client.upsert_memory(scope, memory)
    updated = replace(memory, content="prefers jasmine tea", tags=("after",))
    assert client.upsert_memory(scope, updated) == memory.memory_id
    row, = client.get_memories(scope, thread_id="app-role", tag="after")
    assert row["content"] == updated.content
    assert [UUID(value) for value in json.loads(row["source_turn_ids"])] == [turn.turn_id]
    assert json.loads(row["tags"]) == ["after"]
    assert client.get_memories(scope, tag="before") == []
    hit, = client.search(scope, "jasmine tea", SearchOptions(tag="after"))
    assert str(hit["memory_id"]).lower() == str(memory.memory_id)
    assert hit["vector_rank"] == 1
    expected = sum(1.0 / (60 + hit[key]) for key in ("vector_rank", "lexical_rank") if hit[key] is not None)
    assert float(hit["score"]) == pytest.approx(expected, abs=1e-6)

    past = datetime.now(timezone.utc) - timedelta(hours=1)
    expired_turn = Turn("user", "expired app source", expires_at=past)
    client.append_turns(scope, "app-role", [expired_turn])
    expired = Memory("expired app memory", tags=("expired",), source_turn_ids=(expired_turn.turn_id,), expires_at=past)
    client.upsert_memory(scope, expired)
    client.cleanup_expired(scope)
    assert query(application, "SELECT COUNT(*) FROM agent_memory.memories WHERE memory_id=?",
                 (str(expired.memory_id),), scope) == [(0,)]
    assert query(application, "SELECT COUNT(*) FROM agent_memory.turns WHERE turn_id=?",
                 (str(expired_turn.turn_id),), scope) == [(0,)]
    assert query(application, "SELECT COUNT(*) FROM agent_memory.tags", scope=scope) == [(1,)]
    assert query(application, "SELECT COUNT(*) FROM agent_memory.memory_sources", scope=scope) == [(1,)]
    assert client.get_memories(scope)[0]["content"] == updated.content


def test_app_role_fk_failure_rolls_back_upsert(app_store):
    client, scope, _ = app_store
    original = Memory("original app memory", tags=("original",))
    client.upsert_memory(scope, original)
    with pytest.raises(mssql_python.Error, match="Every source turn must exist"):
        client.upsert_memory(scope, replace(original, content="must roll back", tags=("changed",), source_turn_ids=(uuid4(),)))
    row, = client.get_memories(scope)
    assert row["content"] == original.content
    assert json.loads(row["tags"]) == ["original"]


@pytest.mark.parametrize("target", ("other_user", "other_tenant"))
def test_app_role_rls_filters_reads_and_blocks_mismatched_writes(app_store, target):
    client, scope, application = app_store
    turn = Turn("user", "private source")
    client.append_turns(scope, "private", [turn])
    for text in ("private first", "private second"):
        client.upsert_memory(scope, Memory(text, tags=("private",), source_turn_ids=(turn.turn_id,)))
    first, second = client.get_memories(scope)
    connection = mssql_python.connect(os.environ["SQL_MEMORY_TEST_CONNECTION_STRING"], autocommit=False)
    try:
        cursor = connection.cursor()
        try:
            SqlExecutor._scope(cursor, scope)
            cursor.execute("INSERT agent_memory.summaries(tenant_id,user_id,thread_id,content,source_turn_ids) "
                           "VALUES(?,?,N'private',N'private summary',N'[]')", (scope.tenant_id, scope.user_id))
            cursor.execute("INSERT agent_memory.conflict_links(tenant_id,user_id,fact_a,fact_b,reason) "
                           "VALUES(?,?,?,?,N'test')", (scope.tenant_id, scope.user_id, first["id"], second["id"]))
            connection.commit()
        finally:
            cursor.close()
    finally:
        try:
            connection.rollback()
        finally:
            connection.close()
    foreign = Scope(scope.tenant_id, "bob") if target == "other_user" else Scope(scope.tenant_id + "-other", scope.user_id)
    for table in TABLES:
        statement = f"SELECT tenant_id,user_id FROM agent_memory.{table}"
        rows = query(application, statement, scope=scope)
        assert rows and set(rows) == {(scope.tenant_id, scope.user_id)}
        assert query(application, statement, scope=foreign) == []
        assert query(application, statement) == []
    assert client.get_thread(foreign, "private") == []
    assert client.get_memories(foreign) == []
    assert client.search(foreign, "private") == []
    with pytest.raises(mssql_python.Error, match="(?i)block predicate"):
        query(application,
              "EXEC agent_memory.append_turns @tenant_id=?, @user_id=?, @thread_id=?, @turns=?",
              (foreign.tenant_id, foreign.user_id, "blocked",
               json.dumps([{"turn_id": str(uuid4()), "role": "user", "content": "must not persist"}])),
              scope)
    assert client.get_thread(foreign, "blocked") == []


def test_app_role_has_no_direct_write_or_deployment_permissions(app_store):
    _, _, application = app_store
    for table in TABLES:
        for permission in ("INSERT", "UPDATE", "DELETE", "ALTER", "CONTROL"):
            assert query(application, "SELECT HAS_PERMS_BY_NAME(?, N'OBJECT', ?)",
                         ("agent_memory." + table, permission)) == [(0,)], (table, permission)
    for permission in ("ALTER", "CONTROL"):
        assert query(application, "SELECT HAS_PERMS_BY_NAME(N'agent_memory', N'SCHEMA', ?)",
                     (permission,)) == [(0,)], permission
    for permission in ("CREATE TABLE", "CREATE PROCEDURE", "ALTER ANY SECURITY POLICY"):
        assert query(application, "SELECT HAS_PERMS_BY_NAME(DB_NAME(), N'DATABASE', ?)",
                     (permission,)) == [(0,)], permission


@pytest.mark.parametrize("statement", (
    "INSERT agent_memory.turns(turn_id,tenant_id,user_id,thread_id,role,content) "
    "SELECT NEWID(),tenant_id,user_id,thread_id,role,content FROM agent_memory.turns WHERE 1=0",
    "UPDATE agent_memory.turns SET content=N'forbidden' WHERE 1=0",
    "DELETE FROM agent_memory.turns WHERE 1=0",
))
def test_app_role_direct_dml_is_denied(app_store, statement):
    _, scope, application = app_store
    with pytest.raises(mssql_python.Error, match="(?i)permission (?:was )?denied"):
        query(application, statement, scope=scope)
