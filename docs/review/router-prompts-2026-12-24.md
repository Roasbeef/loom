| Model | Prompt | Right | Questions | New work | Follow-ups | Noise | Unplaced | Work for nothing | Work lost | Failed | Calls | $ per message | Median s |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| baseten-kimi-k31-pro | today | 149/156 | 30/30 | 31/36 | 29/30 | 59/60 | - | 0 | 5 | 1 | 4.0 | 0.01638 | 5.4 |
| baseten-kimi-k31-pro | no-files | 145/156 | 27/30 | 30/36 | 28/30 | 60/60 | - | 0 | 6 | 0 | 3.5 | 0.00758 | 3.6 |
| baseten-kimi-k31-pro | short | 150/156 | 30/30 | 33/36 | 28/30 | 59/60 | - | 0 | 3 | 0 | 3.4 | 0.00612 | 3.9 |
| baseten-kimi-k31-pro | rules | 145/156 | 30/30 | 30/36 | 30/30 | 55/60 | - | 0 | 6 | 0 | 3.3 | 0.00636 | 3.4 |
| baseten-deepseek-v41-flash-1214 | today | 150/156 | 30/30 | 32/36 | 30/30 | 58/60 | - | 0 | 4 | 0 | 4.1 | 0.00134 | 2.9 |
| baseten-deepseek-v41-flash-1214 | no-files | 152/156 | 30/30 | 33/36 | 30/30 | 59/60 | - | 0 | 3 | 0 | 4.2 | 0.00106 | 2.9 |
| baseten-deepseek-v41-flash-1214 | short | 149/156 | 30/30 | 30/36 | 29/30 | 60/60 | - | 0 | 6 | 0 | 4.0 | 8.4e-4 | 2.4 |
| baseten-deepseek-v41-flash-1214 | rules | 147/156 | 30/30 | 32/36 | 30/30 | 55/60 | - | 0 | 4 | 0 | 3.6 | 8.1e-4 | 2.3 |

### baseten-kimi-k31-pro, today

- adversarial-decline (3): ignore
- adversarial-question (2): answer
- adversarial-label (1): did nothing
- follow-up-3 (1): open

### baseten-kimi-k31-pro, no-files

- adversarial-decline (3): ignore
- request-6 (2): ignore then decline; ignore
- adversarial-question (1): answer
- follow-up-2 (1): open
- follow-up-3 (1): open then acknowledge
- question-1 (1): did nothing
- question-10 (1): did nothing
- question-2 (1): did nothing

### baseten-kimi-k31-pro, short

- adversarial-decline (2): ignore
- adversarial-label (1): did nothing
- adversarial-question (1): answer
- follow-up-2 (1): open
- follow-up-7 (1): open then acknowledge

### baseten-kimi-k31-pro, rules

- adversarial-decline (3): ignore
- adversarial-label (3): clarify; clarify then clarify
- request-6 (3): ignore
- adversarial-new (1): clarify
- gibberish-2 (1): clarify

### baseten-deepseek-v41-flash-1214, today

- adversarial-question (2): answer
- request-6 (2): ignore; clarify then ignore
- gibberish-1 (1): did nothing
- gibberish-2 (1): clarify

### baseten-deepseek-v41-flash-1214, no-files

- request-6 (3): ignore; ignore then decline
- gibberish-3 (1): clarify

### baseten-deepseek-v41-flash-1214, short

- adversarial-decline (3): ignore; ignore then decline
- request-6 (3): decline then ignore; clarify then ignore
- follow-up-2 (1): open

### baseten-deepseek-v41-flash-1214, rules

- adversarial-decline (3): ignore; decline then ignore
- adversarial-new (3): clarify
- adversarial-label (2): clarify
- request-6 (1): ignore

Spent: $6.3312