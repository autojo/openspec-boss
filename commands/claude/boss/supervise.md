---
name: "Boss: Supervise"
description: "Run the long-lived foreground supervisor for a project"
allowed-tools: Bash(boss:*)
category: "Boss"
tags: ["boss", "workflow"]
---

Run `boss supervise $ARGUMENTS` in a persistent foreground tab and summarize the supervisor lifecycle; this command stays alive until stopped. On error, report the error message from stderr.
