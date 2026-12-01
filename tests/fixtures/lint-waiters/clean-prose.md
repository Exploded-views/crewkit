# A brief that names the pattern in prose only

A wait written as a loop over `pgrep -f` can match its own shell, so wait on a recorded pid with a
timeout instead.

```bash
for _ in $(seq 1 50); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
```
