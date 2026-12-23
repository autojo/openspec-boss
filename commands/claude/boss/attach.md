---
name: "Boss: Attach"
description: "Bind this chat session to a project whose boss is already set up"
allowed-tools: Bash(boss:*)
category: "Boss"
tags: ["boss", "workflow"]
---

Run `boss attach $ARGUMENTS`, handle the messages and open questions it prints with the boss skill, and follow its note about `boss inbox --wait`. On error, report the error message from stderr.
