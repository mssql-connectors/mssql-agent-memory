"""Opt-in smoke tests. Use ONLY a disposable database; setup creates the SDK schema."""
import os
import hashlib
from dataclasses import replace
from datetime import datetime, timedelta, timezone
from uuid import uuid4

import pytest

from azure_sql_agent_memory import Memory, Scope, SearchOptions, SqlMemoryClient, Turn
from azure_sql_agent_memory.database import SqlExecutor
from test_client import Embeddings

pytestmark = [
    pytest.mark.integration,
    pytest.mark.skipif(
        not os.environ.get("SQL_MEMORY_TEST_CONNECTION_STRING"),
        reason="Requires SQL_MEMORY_TEST_CONNECTION_STRING for a disposable vector/full-text SQL database",
    ),
]


@pytest.fixture
def store():
    import mssql_python

    connection_string = os.environ["SQL_MEMORY_TEST_CONNECTION_STRING"]
    client = SqlMemoryClient.connect(connection_string, Embeddings(), embedding_model="integration-test-vector")
    scope = Scope("sdk-test-" + str(uuid4()), "alice")
    client.create_memory_store(scope)
    # Reapplication must preserve data and not attempt to ALTER a schema-bound RLS function.
    client.append_turns(scope, "thread", [Turn("user", "seed")])
    client.create_memory_store(scope)
    assert len(client.get_thread(scope, "thread")) == 1
    try:
        yield client, scope
    finally:
        connection = mssql_python.connect(connection_string, autocommit=False)
        try:
            cursor = connection.cursor()
            try:
                SqlExecutor._scope(cursor, scope)
                for table in ("memory_sources", "tags", "conflict_links", "memories", "summaries", "turns"):
                    cursor.execute(
                        f"DELETE FROM agent_memory.{table} WHERE tenant_id=? AND user_id=?",
                        (scope.tenant_id, scope.user_id),
                    )
                connection.commit()
            finally:
                cursor.close()
        finally:
            connection.close()


def test_roundtrip_upsert_pages_scope_and_rrf(store):
    client, scope = store
    expires = datetime.now(timezone.utc) + timedelta(hours=1)
    memory = Memory("prefers jasmine tea", tags=("diet",), thread_id="thread", expires_at=expires)
    client.upsert_memory(scope, memory)
    client.upsert_memory(scope, memory)
    rows = client.get_memories(scope, tag="diet")
    assert len(rows) == 1 and str(rows[0]["memory_id"]).lower() == str(memory.memory_id)
    assert client.get_memories(scope, after_id=rows[0]["id"]) == []
    assert client.get_memories(Scope(scope.tenant_id, "bob")) == []
    assert client.get_memories(Scope(scope.tenant_id.upper(), scope.user_id)) == []
    hits = client.search(scope, "jasmine tea", SearchOptions(kind="fact", tag="diet"))
    assert len(hits) == 1
    for hit in hits:
        expected = sum(1.0 / (60 + hit[key]) for key in ("vector_rank", "lexical_rank") if hit[key] is not None)
        assert float(hit["score"]) == pytest.approx(expected, abs=1e-6)
    assert client.search(Scope(scope.tenant_id, "bob"), "jasmine") == []


def test_expired_rows_hidden_and_cleanup_deletes_them(store):
    client, scope = store
    past = datetime.now(timezone.utc) - timedelta(hours=1)
    client.upsert_memory(scope, Memory("expired", expires_at=past))
    assert not client.get_memories(scope)
    client.cleanup_expired(scope)
    assert not client.get_memories(scope)


def test_rls_blocks_parameter_scope_different_from_session_scope(store):
    import mssql_python

    _, scope = store
    executor = SqlExecutor.from_connection_string(os.environ["SQL_MEMORY_TEST_CONNECTION_STRING"])
    # Deliberately mismatch procedure parameters and the connection's SESSION_CONTEXT.
    with pytest.raises(mssql_python.Error):
        executor.execute(scope, "append_turns", {
            "tenant_id": scope.tenant_id, "user_id": "bob", "thread_id": "other",
            "turns": '[{"turn_id":"' + str(uuid4()) + '","role":"user","content":"must not persist"}]',
        })


def test_turn_retry_is_idempotent_but_changed_content_is_rejected(store):
    import mssql_python

    client, scope = store
    turn = Turn("user", "original")
    client.append_turns(scope, "retry-thread", [turn])
    client.append_turns(scope, "retry-thread", [turn])
    assert len(client.get_thread(scope, "retry-thread")) == 1
    with pytest.raises(mssql_python.Error):
        client.append_turns(scope, "retry-thread", [replace(turn, content="different")])


class DeterministicEmbeddings:
    def embed(self, text):
        digest = hashlib.sha256(text.encode("utf-8")).digest()
        return [(digest[index % len(digest)] - 127.5) / 128 for index in range(1536)]


def test_diskann_creation_search_and_post_index_writes(store):
    _, scope = store
    client = SqlMemoryClient.connect(
        os.environ["SQL_MEMORY_TEST_CONNECTION_STRING"], DeterministicEmbeddings(),
        embedding_model="integration-sha256-v1",
    )
    memories = [Memory(f"Distinct deterministic memory {index} about jasmine tea.", tags=("ann",)) for index in range(120)]
    for memory in memories:
        client.upsert_memory(scope, memory)
    client.create_vector_index(scope)
    assert client.validate_topology(scope)["vector_index_version"] >= 3
    changed = replace(memories[0], content="Updated after index creation: jasmine tea and toast.")
    client.upsert_memory(scope, changed)
    hits = client.search(scope, changed.content, SearchOptions(approximate=True, tag="ann", limit=5))
    assert str(hits[0]["memory_id"]).lower() == str(changed.memory_id)
    assert hits[0]["content"] == changed.content
    assert client.search(Scope(scope.tenant_id, "bob"), changed.content, SearchOptions(approximate=True)) == []
