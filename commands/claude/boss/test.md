---
name: "Boss: Test"
description: "Run the configured hard test gate under the suite lock"
allowed-tools: Bash(boss:*)
category: "Boss"
tags: ["boss", "workflow"]
---

Run `boss test $ARGUMENTS --json` and summarize the test result, executed count and log for the user. On error, report the error message from stderr.
