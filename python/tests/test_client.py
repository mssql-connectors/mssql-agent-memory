import asyncio
import json
import threading
from dataclasses import replace
from datetime import datetime, timezone
from uuid import uuid4

import pytest

from azure_sql_agent_memory import (
    AsyncSqlMemoryClient, Memory, Scope, SearchOptions, SecretRedactor, SqlMemoryClient, TopologyError, Turn,
)
from azure_sql_agent_memory.database import SqlExecutor


class Embeddings:
    def __init__(self, values=None):
        self.values = values if values is not None else [1.0] + [0.0] * 1535
        self.inputs = []
        self.threads = []

    def embed(self, text):
        self.inputs.append(text)
        self.threads.append(threading.get_ident())
        return self.values


class FakeExecutor:
    def __init__(self):
        self.calls = []
        self.rows = []
        self.error = None

    def execute(self, scope, procedure, parameters):
        self.calls.append((scope, procedure, parameters))
        if self.error:
            raise self.error
        if procedure == "upsert_memory":
            return [{"memory_id": parameters["memory_id"]}]
        return self.rows


@pytest.fixture
def core():
    db, embeddings = FakeExecutor(), Embeddings()
    return SqlMemoryClient(db, embeddings, embedding_model="test-vector-v1"), db, embeddings


def test_upsert_redacts_before_embedding_and_storage(core):
    client, db, embeddings = core
    memory = Memory(
        "password=supersecret likes tea",
        tags=("api_key=hidden",), subject="Bearer abcdef",
        activation={"api_key": "nestedsecret", "condition": "token=another"},
        source_turn_ids=(uuid4(),),
    )
    assert client.upsert_memory(Scope("tenant", "user"), memory) == memory.memory_id
    args = db.calls[0][2]
    assert embeddings.inputs == ["password=[REDACTED] likes tea"]
    assert args["content"] == embeddings.inputs[0]
    assert "supersecret" not in json.dumps(args)
    assert "nestedsecret" not in args["activation"]
    assert json.loads(args["activation"])["api_key"] == "[REDACTED]"
    assert json.loads(args["source_turn_ids"]) == [str(memory.source_turn_ids[0])]
    assert len(json.loads(args["embedding"])) == 1536


@pytest.mark.parametrize("values", [[1.0], [0.0] * 1536, [float("nan")] * 1536,
                                        [float("inf")] * 1536, [1e50] * 1536, [1e-50] * 1536])
def test_rejects_invalid_embeddings_before_database(values):
    db = FakeExecutor()
    client = SqlMemoryClient(db, Embeddings(values), embedding_model="test")
    with pytest.raises(ValueError):
        client.upsert_memory(Scope("a", "b"), Memory("content"))
    assert db.calls == []


@pytest.mark.parametrize("changes", [
    {"confidence": -0.1}, {"salience": float("nan")}, {"kind": "unknown"},
    {"thread_id": ""}, {"expires_at": datetime(2026, 1, 1)}, {"category": "x" * 129},
])
def test_rejects_bad_metadata_without_model_call(core, changes):
    client, db, embeddings = core
    with pytest.raises(ValueError):
        client.upsert_memory(Scope("a", "b"), replace(Memory("valid"), **changes))
    assert not embeddings.inputs and not db.calls


def test_search_parameters_scope_filters_and_rrf(core):
    client, db, embeddings = core
    db.rows = [{"memory_id": str(uuid4()), "score": 0.02, "vector_rank": 1, "lexical_rank": None}]
    scope = Scope("tenant'; DROP TABLE turns;--", "u")
    options = SearchOptions(limit=3, candidates=25, rrf_k=40, thread_id="t", kind="procedural", tag="preference")
    rows = client.search(scope, "api_key=hidden tea", options)
    assert rows == db.rows
    actual_scope, procedure, args = db.calls[0]
    assert actual_scope == scope and procedure == "search"
    assert args["tenant_id"] == scope.tenant_id
    assert (args["limit"], args["candidates"], args["rrf_k"]) == (3, 25, 40)
    assert (args["kind"], args["tag"], args["thread_id"]) == ("procedural", "preference", "t")
    assert args["approximate"] is False
    assert embeddings.inputs == ["api_key=[REDACTED] tea"]


def test_paging_and_explicit_scope_on_reads(core):
    client, db, _ = core
    client.get_thread(Scope("t", "u1"), "thread", after_id=123, limit=20)
    client.get_memories(Scope("t", "u2"), kind="fact", after_id=456, tag="diet")
    assert db.calls[0][2]["after_id"] == 123
    assert db.calls[1][2]["after_id"] == 456
    assert [call[0].user_id for call in db.calls] == ["u1", "u2"]


def test_append_turns_is_one_redacted_atomic_batch(core):
    client, db, embeddings = core
    turns = [Turn("user", "pwd=hidden"), Turn("assistant", "ok", expires_at=datetime(2027, 1, 1, tzinfo=timezone.utc))]
    client.append_turns(Scope("t", "u"), "thread", turns)
    assert len(db.calls) == 1 and not embeddings.inputs
    payload = json.loads(db.calls[0][2]["turns"])
    assert payload[0]["content"] == "pwd=[REDACTED]"
    assert payload[0]["turn_id"] == str(turns[0].turn_id)
    assert payload[1]["expires_at"] == "2027-01-01T00:00:00"
    with pytest.raises(ValueError, match="Duplicate"):
        client.append_turns(Scope("t", "u"), "thread", [turns[0], turns[0]])
    assert len(db.calls) == 1


