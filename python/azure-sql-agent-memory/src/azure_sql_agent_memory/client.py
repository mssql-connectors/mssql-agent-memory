from __future__ import annotations

import asyncio
import json
import math
import struct
from collections.abc import Sequence
from datetime import datetime, timezone
from pathlib import Path
from typing import Protocol
from uuid import UUID

from .database import Executor, Row, SqlExecutor
from .models import Memory, MemoryKind, Scope, SearchOptions, TopologyError, Turn, identifier
from .redaction import SecretRedactor

DIMENSIONS = 1536


class EmbeddingProvider(Protocol):
    def embed(self, text: str) -> Sequence[float]: ...


def _utc(value: datetime | None) -> str | None:
    if value is None:
        return None
    if value.tzinfo is None or value.utcoffset() is None:
        raise ValueError("expires_at must be timezone-aware")
    return value.astimezone(timezone.utc).replace(tzinfo=None).isoformat()


def _kind(kind: MemoryKind | None) -> None:
    if kind is not None and kind not in ("fact", "episodic", "procedural"):
        raise ValueError("Unknown memory kind")


def _page(limit: int, after_id: int) -> None:
    if not 1 <= limit <= 1000 or after_id < 0:
        raise ValueError("Invalid page bounds")


class SqlMemoryClient:
    """Stateless, scope-per-call client. The embedding provider must be thread-safe."""

    def __init__(
        self, executor: Executor, embeddings: EmbeddingProvider, *,
        embedding_model: str, redactor: SecretRedactor | None = None,
    ) -> None:
        self._executor = executor
        self._embeddings = embeddings
        self._model = identifier(embedding_model, "embedding_model")
        self._redactor = redactor or SecretRedactor()

    @classmethod
    def connect(
        cls, connection_string: str, embeddings: EmbeddingProvider, *, embedding_model: str
    ) -> SqlMemoryClient:
        """Configure lazy connections; validate_topology explicitly tests connectivity."""
        return cls(SqlExecutor.from_connection_string(connection_string), embeddings, embedding_model=embedding_model)

    def _text(self, text: str) -> str:
        if not isinstance(text, str) or not text.strip():
            raise ValueError("content/query must be nonempty text")
        return self._redactor.redact(text)

    def _vector(self, text: str) -> str:
        vector = [float(item) for item in self._embeddings.embed(text)]
        if len(vector) != DIMENSIONS or not all(math.isfinite(item) and abs(item) <= 3.4028235e38 for item in vector):
            raise ValueError(f"Embedding must contain {DIMENSIONS} finite float32 values")
        vector = list(struct.unpack(f"{DIMENSIONS}f", struct.pack(f"{DIMENSIONS}f", *vector)))
        if not any(vector):
            raise ValueError("Cosine embeddings must not be zero vectors")
        return json.dumps(vector, allow_nan=False)

    def _filters(self, thread_id: str | None, kind: MemoryKind | None, tag: str | None) -> dict[str, object]:
        if thread_id is not None:
            identifier(thread_id, "thread_id")
        _kind(kind)
        if tag is not None:
            identifier(tag, "tag")
        return {"thread_id": thread_id, "kind": kind, "tag": self._redactor.redact(tag) if tag is not None else None}

    def create_memory_store(self, scope: Scope, *, schema_directory: Path | None = None) -> None:
        if not isinstance(self._executor, SqlExecutor):
            raise TypeError("Setup requires a SqlExecutor with deployment credentials")
        self._executor.install(scope, schema_directory=schema_directory)
        self.validate_topology(scope)

    def create_vector_index(self, scope: Scope, *, schema_directory: Path | None = None) -> None:
        if not isinstance(self._executor, SqlExecutor):
            raise TypeError("Index setup requires a SqlExecutor with deployment credentials")
        self._executor.install(scope, diskann=True, schema_directory=schema_directory)

    def validate_topology(self, scope: Scope) -> Row:
        rows = self._executor.execute(scope, "validate_topology", {})
        expected = {
            "schema_version": 2, "dimensions": DIMENSIONS, "column_dimensions": DIMENSIONS,
            "fulltext_installed": 1, "fulltext_indexes": 3, "rls_enabled": 1, "rls_predicates": 18, "scoped_foreign_keys": 6, "surrogate_primary_keys": 3,
        }
        if len(rows) != 1 or any(rows[0].get(key) != value for key, value in expected.items()):
            raise TopologyError(f"Incompatible or incomplete SQL memory store: {rows!r}")
        version = rows[0].get("vector_index_version")
        if not isinstance(version, int) or (version != 0 and version < 3):
            raise TopologyError("Legacy or unknown vector index format can block writes; migrate the index")
        return rows[0]

    def upsert_memory(self, scope: Scope, memory: Memory) -> UUID:
        _kind(memory.kind)
        self._filters(memory.thread_id, memory.kind, None)
        if not isinstance(memory.memory_id, UUID):
            raise ValueError("memory_id must be a UUID")
        if not 0 <= memory.confidence <= 1 or not 0 <= memory.salience <= 1:
            raise ValueError("Confidence and salience must be in [0,1]")
        for name, value, maximum in (
            ("category", memory.category, 128), ("subject", memory.subject, 256),
            ("attribute", memory.attribute, 256),
        ):
            if value is not None and len(value.encode("utf-16-le")) // 2 > maximum:
                raise ValueError(f"{name} is too long")
        for tag in memory.tags:
            identifier(tag, "tag")
        expires_at = _utc(memory.expires_at)
        content = self._text(memory.content)
        parameters: dict[str, object] = {
            "memory_id": str(memory.memory_id), "tenant_id": scope.tenant_id, "user_id": scope.user_id,
            "thread_id": memory.thread_id, "kind": memory.kind, "content": content,
            "embedding_model": self._model, "confidence": memory.confidence, "salience": memory.salience,
            "category": self._redactor.redact_value(memory.category),
            "subject": self._redactor.redact_value(memory.subject),
            "attribute": self._redactor.redact_value(memory.attribute),
            "entities": json.dumps(self._redactor.redact_value(memory.entities), allow_nan=False),
            "source_turn_ids": json.dumps([str(UUID(str(item))) for item in memory.source_turn_ids]),
            "tags": json.dumps(self._redactor.redact_value(memory.tags), allow_nan=False),
            "activation": json.dumps(self._redactor.redact_value(memory.activation), allow_nan=False),
            "expires_at": expires_at,
        }
        parameters["embedding"] = self._vector(content)
        rows = self._executor.execute(scope, "upsert_memory", parameters)
        if len(rows) != 1 or UUID(str(rows[0]["memory_id"])) != memory.memory_id:
            raise RuntimeError("SQL did not confirm the requested memory upsert")
        return memory.memory_id

    def append_turns(self, scope: Scope, thread_id: str, turns: Sequence[Turn]) -> None:
        identifier(thread_id, "thread_id")
        if not turns:
            return
        if len({turn.turn_id for turn in turns}) != len(turns):
            raise ValueError("Duplicate turn IDs in batch")
        payload = []
        for turn in turns:
            if turn.role not in ("user", "assistant", "system", "tool"):
                raise ValueError("Unsupported turn role")
            if not isinstance(turn.turn_id, UUID):
                raise ValueError("turn_id must be a UUID")
            payload.append({
                "turn_id": str(turn.turn_id), "role": turn.role,
                "content": self._text(turn.content), "expires_at": _utc(turn.expires_at),
            })
        self._executor.execute(scope, "append_turns", {
            "tenant_id": scope.tenant_id, "user_id": scope.user_id, "thread_id": thread_id,
            "turns": json.dumps(payload, allow_nan=False),
        })

    def get_thread(self, scope: Scope, thread_id: str, *, limit: int = 100, after_id: int = 0) -> list[Row]:
        identifier(thread_id, "thread_id")
        _page(limit, after_id)
        return self._executor.execute(scope, "get_thread", {
            "tenant_id": scope.tenant_id, "user_id": scope.user_id, "thread_id": thread_id,
            "limit": limit, "after_id": after_id,
        })

    def get_memories(
        self, scope: Scope, *, thread_id: str | None = None, kind: MemoryKind | None = None,
        tag: str | None = None, limit: int = 100, after_id: int = 0,
    ) -> list[Row]:
        _page(limit, after_id)
        return self._executor.execute(scope, "get_memories", {
            "tenant_id": scope.tenant_id, "user_id": scope.user_id,
            **self._filters(thread_id, kind, tag), "limit": limit, "after_id": after_id,
        })

    def search(self, scope: Scope, query: str, options: SearchOptions | None = None) -> list[Row]:
        options = options or SearchOptions()
        filters = self._filters(options.thread_id, options.kind, options.tag)
        query = self._text(query)
        if len(query.encode("utf-16-le")) // 2 > 4000:
            raise ValueError("Search query exceeds 4000 UTF-16 code units")
        return self._executor.execute(scope, "search", {
            "tenant_id": scope.tenant_id, "user_id": scope.user_id, "query": query,
            "embedding": self._vector(query), "embedding_model": self._model, **filters,
            "limit": options.limit, "candidates": options.candidates, "rrf_k": options.rrf_k,
            "approximate": options.approximate,
        })

    def cleanup_expired(self, scope: Scope, *, batch_size: int = 1000) -> None:
        if not 1 <= batch_size <= 10000:
            raise ValueError("Invalid cleanup batch size")
        self._executor.execute(scope, "cleanup_expired", {
            "tenant_id": scope.tenant_id, "user_id": scope.user_id, "batch_size": batch_size,
        })


