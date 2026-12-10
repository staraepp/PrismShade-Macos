# ADR 0002: Preserve the append-only parameter ABI

Status: accepted

Date: 2026-08-20

`PSParams` is copied directly into Metal fragment bytes and persisted indirectly through
stable names. Reordering, removing, inserting, or changing the type of an existing field can
silently corrupt CPU and shader interpretation and invalidate saved configurations.

Existing fields and offsets remain immutable. New fields append at the end. Every float has
one stable registry name and a saved or volatile classification. Tests freeze the current
476-slot, 1,904-byte contract and reject duplicate, missing, non-finite-default, or reordered
entries.
