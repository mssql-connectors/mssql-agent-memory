"""Engine-level constraints, using only the explicitly configured disposable store."""
import json
import os
from dataclasses import replace
from datetime import datetime, timedelta, timezone
from uuid import uuid4

import mssql_python
import pytest

from azure_sql_agent_memory import Memory, Scope, TopologyError, Turn
from azure_sql_agent_memory.database import SqlExecutor
from test_integration import pytestmark, store


RELATIONSHIPS = ("source_memory", "source_turn", "conflict_left", "conflict_right", "superseded", "tag")


def scoped_connection(scope):
    connection = mssql_python.connect(os.environ["SQL_MEMORY_TEST_CONNECTION_STRING"], autocommit=False)
    SqlExecutor._scope(connection.cursor(), scope)
    return connection


def clear_scope(scope):
    with scoped_connection(scope) as connection:
        cursor = connection.cursor()
        for table in ("memory_sources", "tags", "conflict_links", "memories", "turns"):
            cursor.execute(f"DELETE FROM agent_memory.{table} WHERE tenant_id=? AND user_id=?",
                           (scope.tenant_id, scope.user_id))
        connection.commit()


@pytest.mark.parametrize("relationship", RELATIONSHIPS)
@pytest.mark.parametrize("target", ("orphan", "other_user", "other_tenant"))
def test_engine_rejects_orphan_and_cross_scope_links(store, relationship, target):
    client, scope = store
    foreign = Scope(scope.tenant_id, "bob") if target == "other_user" else Scope(scope.tenant_id + "-other", "alice")
    turn = Turn("user", "local source")
    client.append_turns(scope, "links", [turn])
    for text in ("local one", "local two"):
        client.upsert_memory(scope, Memory(text))
    local_ids = [row["id"] for row in client.get_memories(scope)]
    turn_id = client.get_thread(scope, "links")[0]["id"]
    foreign_memory, foreign_turn = 2_000_000_000, 9_000_000_000_000_000_000
    try:
        if target != "orphan":
            client.upsert_memory(foreign, Memory("foreign memory"))
            client.append_turns(foreign, "links", [Turn("user", "foreign turn")])
            foreign_memory = client.get_memories(foreign)[0]["id"]
            foreign_turn = client.get_thread(foreign, "links")[0]["id"]

        def statement(memory, source, left, right, superseding):
            statements = {
                "source_memory": ("INSERT agent_memory.memory_sources(memory_id,turn_id,tenant_id,user_id) VALUES(?,?,?,?)", (memory, turn_id, scope.tenant_id, scope.user_id)),
                "source_turn": ("INSERT agent_memory.memory_sources(memory_id,turn_id,tenant_id,user_id) VALUES(?,?,?,?)", (local_ids[0], source, scope.tenant_id, scope.user_id)),
                "conflict_left": ("INSERT agent_memory.conflict_links(fact_a,fact_b,tenant_id,user_id,reason) VALUES(?,?,?,?,N'test')", (left, right, scope.tenant_id, scope.user_id)),
                "conflict_right": ("INSERT agent_memory.conflict_links(fact_a,fact_b,tenant_id,user_id,reason) VALUES(?,?,?,?,N'test')", (left, right, scope.tenant_id, scope.user_id)),
                "superseded": ("UPDATE agent_memory.memories SET superseded_by=? WHERE id=?", (superseding, local_ids[0])),
                "tag": ("INSERT agent_memory.tags(memory_id,tenant_id,user_id,tag) VALUES(?,?,?,N'test')", (memory, scope.tenant_id, scope.user_id)),
            }
            return statements[relationship]

        with scoped_connection(scope) as connection:
            cursor = connection.cursor()
            # A valid same-owner relationship must work (and is rolled back).
            cursor.execute(*statement(local_ids[0], turn_id, local_ids[0], local_ids[1], local_ids[1]))
            connection.rollback()
            if relationship == "conflict_left":
                # Make the foreign endpoint fact_a without violating the separate ordering CHECK.
                client.upsert_memory(scope, Memory("later local endpoint"))
                later = client.get_memories(scope)[-1]["id"]
                left, right = (foreign_memory, later) if target != "orphan" else (-1, later)
            else:
                left, right = local_ids[0], foreign_memory
            constraint = "FK_memory_superseded" if relationship == "superseded" else "FK_tag_memory" if relationship == "tag" else "FK_" + relationship
            with pytest.raises(mssql_python.Error, match='FOREIGN KEY.*"' + constraint + '"'):
                cursor.execute(*statement(foreign_memory, foreign_turn, left, right, foreign_memory))
            connection.rollback()
    finally:
        if target != "orphan":
            clear_scope(foreign)


def test_missing_source_rolls_back_memory_and_tags(store):
    client, scope = store
    memory = Memory("original", tags=("original",))
    client.upsert_memory(scope, memory)
    with pytest.raises(mssql_python.Error):
        client.upsert_memory(scope, replace(memory, content="must roll back", tags=("changed",), source_turn_ids=(uuid4(),)))
    row = client.get_memories(scope)[0]
    assert row["content"] == "original"
    assert json.loads(row["tags"]) == ["original"]
    assert json.loads(row["source_turn_ids"]) == []


def test_ttl_detaches_links_without_orphans(store):
    client, scope = store
    past = datetime.now(timezone.utc) - timedelta(hours=1)
    turn = Turn("user", "expired source", expires_at=past)
    client.append_turns(scope, "expiry", [turn])
    expired, survivor = Memory("expired parent", expires_at=past), Memory("survivor", source_turn_ids=(turn.turn_id,), tags=("keep",))
    client.upsert_memory(scope, expired)
    client.upsert_memory(scope, survivor)
    with scoped_connection(scope) as connection:
        cursor = connection.cursor()
        cursor.execute("SELECT id FROM agent_memory.memories ORDER BY id")
        a, b = [row[0] for row in cursor.fetchall()]
        cursor.execute("UPDATE agent_memory.memories SET superseded_by=? WHERE id=?", (a, b))
        cursor.execute("INSERT agent_memory.conflict_links(fact_a,fact_b,tenant_id,user_id,reason) VALUES(?,?,?,?,N'expiry')", (a, b, scope.tenant_id, scope.user_id))
        connection.commit()
    client.cleanup_expired(scope)
    row = client.get_memories(scope)[0]
    assert row["content"] == "survivor" and json.loads(row["source_turn_ids"]) == []
    assert json.loads(row["tags"]) == ["keep"]
    with scoped_connection(scope) as connection:
        cursor = connection.cursor()
        cursor.execute("SELECT superseded_by FROM agent_memory.memories WHERE id=?", (b,))
        assert cursor.fetchone()[0] is None
        cursor.execute("SELECT COUNT(*) FROM agent_memory.conflict_links")
        assert cursor.fetchone()[0] == 0


def test_topology_rejects_disabled_and_untrusted_fk(store):
    client, scope = store
    with scoped_connection(scope) as connection:
        cursor = connection.cursor()
        try:
            cursor.execute("ALTER TABLE agent_memory.tags NOCHECK CONSTRAINT FK_tag_memory")
            connection.commit()
            with pytest.raises(TopologyError):
                client.validate_topology(scope)
            cursor.execute("ALTER TABLE agent_memory.tags CHECK CONSTRAINT FK_tag_memory")
            connection.commit()
            with pytest.raises(TopologyError):
                client.validate_topology(scope)
        finally:
            cursor.execute("ALTER TABLE agent_memory.tags WITH CHECK CHECK CONSTRAINT FK_tag_memory")
            connection.commit()
    assert client.validate_topology(scope)["scoped_foreign_keys"] == 6
