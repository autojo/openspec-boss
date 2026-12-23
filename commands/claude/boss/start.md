---
name: "Boss: Start"
description: "Make this chat session the boss and start the supervisor"
allowed-tools: Bash(boss:*)
category: "Boss"
tags: ["boss", "workflow"]
---

Run `boss start $ARGUMENTS` once and follow the boss skill: this session is now the boss of the project. If the output says so, run `boss inbox --wait` in the background and start it again after each wake. On error, report the error message from stderr.
