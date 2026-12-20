# Checkpoint reader entry cap

The control plane must reject archives beyond its entry limit before retaining unbounded metadata.

```yaml spec-meta
id: clay.checkpoint_reader
kind: integration
status: active
summary: Bound archive entries while matching the checkpoint packer by default.
surface:
  - lib/clay/storage/checkpoint_reader.ex
  - priv/storage/archive.py
decisions:
  - clay.decision.test_suite_budgets
```

```yaml spec-requirements
- id: clay.checkpoint_reader.entry_cap
  priority: must
  statement: >-
    The reader must default to 100,000 archive entries, matching the packer.
    A caller may inject a lower max_entries without changing that default.
    Exactly the injected number of distinct regular entries must pass; the next
    entry must fail the entire read with error checkpoint_too_large.
```

```yaml spec-verification
- kind: tagged_tests
  covers:
    - clay.checkpoint_reader.entry_cap
```