def test_topology_fails_closed(core):
    client, db, _ = core
    db.rows = [{
        "schema_version": 2, "dimensions": 1536, "column_dimensions": 1536, "fulltext_installed": 1,
        "fulltext_indexes": 3, "rls_enabled": 1, "rls_predicates": 18, "scoped_foreign_keys": 6, "surrogate_primary_keys": 3, "vector_index_version": 0,
    }]
    client.validate_topology(Scope("t", "u"))
    for key in ("scoped_foreign_keys", "surrogate_primary_keys"):
        saved = db.rows[0].pop(key)
        with pytest.raises(TopologyError):
            client.validate_topology(Scope("t", "u"))
        db.rows[0][key] = saved
    db.rows[0]["rls_enabled"] = 0
    with pytest.raises(TopologyError):
        client.validate_topology(Scope("t", "u"))
    db.rows[0]["rls_enabled"] = 1
    db.rows[0]["vector_index_version"] = 2
    with pytest.raises(TopologyError, match="Legacy"):
        client.validate_topology(Scope("t", "u"))


async def test_async_mirror_offloads_and_isolates_scopes(core):
    sync, db, embeddings = core
    client = AsyncSqlMemoryClient(sync)
    await asyncio.gather(
        client.upsert_memory(Scope("a", "1"), Memory("one")),
        client.upsert_memory(Scope("b", "2"), Memory("two")),
    )
    assert {call[0] for call in db.calls} == {Scope("a", "1"), Scope("b", "2")}
    assert all(thread != threading.get_ident() for thread in embeddings.threads)
    db.error = RuntimeError("database unavailable")
    with pytest.raises(RuntimeError, match="database unavailable"):
        await client.search(Scope("a", "1"), "query")


@pytest.mark.parametrize("text,secret", [
    ('{"password": "two words"}', "two words"),
    ("Authorization: Bearer abc.def-123", "abc.def-123"),
    ("https://example.test/?sig=abcdef&name=ok", "abcdef"),
    ("Server=x;Pwd=hunter2;Database=y", "hunter2"),
    ("sk-0123456789abcdefghijklmn", "0123456789abcdefghijklmn"),
])
def test_secret_patterns(text, secret):
    assert secret not in SecretRedactor().redact(text)
    assert "[REDACTED]" in SecretRedactor().redact(text)


class Cursor:
    def __init__(self, fail=False):
        self.calls, self.description, self.closed, self.fail = [], None, False, fail

    def execute(self, sql, parameters=()):
        self.calls.append((sql, parameters))
        if sql.startswith("EXEC agent_memory."):
            if self.fail:
                raise RuntimeError("write failed")
            self.description = [("content",), ("id",)]

    def nextset(self):
        return False

    def fetchall(self):
        return [("safe", 42)]

    def close(self):
        self.closed = True


class Connection:
    def __init__(self, fail=False):
        self.cursor_instance = Cursor(fail)
        self.committed = self.rolled_back = self.closed = False

    def cursor(self):
        return self.cursor_instance

    def commit(self):
        self.committed = True

    def rollback(self):
        self.rolled_back = True

    def close(self):
        self.closed = True


def test_dbapi_binds_values_sets_scope_and_closes_each_connection():
    connections = []

    def factory():
        connection = Connection()
        connections.append(connection)
        return connection

    executor = SqlExecutor(factory)
    malicious = "'; DROP TABLE agent_memory.memories;--"
    for user in ("one", "two"):
        assert executor.execute(Scope("t", user), "search", {"query": malicious}) == [{"content": "safe", "id": 42}]
    for connection, user in zip(connections, ("one", "two")):
        cursor = connection.cursor_instance
        assert cursor.calls[0][1] == ("t", user)
        assert cursor.calls[1] == ("EXEC agent_memory.search @query=?", (malicious,))
        assert connection.committed and connection.closed and cursor.closed
        assert not connection.rolled_back


def test_dbapi_rolls_back_and_propagates_failure():
    connection = Connection(fail=True)
    with pytest.raises(RuntimeError, match="write failed"):
        SqlExecutor(lambda: connection).execute(Scope("t", "u"), "upsert_memory", {})
    assert connection.rolled_back and connection.closed and connection.cursor_instance.closed
    assert not connection.committed


def test_official_driver_factory_preserves_connection_string_and_binds_values(monkeypatch):
    import mssql_python

    connection = Connection()
    calls = []
    connection_string = (
        "Server=tcp:example.database.windows.net,1433;Database=memory;"
        "UID=sample-user;PWD={placeholder;value};Encrypt=yes;TrustServerCertificate=no;"
    )

    def connect(value, *, autocommit):
        calls.append((value, autocommit))
        return connection

    monkeypatch.setattr(mssql_python, "connect", connect)
    executor = SqlExecutor.from_connection_string(connection_string)
    assert not calls  # Connection creation remains lazy.
    rows = executor.execute(Scope("tenant", "user"), "get_thread", {"thread_id": "a'b"})
    assert rows == [{"content": "safe", "id": 42}]
    assert calls == [(connection_string, False)]
    assert connection.cursor_instance.calls[-1] == ("EXEC agent_memory.get_thread @thread_id=?", ("a'b",))
    assert connection.closed


def test_dbapi_rejects_interpolated_identifiers():
    with pytest.raises(ValueError, match="identifier"):
        SqlExecutor(lambda: None).execute(Scope("t", "u"), "search; DROP TABLE x", {})


@pytest.mark.parametrize("user", ["", "alice ", " alice", "a" * 129, "\U0001f600" * 65])
def test_scope_rejects_ambiguous_or_oversized_identifiers(user):
    with pytest.raises(ValueError):
        Scope("tenant", user)
