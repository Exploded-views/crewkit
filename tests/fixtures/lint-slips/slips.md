# Slip log (a made-up sample)

Every entry here is invented. `tools/lint-slips.py` reads this file in CI.

<!-- A commented example is not read:
- YYYY-MM-DD: one-line title
-->

- 2026-01-28: the tea was poured before the kettle boiled. Mechanism: `kettle-gate`. Test: tests/test_kettle.py.

## 2026-01-20: the biscuit tin went out empty

- **What happened:** the tin was packed without a look inside.
- **Root cause:** an empty tin and a full one look the same when shut.
- **Mechanism:** none yet (follow-up: fu-tin-scale, look again: 2026-02-15)

## 2026-01-09: the window was left open overnight

- **What happened:** the last one out did not check it.
- **Root cause:** nothing listed the windows.
- **Mechanism:** `hooks/close-up.sh`, the closing hook.
- **Test:** tests/close-up.bats, seen failing without the hook.
- **Was there an earlier mechanism?** No.

## 2025-12-15: the plants were watered twice

- **What happened:** two people each thought it was their turn.
- **Root cause:** no record of who had done it.
- **Mechanism:** widget#7, a rota.
