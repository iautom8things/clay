# Screening request deadline

Screening must finish within one caller-selected deadline, including a stalled transport.

```yaml spec-meta
id: clay.screening_http
kind: integration
status: active
summary: Bound screening HTTP work and stop its task on expiry.
surface:
  - lib/clay/screening/http.ex
decisions:
  - clay.decision.test_suite_budgets
```

```yaml spec-requirements
- id: clay.screening_http.deadline
  priority: must
  statement: >-
    Screening HTTP must default to a 10,000 ms deadline. A caller may inject
    a shorter timeout without changing that default. When a request exceeds
    its timeout, post must return error unavailable and terminate the request
    task. An unavailable request must not continue running after return.
```

```yaml spec-verification
- kind: tagged_tests
  covers:
    - clay.screening_http.deadline
```
