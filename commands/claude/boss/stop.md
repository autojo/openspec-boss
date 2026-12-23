---
name: "Boss: Stop"
description: "Stop the autonomous loop at the next safe boundary"
allowed-tools: Bash(boss:*)
category: "Boss"
tags: ["boss", "workflow"]
---

Run `boss stop $ARGUMENTS` and report whether it is still stopping or the project is already paused. Use `boss status` to confirm shutdown. On error, report the error message from stderr.
