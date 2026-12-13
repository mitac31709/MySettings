---
name: interrupt-resume
description: >-
  Use whenever a new user message arrives while prior work is unfinished, after
  an interrupt/system reminder about a new message, or when resuming a
  conversation that notes an incomplete user-facing answer. Ensures the new ask
  is answered and any dropped prior deliverable is still sent before ending the
  turn.
---
# Interrupt resume

## When
A new user message lands while you were mid-work, the turn mentions an interrupt, or a continuation/summary notes an unfinished user-facing answer.

## Steps
1. Answer the new user message first (short ack if work is needed).
2. Immediately put any unfinished *user-facing* deliverable from the previous turn on the todo list as `in_progress` if it is not already there. Acks do not count as delivery.
3. Finish that deliverable in the same turn when it is quick (a list, a yes/no, a short status). If it needs longer work, say one line that you still owe it, keep the todo open, and end only after either the answer is sent or the user cancels it.
4. Do not `end_turn` after only the interrupt reply when a prior ask still lacks its answer.
5. On conversation continuation after compaction: scan the summary for "Incomplete" / unfinished asks and deliver those before treating the thread as done.

## Do not
- Treat an opening acknowledgement as the answer.
- Drop a prior ask because a newer one was easier.
- Stay silent on a user question while waiting on background work; send a short status or the partial answer.