class AsyncSqlMemoryClient:
    """Async mirror via worker threads, not a native asynchronous mssql-python driver.

    Cancellation stops awaiting but cannot abort an in-flight DB call or its commit.
    Reuse caller-supplied IDs to reconcile ambiguous writes; do not blindly replay them.
    """

    def __init__(self, client: SqlMemoryClient) -> None:
        self._client = client

    @classmethod
    async def connect(
        cls, connection_string: str, embeddings: EmbeddingProvider, *, embedding_model: str
    ) -> AsyncSqlMemoryClient:
        return cls(await asyncio.to_thread(
            SqlMemoryClient.connect, connection_string, embeddings, embedding_model=embedding_model
        ))

    async def create_memory_store(self, scope: Scope, *, schema_directory: Path | None = None) -> None:
        await asyncio.to_thread(self._client.create_memory_store, scope, schema_directory=schema_directory)

    async def create_vector_index(self, scope: Scope, *, schema_directory: Path | None = None) -> None:
        await asyncio.to_thread(self._client.create_vector_index, scope, schema_directory=schema_directory)

    async def validate_topology(self, scope: Scope) -> Row:
        return await asyncio.to_thread(self._client.validate_topology, scope)

    async def upsert_memory(self, scope: Scope, memory: Memory) -> UUID:
        return await asyncio.to_thread(self._client.upsert_memory, scope, memory)

    async def append_turns(self, scope: Scope, thread_id: str, turns: Sequence[Turn]) -> None:
        await asyncio.to_thread(self._client.append_turns, scope, thread_id, turns)

    async def get_thread(self, scope: Scope, thread_id: str, *, limit: int = 100, after_id: int = 0) -> list[Row]:
        return await asyncio.to_thread(self._client.get_thread, scope, thread_id, limit=limit, after_id=after_id)

    async def get_memories(
        self, scope: Scope, *, thread_id: str | None = None, kind: MemoryKind | None = None,
        tag: str | None = None, limit: int = 100, after_id: int = 0,
    ) -> list[Row]:
        return await asyncio.to_thread(
            self._client.get_memories, scope, thread_id=thread_id, kind=kind, tag=tag, limit=limit, after_id=after_id
        )

    async def search(self, scope: Scope, query: str, options: SearchOptions | None = None) -> list[Row]:
        return await asyncio.to_thread(self._client.search, scope, query, options)

    async def cleanup_expired(self, scope: Scope, *, batch_size: int = 1000) -> None:
        await asyncio.to_thread(self._client.cleanup_expired, scope, batch_size=batch_size)
