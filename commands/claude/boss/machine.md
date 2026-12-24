---
name: "Boss: Machine"
description: "Show or change the limits for all projects on this machine"
allowed-tools: Bash(boss:*)
category: "Boss"
tags: ["boss", "workflow"]
---

Run `boss machine $ARGUMENTS` and summarize the limits, their source and the usage for the user. Use `boss machine set <limit> <n>` only when the operator asks to change a limit. On error, report the error message from stderr.
