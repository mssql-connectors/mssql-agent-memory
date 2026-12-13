"""Credential-redaction regressions using synthetic values, no SQL or network."""
import json

import pytest

from azure_sql_agent_memory import Memory, Scope, SecretRedactor, SqlMemoryClient, Turn
from test_client import Embeddings, FakeExecutor


@pytest.mark.parametrize("text,expected", [
    ("Server=example;PWD={alpha;bravo}}charlie};Database=memory;",
     "Server=example;PWD=[REDACTED];Database=memory;"),
    ('password="alpha\\\"bravo;charlie";mode=safe', 'password=[REDACTED];mode=safe'),
    ('password="alpha""bravo;charlie";mode=safe', 'password=[REDACTED];mode=safe'),
    ("password='alpha''bravo;charlie';mode=safe", "password=[REDACTED];mode=safe"),
    ("PWD={alpha;bravo", "PWD=[REDACTED]"),
    ('password="alpha;bravo', "password=[REDACTED]"),
    ("PWD={};Database=memory", "PWD=[REDACTED];Database=memory"),
    ("A normal memory about tea.", "A normal memory about tea."),
])
def test_delimited_secret_is_removed_completely(text, expected):
    assert SecretRedactor().redact(text) == expected


def test_delimited_credentials_never_reach_embedding_or_write_parameters():
    db, embeddings = FakeExecutor(), Embeddings()
    client = SqlMemoryClient(db, embeddings, embedding_model="test")
    text = "PWD={alpha;bravo}}charlie}; topic=tea"
    safe = "PWD=[REDACTED]; topic=tea"
    memory = Memory(text, tags=(text,), activation={"note": text}, entities=(text,))
    scope = Scope("tenant", "user")
    client.upsert_memory(scope, memory)
    client.append_turns(scope, "thread", [Turn("user", text)])
    client.search(scope, text)
    assert embeddings.inputs == [safe, safe]
    assert db.calls[0][2]["content"] == safe
    assert json.loads(db.calls[0][2]["activation"]) == {"note": safe}
    assert json.loads(db.calls[1][2]["turns"])[0]["content"] == safe
    assert db.calls[2][2]["query"] == safe
    for _, _, parameters in db.calls:
        serialized = json.dumps(parameters)
        for fragment in ("alpha", "bravo", "charlie"):
            assert fragment not in serialized
