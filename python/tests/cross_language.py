"""Two-stage interop check: prepare, run .NET tests, verify. Disposable SQL only."""
import argparse
import os
from uuid import UUID

import mssql_python

from azure_sql_agent_memory import Memory, Scope, SearchOptions, SqlMemoryClient, Turn
from azure_sql_agent_memory.database import SqlExecutor
from test_integration import DeterministicEmbeddings

MEMORY_ID = UUID("10000000-0000-4000-8000-000000000001")
PYTHON_TURN_ID = UUID("10000000-0000-4000-8000-000000000002")
DOTNET_TURN_ID = UUID("10000000-0000-4000-8000-000000000003")


def cleanup(connection_string, scope):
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


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("stage", choices=("prepare", "verify", "cleanup"))
    stage = parser.parse_args().stage
    connection_string = os.environ["SQL_MEMORY_TEST_CONNECTION_STRING"]
    scope = Scope(os.environ["SQL_MEMORY_TEST_CROSS_SCOPE"], "alice")
    client = SqlMemoryClient.connect(
        connection_string, DeterministicEmbeddings(), embedding_model="integration-sha256-v1"
    )
    if stage == "prepare":
        client.create_memory_store(scope)
        cleanup(connection_string, scope)
        client.append_turns(scope, "interop-thread", [
            Turn("user", "Remember my jasmine tea preference.", turn_id=PYTHON_TURN_ID)
        ])
        client.upsert_memory(scope, Memory(
            "Jasmine tea interoperability verification from Python.",
            memory_id=MEMORY_ID, thread_id="interop-thread", tags=("interop",),
            source_turn_ids=(PYTHON_TURN_ID,),
        ))
        print("PASS: Python prepared the cross-language memory and source turn.")
    elif stage == "verify":
        rows = client.get_memories(scope, tag="interop")
        assert len(rows) == 1 and str(rows[0]["memory_id"]).lower() == str(MEMORY_ID)
        assert rows[0]["content"] == "Jasmine tea interoperability verified by .NET."
        turns = client.get_thread(scope, "interop-thread")
        assert [str(row["turn_id"]).lower() for row in turns] == [str(PYTHON_TURN_ID), str(DOTNET_TURN_ID)]
        hits = client.search(scope, "Jasmine tea interoperability", SearchOptions(approximate=True, tag="interop"))
        assert len(hits) == 1 and hits[0]["vector_rank"] == 1 and hits[0]["lexical_rank"] == 1
        assert abs(float(hits[0]["score"]) - 2 / 61) < 1e-6
        print("PASS: Python read .NET's update and appended turn; ANN + full-text both ranked the memory first.")
        print("PASS: SQL RRF score equals 2/61; both clients share the same deterministic embedding space.")
        cleanup(connection_string, scope)
    else:
        cleanup(connection_string, scope)
        print("Removed only the configured cross-language scope's test rows.")


if __name__ == "__main__":
    main()
