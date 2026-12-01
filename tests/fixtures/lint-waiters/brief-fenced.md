# A brief with a bad wait

Wait for the worker to finish, then read its result.

```bash
while pgrep -f worker-run; do sleep 5; done
cat result.txt
```
