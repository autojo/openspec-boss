---
name: "Boss: Areas"
description: "Show or set which files and specs a change touches, or record that two overlapping changes may run together"
allowed-tools: Bash(boss:*)
category: "Boss"
tags: ["boss", "workflow"]
---

Run `boss areas $ARGUMENTS` and summarize the areas of the change for the user. Use `--path`, `--spec` or `--depends-on` only when the operator gives them. Use `--with <other> --reason <text>` only when the operator decides that two overlapping changes run together, and pass their reason. On error, report the error message from stderr.
