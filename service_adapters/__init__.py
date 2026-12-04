"""Pluggable service-bot adapters for peers-bridge."""

from .base import AdapterReply, IncomingTurn, NeedsLoginError, RoomMemoryStore, ServiceAdapter

__all__ = [
    "AdapterReply",
    "IncomingTurn",
    "NeedsLoginError",
    "RoomMemoryStore",
    "ServiceAdapter",
]
