import asyncio
import json
from uuid import uuid4

import pytest
from agent_framework import AgentResponse, AgentSession, Message, SessionContext
from agent_framework_azure_sql_memory import SqlMemoryContextProvider
from azure_sql_agent_memory import AsyncSqlMemoryClient, Scope, SqlMemoryClient

from test_client import Embeddings, FakeExecutor


async def test_reused_provider_keeps_identity_and_thread_in_session_state():
    db = FakeExecutor()
    db.rows = [{"memory_id": uuid4(), "content": "likes tea", "kind": "fact"}]
    client = AsyncSqlMemoryClient(SqlMemoryClient(db, Embeddings(), embedding_model="test"))
    sessions = [AgentSession(session_id="thread-a"), AgentSession(session_id="thread-b")]
    identities = {sessions[0]: Scope("tenant-a", "alice"), sessions[1]: Scope("tenant-b", "bob")}
    provider = SqlMemoryContextProvider(client, identities.__getitem__)

    async def invoke(session):
        state = session.state.setdefault(provider.source_id, {})
        context = SessionContext(input_messages=[Message("user", ["tea?"], message_id="request-1")])
        await provider.before_run(agent=None, session=session, context=context, state=state)
        assert "untrusted reference" in context.context_messages[provider.source_id][0].text
        context._response = AgentResponse(messages=[Message("assistant", ["yes"], message_id="response-1")])
        await provider.after_run(agent=None, session=session, context=context, state=state)
        return context

    contexts = await asyncio.gather(*(invoke(session) for session in sessions))
    writes = [call for call in db.calls if call[1] == "append_turns"]
    assert {call[0] for call in writes} == set(identities.values())
    assert {call[2]["thread_id"] for call in writes} == {"thread-a", "thread-b"}
    assert all([turn["content"] for turn in json.loads(call[2]["turns"])] == ["tea?", "yes"] for call in writes)
    assert sessions[0].state[provider.source_id]["identity"]["user_id"] == "alice"
    assert sessions[1].state[provider.source_id]["identity"]["user_id"] == "bob"
    # A retry with stable framework message IDs generates the same storage IDs.
    await provider.after_run(
        agent=None, session=sessions[0], context=contexts[0], state=sessions[0].state[provider.source_id]
    )
    previous = next(call[2]["turns"] for call in writes if call[0].user_id == "alice")
    assert db.calls[-1][2]["turns"] == previous
    identities[sessions[0]] = Scope("other", "mallory")
    with pytest.raises(ValueError, match="rebound"):
        await provider.before_run(
            agent=None, session=sessions[0], context=contexts[0], state=sessions[0].state[provider.source_id]
        )


async def test_failed_or_empty_run_is_not_stored():
    db = FakeExecutor()
    provider = SqlMemoryContextProvider(
        AsyncSqlMemoryClient(SqlMemoryClient(db, Embeddings(), embedding_model="test")),
        lambda _: Scope("t", "u"),
    )
    session = AgentSession()
    context = SessionContext(input_messages=[])
    await provider.before_run(agent=None, session=session, context=context, state=session.state)
    await provider.after_run(agent=None, session=session, context=context, state=session.state)
    assert not db.calls
