---
name: "Boss: Run"
description: "Start or resume the autonomous OpenSpec change loop"
allowed-tools: Bash(boss:*)
category: "Boss"
tags: ["boss", "workflow"]
---

Run `boss run $ARGUMENTS` and summarize the loop result JSON for the user (status, active change, phase, archived changes). On error, report the error message from stderr.
