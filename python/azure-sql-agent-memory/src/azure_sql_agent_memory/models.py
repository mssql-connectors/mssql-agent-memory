from __future__ import annotations

from dataclasses import dataclass, field
from datetime import datetime
from typing import Literal
from uuid import UUID, uuid4

MemoryKind = Literal["fact", "episodic", "procedural"]
Role = Literal["user", "assistant", "system", "tool"]


def identifier(value: str, name: str) -> str:
    if (not isinstance(value, str) or not value.strip() or value != value.strip()
            or len(value.encode("utf-16-le")) // 2 > 128):
        raise ValueError(f"{name} must contain 1-128 UTF-16 code units without surrounding whitespace")
    return value


@dataclass(frozen=True)
class Scope:
    tenant_id: str
    user_id: str

    def __post_init__(self) -> None:
        identifier(self.tenant_id, "tenant_id")
        identifier(self.user_id, "user_id")


@dataclass(frozen=True)
class Memory:
    content: str
    memory_id: UUID = field(default_factory=uuid4)
    kind: MemoryKind = "fact"
    thread_id: str | None = None
    confidence: float = 1.0
    salience: float = 0.5
    category: str | None = None
    subject: str | None = None
    attribute: str | None = None
    entities: tuple[str, ...] = ()
    source_turn_ids: tuple[UUID, ...] = ()
    tags: tuple[str, ...] = ()
    activation: dict[str, object] = field(default_factory=dict)
    expires_at: datetime | None = None


@dataclass(frozen=True)
class Turn:
    role: Role
    content: str
    turn_id: UUID = field(default_factory=uuid4)
    expires_at: datetime | None = None


@dataclass(frozen=True)
class SearchOptions:
    limit: int = 10
    candidates: int = 100
    rrf_k: int = 60
    approximate: bool = False
    thread_id: str | None = None
    kind: MemoryKind | None = None
    tag: str | None = None

    def __post_init__(self) -> None:
        if not 1 <= self.limit <= 1000 or not self.limit <= self.candidates <= 10000 or self.rrf_k < 1:
            raise ValueError("Invalid search limits, candidate count, or RRF constant")


class TopologyError(RuntimeError):
    pass
