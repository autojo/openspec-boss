---
name: "Boss: Ask"
description: "Record a worker question for the boss session"
allowed-tools: Bash(boss:*)
category: "Boss"
tags: ["boss", "workflow"]
---

Run `boss ask $ARGUMENTS` with a category (technical, product or irreversible), the options and a recommendation. Report the question id and end the turn; the answer arrives in this session. On error, report the error message from stderr.
