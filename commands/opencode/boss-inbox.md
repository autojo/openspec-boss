---
description: "Read and acknowledge the messages for the boss session"
---

Run `boss inbox $ARGUMENTS`. Handle every message as the boss skill says, then acknowledge it with `boss inbox --ack <message-id>`. Never run `--wait` in the foreground. On error, report the error message from stderr.
